
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""实验 E（消融）分析：去掉优先级 / 去掉派发，各让时延涨多少？

目标线（Kairos 原文）：
  去掉优先级（高负载）     → 时延上升 ~38.8%
  去掉内存感知派发（共置） → 时延上升 9.5~10.6%
"""
import glob
import os
import re
import statistics

BASE = f"{_BASE}/e2e"
ARMS = {"full": "完整（优先级+派发）", "full_nofree": "完整/旧候选(FREEONLY=0)",
        "full_lat": "完整/延迟成本(LAT=1)", "no_prio": "去掉优先级",
        "no_disp": "去掉派发", "none": "两个都去掉（Parrot）"}
REPS = [1, 2, 3]


def load(arm, rep):
    dirs = sorted(glob.glob(os.path.join(BASE, f"E_{arm}_{rep}_*")), key=os.path.getmtime)
    if not dirs:
        return None
    p = os.path.join(dirs[-1], "summary.txt")
    if not os.path.exists(p):
        return None
    txt = open(p, encoding="utf-8").read()
    m = re.search(r"mean=([\d.]+)s p50=([\d.]+)s p90=([\d.]+)s p99=([\d.]+)s", txt)
    if not m:
        return None
    sp = os.path.join(dirs[-1], "slow_probe.txt")
    slow = None
    if os.path.exists(sp):
        try:
            slow = float(open(sp, encoding="utf-8").read().strip())
        except ValueError:
            slow = None
    return {"mean": float(m.group(1)), "p50": float(m.group(2)),
            "p90": float(m.group(3)), "p99": float(m.group(4)), "slow": slow}


data = {}
for arm in ARMS:
    rs = [load(arm, r) for r in REPS]
    rs = [x for x in rs if x]
    if rs:
        data[arm] = rs

if not data or "full" not in data:
    print("（还没有 E 实验数据；GPU 空出来后跑 run_E.sh）")
    raise SystemExit(0)

print("=" * 84)
print("实验 E：消融（48 req/s，异构部署）")
print("=" * 84)
print(f"{'臂':<24}{'均值':>9}{'p50':>9}{'p90':>9}{'p99':>9}  极差(均值)")
for arm, name in ARMS.items():
    rs = data.get(arm)
    if not rs:
        continue
    ms = [x["mean"] for x in rs]
    slows = sorted({x.get("slow") for x in rs if x.get("slow")})
    print(f"{name:<24}{statistics.median(ms):>8.3f}s"
          f"{statistics.median([x['p50'] for x in rs]):>8.3f}s"
          f"{statistics.median([x['p90'] for x in rs]):>8.3f}s"
          f"{statistics.median([x['p99'] for x in rs]):>8.3f}s"
          f"  [{min(ms):.3f},{max(ms):.3f}]  慢机={slows}")

full = statistics.median([x["mean"] for x in data["full"]])
full90 = statistics.median([x["p90"] for x in data["full"]])
full99 = statistics.median([x["p99"] for x in data["full"]])

print("\n" + "=" * 84)
print("去掉某项机制后，时延上升多少（= 该机制的贡献）")
print("=" * 84)
print(f"{'去掉':<22}{'均值↑':>9}{'目标':>10}{'达标':>6}{'p90↑':>9}{'p99↑':>9}")
for arm, target in (("no_prio", 38.8), ("no_disp", 10.6)):
    rs = data.get(arm)
    if not rs:
        continue
    m = statistics.median([x["mean"] for x in rs])
    p9 = statistics.median([x["p90"] for x in rs])
    p99 = statistics.median([x["p99"] for x in rs])
    up = 100 * (m - full) / full
    print(f"{ARMS[arm]:<22}{up:>8.1f}%{target:>9.1f}%{'✅' if up >= target * 0.8 else '❌':>6}"
          f"{100*(p9-full90)/full90:>8.1f}%{100*(p99-full99)/full99:>8.1f}%")

print("\n注：目标线来自 Kairos 论文（优先级 38.8%、内存派发 9.5~10.6%）。")
print("    我们是异构部署（含慢 3 倍的 3080），派发的贡献预计**高于** 10.6%。")
