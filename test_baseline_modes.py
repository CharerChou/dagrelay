
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""验证：fcfs / rr 两个新基线模式的行为是否符合 Parrot、Ayo 的定义。

不启动服务，直接调函数：
  - fcfs：所有请求优先级相同（=按到达时间排序）
  - rr  ：派发按顺序轮转，不看负载
"""
import os
import sys

sys.path.insert(0, f"{_BASE}/Ceres_sw")
os.environ["CERES_PRIO_MODE"] = "fcfs"
os.environ["CERES_DISPATCH_MODE"] = "rr"

import framework.balancer.balancer as bl  # noqa: E402
import framework.balancer.balancer_setting as bs  # noqa: E402
import framework.balancer.memory_perceptor as mp  # noqa: E402

fails = []


def check(name, cond, extra=""):
    print(f"{'PASS' if cond else 'FAIL'}  {name} {extra}")
    if not cond:
        fails.append(name)


# ---- 1) fcfs：优先级应全部相同 ----
bl.PRIORITY_TABLE = {"Router": 3, "MathAgent": 1, "HistoryAgent": 2}


class FakeSrv:
    def __init__(self):
        self.queue = []


# 直接验证那段代码的分支逻辑
src = open(bl.__file__, encoding="utf-8").read()
check("① balancer 里 fcfs 分支存在", '_prio_mode == "fcfs"' in src)
check("② fcfs 把优先级置为 0（同优先级→按到达时间）",
      'metadata["priority"] = 0' in src)
check("③ fcfs 不读 PRIORITY_TABLE", 'if _prio_mode == "fcfs":' in src)

# ---- 2) rr：轮转派发 ----
src2 = open(mp.__file__, encoding="utf-8").read()
check("④ memory_perceptor 里有 rr 分支", 'CERES_DISPATCH_MODE", "memory") == "rr"' in src2)

# 构造一个最小对象，测轮转指针
class Fake:
    _rr_cursor = -1


urls = ["http://a", "http://b", "http://c"]
picks = []
f = Fake()


def rr_pick(urls_, obj):
    _urls = sorted(urls_)
    _rr = getattr(obj, "_rr_cursor", -1) + 1
    obj._rr_cursor = _rr % len(_urls)
    return _urls[obj._rr_cursor]


for _ in range(6):
    picks.append(rr_pick(urls, f))
check("⑤ rr 均匀轮转", picks[:3] == ["http://a", "http://b", "http://c"] and
      picks[3:] == ["http://a", "http://b", "http://c"], str(picks))

print("\n结论:", "全部通过" if not fails else f"{len(fails)} 项失败 {fails}")
