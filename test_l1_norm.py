import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
"""M2 单元验证：_l1_norm 的等价性（不需要跑通整条链路）。"""
import sys

sys.path.insert(0, f"{_BASE}/Ceres_sw")
import framework.balancer.balancer as bl  # noqa: E402

fails = []


def check(name, cond):
    print(f"{'PASS' if cond else 'FAIL'}  {name}")
    if not cond:
        fails.append(name)


n = bl._l1_norm
check("① 同题不同空白/大小写 → 同一个键",
      n("What is 12 + 30?") == n("   What  is 12 + 30?  ") == n("WHAT IS 12+30"))
check("② 不同题 → 不同键", n("What is 12 + 30?") != n("What is 7 * 8?"))
check("③ 标点差异被折叠", n("Answer: 72.") == n("answer 72"))
check("④ 不同数字不被折叠（安全性）", n("12 + 30") != n("12 + 31"))

print("\n结果:", "全部通过" if not fails else f"{len(fails)} 项失败: {fails}")
sys.exit(1 if fails else 0)
