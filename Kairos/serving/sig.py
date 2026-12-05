# -*- coding: utf-8 -*-
"""SPS 结构签名（Structural Signature）—— **由派发器模块拥有**。

为什么放在这里：
  此前签名是由工作流执行器（frontend）顺手拼出来的字符串，派发器只是
  `req.get("signature")` 消费它。结果是：**派发器需要什么字段、字段语义如何、
  何时更新，都散落在别处**。本文件把这份契约收拢到派发器模块内部。

字段规范（向后兼容：缺字段时按默认值处理，绝不抛异常）
------------------------------------------------------------------
  s   剩余**关键路径**步数（最长依赖链上还剩几步）。
      不是总步数 —— 并行分支的墙钟时间由最长链决定。
  r   同 s（历史遗留的重复字段，保留以兼容旧版本 balancer）。
  b   剩余**最大层宽**（可并行的兄弟数）。
  m   该请求是否由缓存命中产生（1/0）。命中者几乎不花时间，应排最前。
  a   该请求**已完成**的步数（attained steps）。
  w   预估剩余**总 token**（剩余步数 × 每步预算），服务时间代理。
  u   该步是否携带 reuse_key（1/0）。
  k   reuse_key 的指纹（8 字符；无键时为空）。**前缀亲和派发用它做路由粘连**：
      同一个子问题文本 → 同一个 k → 尽量送到同一台引擎 → 命中该引擎的前缀缓存。
      这就是把 LTS 的"进程内键复用"扩展成"集群级键复用"（Preble 思路）。
  t   任务 id（调试用）。

关键设计：plasma 排序用 a / (a + s)，即"已完成步数占程序总步数的比例"。
  —— 用绝对值 a 会让长程序被系统性饿死（R56 实测 p99 20.65s）；
     用比例则长程序随推进自然升权，饥饿自由。
"""

FIELDS = ("s", "r", "b", "m", "a", "w", "u", "k", "t")

DEFAULTS = {"s": 2, "r": 2, "b": 1, "m": 0, "a": 0, "w": 0, "u": 0, "k": "", "t": ""}


def _kfp(key):
    """键指纹：只保留稳定摘要，避免签名过长；无键返回空串。"""
    if not key:
        return ""
    k = str(key).strip()
    if not k:
        return ""
    # 已经是 h:xxxx 形式就直接取摘要；否则做一次短哈希
    if k.startswith("h:"):
        return k[2:][:16]
    import hashlib
    return hashlib.md5(k.encode("utf-8")).hexdigest()[:16]


def build(critical_path=2, branches=1, attained=0, budget=0,
          has_key=False, tid="", hit=False, remaining=None, key=None):
    """构造签名。所有参数都有默认值，调用方只需传它知道的。"""
    cp = int(critical_path if critical_path else (remaining or 2))
    cp = max(1, cp)
    return (f"s={cp}|b={max(1, int(branches))}|m={1 if hit else 0}"
            f"|r={cp}|a={max(0, int(attained))}"
            f"|w={max(0, int(budget))}"
            f"|u={1 if (has_key or key) else 0}|k={_kfp(key)}"
            f"|t={tid}")


def uniform():
    """对照组签名：抹掉全部结构信息，使调度退化为 FCFS。"""
    return "s=2|b=1|m=0"


def parse(sig):
    """把签名解析成 dict，缺失字段用默认值补齐（永不抛异常）。"""
    out = dict(DEFAULTS)
    if not sig:
        return out
    for part in str(sig).split("|"):
        if "=" not in part:
            continue
        k, v = part.split("=", 1)
        k = k.strip()
        if k not in DEFAULTS:
            continue
        if k in ("t", "k"):
            out[k] = v
            continue
        try:
            out[k] = int(float(v))
        except (TypeError, ValueError):
            pass
    return out
