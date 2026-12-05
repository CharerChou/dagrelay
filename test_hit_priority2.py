
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""验证 CERES_SCHED_HIT（修正版）：命中严格排在最前，未命中保持相对顺序。"""
import os
import sys

sys.path.insert(0, f"{_BASE}/Kairos")
from framework.v2.scheduler import Pending, struct_priority  # noqa: E402

fails = []


def check(name, cond, extra=""):
    print(f"{'PASS' if cond else 'FAIL'}  {name} {extra}")
    if not cond:
        fails.append(name)


os.environ["CERES_SCHED_HIT"] = "0"
check("① 关闭：m 只减 1", struct_priority(Pending(key="a", s=4, b=1, m=1)) == 3)
check("② 关闭：未命中按步数", struct_priority(Pending(key="b", s=4, b=1, m=0)) == 4)

os.environ["CERES_SCHED_HIT"] = "1"
check("③ 打开：命中=1（4 步）", struct_priority(Pending(key="a", s=4, b=1, m=1)) == 1)
check("④ 打开：命中=1（9 步 2 分支）", struct_priority(Pending(key="a", s=9, b=2, m=1)) == 1)
check("⑤ 打开：未命中 4 步=5", struct_priority(Pending(key="b", s=4, b=1, m=0)) == 5)
check("⑥ 命中严格排在 1 步未命中之前",
      struct_priority(Pending(key="h", s=4, b=1, m=1)) <
      struct_priority(Pending(key="m", s=1, b=1, m=0)))
check("⑦ 未命中之间的相对顺序不变",
      struct_priority(Pending(key="x", s=1, b=1, m=0)) <
      struct_priority(Pending(key="y", s=4, b=1, m=0)))

print("\n结果:", "全部通过" if not fails else f"{len(fails)} 项失败 {fails}")
