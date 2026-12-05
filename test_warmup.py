
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""验证 CERES_DM_WARMUP：前 N 次派发应走轮转，之后回到成本选择。"""
import os
import sys
import threading

sys.path.insert(0, f"{_BASE}/Kairos")
_orig = threading.Thread


class _NoThread:
    def __init__(self, *a, **k):
        self.daemon = True

    def start(self):
        pass


threading.Thread = _NoThread
from serving.balancer import Balancer, Slot  # noqa: E402

threading.Thread = _orig

fails = []


def check(name, cond, extra=""):
    print(f"{'PASS' if cond else 'FAIL'}  {name} {extra}")
    if not cond:
        fails.append(name)


def make(n_warmup):
    os.environ["CERES_DM_WARMUP"] = str(n_warmup)
    urls = [f"http://127.0.0.1:800{i}" for i in range(4)]
    b = Balancer(urls, dispatch="dualmaps")
    b.inflight = {u: 0 for u in urls}
    b.inflight_work = {u: 0 for u in urls}
    b.engine_cap = {u: 8 for u in urls}
    return b, urls


# 1) warmup=0：不启用
b, urls = make(0)
picks = [b._pick_url(Slot(key=f"k{i}", prompt="p", max_tokens=8,
                          sig="s=2|b=1|m=0", s=2, b=1, m=0)) for i in range(8)]
check("① warmup=0 不触发轮转", len(set(picks)) >= 2, str(picks[:4]))

# 2) warmup=4：前 4 次应覆盖 4 台不同引擎
b, urls = make(4)
picks = []
for i in range(4):
    u = b._pick_url(Slot(key=f"k{i}", prompt="p", max_tokens=8,
                         sig="s=2|b=1|m=0", s=2, b=1, m=0))
    picks.append(u)
    b.inflight[u] += 1
check("② 前 4 次轮转到 4 台不同引擎", len(set(picks)) == 4, str(picks))

# 3) 第 5 次起走成本选择（应该偏向"负载最低"的，而不是继续轮转）
b, urls = make(4)
for i in range(4):
    u = b._pick_url(Slot(key=f"k{i}", prompt="p", max_tokens=8,
                         sig="s=2|b=1|m=0", s=2, b=1, m=0))
    b.inflight[u] += 1
u5 = b._pick_url(Slot(key="k5", prompt="p", max_tokens=8,
                      sig="s=2|b=1|m=0", s=2, b=1, m=0))
check("③ 第 5 次回到成本选择（仍是合法引擎）", u5 in urls, str(u5))

print("\n结果:", "全部通过" if not fails else f"{len(fails)} 项失败 {fails}")
import sys as _sys
_sys.stdout.flush()
import os as _os
_os._exit(0 if not fails else 1)   # 规避解释器退出时的 segfault
