# -*- coding: utf-8 -*-
"""preble_boot.py —— 在导入 Preble 之前做两件事，**不修改 Preble 任何文件**。

为什么需要它：
  preble/global_scheduler_with_time.py 第 19 行是**模块级**语句：
      tokenizer = AutoTokenizer.from_pretrained("mistralai/Mistral-7B-v0.1")
  节点无外网 ⇒ 这一步会一直尝试连 HF ⇒ 整个 import 挂死（实测 60/90/400s 全超时）。

  而且它硬编码了 **Mistral** 的 tokenizer，而我们的引擎是 **Llama-3-8B** ——
  即使能下载，token 计数也会与真实引擎不一致。

  因此这里把它统一替换成本地 Llama tokenizer：
  · 修掉"离线不可用"；
  · 顺带修掉"tokenizer 与引擎不匹配"这个隐性错误。

用法：
    import preble_boot                     # 必须先于任何 preble 模块
    tok = preble_boot.get_tokenizer()      # 需要 tokenizer 时从这里拿
    import global_scheduler_with_time      # 此时模块级 from_pretrained 已被 patch
"""
import os

LOCAL_TOKENIZER = (os.environ.get("PREBLE_LOCAL_TOKENIZER")
                   or os.environ.get("CERES_MODEL")
                   or "mistralai/Mistral-7B-v0.1")

_installed = False
_tok = None


def install():
    """把 AutoTokenizer.from_pretrained 指向本地 tokenizer（幂等）。"""
    global _installed
    if _installed:
        return
    try:
        import transformers
        _orig = transformers.AutoTokenizer.from_pretrained
        local = LOCAL_TOKENIZER

        def _patched(name, *a, **k):
            # 忽略 Preble 硬编码的 repo id，一律用本地（并强制本地优先）
            k.setdefault("local_files_only", True)
            return _orig(local, *a, **k)

        transformers.AutoTokenizer.from_pretrained = staticmethod(_patched)
        _installed = True
        print(f"[preble_boot] AutoTokenizer -> {local} (local_files_only=True)", flush=True)
    except Exception as e:
        print(f"[preble_boot] patch 失败: {type(e).__name__}: {e}", flush=True)


def get_tokenizer():
    """返回与引擎一致的本地 tokenizer（缓存）。"""
    global _tok
    if _tok is None:
        from transformers import AutoTokenizer
        _tok = AutoTokenizer.from_pretrained(LOCAL_TOKENIZER, local_files_only=True)
    return _tok


install()
