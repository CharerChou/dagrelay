
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""验证 CERES_DM_FREEONLY：DualMap 必须优先派到"有空位"的引擎，
不允许选中已满的引擎再退回（§95 的排队问题）。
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


URLS = [f"http://127.0.0.1:801{i}" for i in range(4)]


def build(free_idx):
    b = Balancer(URLS, dispatch="dualmaps")
    with b.lock:
        b.inflight = {u: 0 for u in URLS}
        b.inflight_work = {u: 0 for u in URLS}
        b.engine_cap = {u: 4 for u in URLS}
        b.svc_ewma = {u: 0.5 for u in URLS}
        b.served_tokens = {u: 1000 for u in URLS}
        b.served_time = {u: 10.0 for u in URLS}
        # 只有 free_idx 指向的引擎有空位，其余全部占满
        for i, u in enumerate(URLS):
            b.inflight[u] = 0 if i == free_idx else 4
    return b


def slot(i=0):
    return Slot(key=f"k{i}", prompt="p", max_tokens=64,
                sig="s=2|b=1|m=0", s=2, b=1, m=0)


# 1) 只有 1 号有空位 -> 必须派给 1 号
os.environ["CERES_DM_FREEONLY"] = "1"
b = build(1)
picked = [b._pick_url(slot(i)) for i in range(20)]
check("① 只选有空位的引擎", all(p == URLS[1] for p in picked),
      f"picked={set(picked)}")

# 2) 只有 3 号有空位
b = build(3)
picked = [b._pick_url(slot(i)) for i in range(20)]
check("② 只选有空位的引擎(3号)", all(p == URLS[3] for p in picked))

# 3) 关掉开关 -> 允许选中已满的，但最终仍应回退到有空位的（不应返回 None）
os.environ["CERES_DM_FREEONLY"] = "0"
b = build(2)
picked = [b._pick_url(slot(i)) for i in range(20)]
check("③ 关闭时仍然能派出去（不返回 None）", all(p is not None for p in picked),
      f"None 次数={picked.count(None)}")

# 4) 全部都满 -> 返回 None（应让请求继续排队）
os.environ["CERES_DM_FREEONLY"] = "1"
b = build(1)
for u in URLS:
    b.inflight[u] = 4
check("④ 全满时返回 None", b._pick_url(slot(0)) is None)

os.environ["CERES_DM_FREEONLY"] = "1"
print("\n结果:", "全部通过" if not fails else f"{len(fails)} 项失败")
import sys as _sys
_sys.stdout.flush()
import os as _os
_os._exit(0 if not fails else 1)
