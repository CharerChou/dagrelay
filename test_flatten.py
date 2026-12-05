
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""验证 _flatten_urls 对真实结构的展开是否正确（不启动服务）。"""
import sys

sys.path.insert(0, f"{_BASE}/baseline")

# 复制一份逻辑做单测（避免 import run_backend 的副作用）
def _flatten_urls(src):
    out = []
    if isinstance(src, dict):
        for _model, by_type in src.items():
            if isinstance(by_type, dict):
                for _st, urls in by_type.items():
                    if isinstance(urls, (list, tuple)):
                        out.extend(str(u) for u in urls)
                    elif urls:
                        out.append(str(urls))
            elif isinstance(by_type, (list, tuple)):
                out.extend(str(u) for u in by_type)
    elif isinstance(src, (list, tuple)):
        out.extend(str(u) for u in src)
    return out


fails = []


def check(name, cond, extra=""):
    print(f"{'PASS' if cond else 'FAIL'}  {name} {extra}")
    if not cond:
        fails.append(name)


# 真实结构：{model: {serving_type: [urls]}}
real = {"<MODEL_DIR>":
        {"normal": ["http://127.0.0.1:8000", "http://127.0.0.1:8001",
                    "http://127.0.0.1:8002", "http://127.0.0.1:8003"]}}
got = _flatten_urls(real)
check("① 嵌套字典展开成 4 个引擎 URL", len(got) == 4 and all(u.startswith("http") for u in got), str(got))

# 加上 extra
got2 = got + ["http://127.0.0.1:18010"]
check("② 追加 extra 后共 5 个", len(got2) == 5 and got2[-1].endswith("18010"))

# 不会把模型名当 URL
check("③ 不再出现模型路径被当作引擎", not any("models/" in u for u in got))

# 兼容旧形式：直接给 list
got3 = _flatten_urls(["http://a", "http://b"])
check("④ 兼容 list 输入", got3 == ["http://a", "http://b"], str(got3))

# 空输入
check("⑤ 空字典不报错", _flatten_urls({}) == [])

print("\n结论:", "全部通过" if not fails else f"{len(fails)} 项失败 {fails}")
