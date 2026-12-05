
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""验证 CERES_DM_LAT=1 的派发成本：慢机（高服务时间）应被明显少派。

不启动任何引擎：直接构造 Balancer，手工喂 svc_ewma，调用 _pick_url 统计分布。
"""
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


def build(mode, n_fast=3):
    urls = [f"http://127.0.0.1:801{i}" for i in range(n_fast)]
    slow = "http://127.0.0.1:18010"
    urls.append(slow)
    b = Balancer(urls, dispatch="dualmaps")
    with b.lock:
        b.inflight = {u: 0 for u in urls}
        b.inflight_work = {u: 0 for u in urls}
        b.inflight_work = {u: 0 for u in urls}
        b.engine_cap = {u: 8 for u in urls}
        b.svc_ewma = {u: 0.0 for u in urls}
        # 快机 0.5s，慢机 5s（10 倍）
        for u in urls[:-1]:
            b.svc_ewma[u] = 0.5
            b.served_tokens[u] = 5000
            b.served_time[u] = 10.0          # 吞吐 500 tok/s
        b.svc_ewma[slow] = 5.0
        b.served_tokens[slow] = 5000
        b.served_time[slow] = 10.0           # 吞吐同样是 500（token 相同、时间相同）
    return b, slow


def run(mode, n=200):
    os.environ["CERES_DM_LAT"] = mode
    b, slow = build(mode)
    from collections import Counter
    cnt = Counter()
    for i in range(n):
        slot = Slot(key=f"k{i}", prompt="p", max_tokens=128,
                    sig="s=2|b=1|m=0", s=2, b=1, m=0)
        u = b._pick_url(slot)
        cnt[u] += 1
    return cnt, slow, n


# 旧行为（吞吐相同 -> 成本相同 -> 慢机也会被选中）
cnt_old, slow, n = run("0")
pct_old = 100.0 * cnt_old[slow] / n

# 新行为（完成时间成本 -> 慢机应显著少派）
cnt_new, slow, n = run("1")
pct_new = 100.0 * cnt_new[slow] / n

print(f"旧成本：慢机占 {pct_old:.1f}%")
print(f"新成本：慢机占 {pct_new:.1f}%")

check("新成本下慢机占比显著下降", pct_new < pct_old * 0.6,
      f"({pct_old:.1f}% -> {pct_new:.1f}%)")
check("新成本下慢机仍可用（>0%）", pct_new > 0, f"{pct_new:.1f}%")

os.environ["CERES_DM_LAT"] = "0"
print("\n结果:", "全部通过" if not fails else f"{len(fails)} 项失败")
import sys as _sys
_sys.stdout.flush()
import os as _os
_os._exit(0 if not fails else 1)   # 规避解释器退出时的 segfault
