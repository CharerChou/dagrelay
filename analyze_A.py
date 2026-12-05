
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""实验 A 结果分析：三方对比 + 目标线表格（GPU 一到就能填）。

用法：python analyze_A.py
读 e2e/A_<arm>_r<rate>_<rep>*/summary.txt
"""
import glob
import os
import re
import statistics

BASE = f"{_BASE}/e2e"
ARMS = {"parrot": "Parrot（FCFS+RR）", "ayo": "Ayo（优先级+RR）", "ours": "我们（结构+DualMap）"}
RATES = [8, 16, 24, 32]
REPS = [1, 2, 3]
TARGET = {"parrot": {"mean": 17.8, "p90": 19.1}, "ayo": {"mean": 5.8, "p90": 13.4}}


def load(arm, rate, rep):
    # 同时支持正式版 A_<arm>_r<rate>_<rep> 和最小版 Amin_<arm>_<rate>
    pat = os.path.join(BASE, f"A_{arm}_r{rate}_{rep}_*")
    if not glob.glob(pat):
        pat = os.path.join(BASE, f"Amin_{arm}_{rate}_r{rep}_*")   # 新版：带 rep
    if not glob.glob(pat):
        pat = os.path.join(BASE, f"Amin_{arm}_{rate}_*")           # 旧版：单次
    dirs = sorted(glob.glob(pat), key=os.path.getmtime)
    if not dirs:
        return None
    p = os.path.join(dirs[-1], "summary.txt")
    if not os.path.exists(p):
        return None
    txt = open(p, encoding="utf-8").read()
    sp = os.path.join(dirs[-1], "slow_probe.txt")
    slow = None
    if os.path.exists(sp):
        try:
            slow = float(open(sp, encoding="utf-8").read().strip())
        except ValueError:
            slow = None
    m = re.search(r"mean=([\d.]+)s p50=([\d.]+)s p90=([\d.]+)s p99=([\d.]+)s", txt)
    if not m:
        return None
    return {"mean": float(m.group(1)), "p50": float(m.group(2)),
            "p90": float(m.group(3)), "p99": float(m.group(4)), "slow": slow}


def med(vals):
    return statistics.median(vals) if vals else None


def spread(vals):
    return (min(vals), max(vals)) if vals else (None, None)


print("=" * 96)
print("实验 A：单应用端到端（异构：4×6000 + 本机 3080）")
print("=" * 96)

data = {}
for rate in RATES:
    for arm in ARMS:
        rs = [load(arm, rate, r) for r in REPS]
        rs = [x for x in rs if x]
        if rs:
            data[(rate, arm)] = rs

if not data:
    print("\n（还没有 A 实验的数据；GPU 空出来后跑 run_A.sh）")
else:
    print(f"\n{'λ':>4} {'臂':<22}{'均值':>9}{'p50':>9}{'p90':>9}{'p99':>9}  极差(均值)")
    for rate in RATES:
        for arm, name in ARMS.items():
            rs = data.get((rate, arm))
            if not rs:
                continue
            ms = [x["mean"] for x in rs]
            lo, hi = spread(ms)
            print(f"{rate:>4} {name:<22}{med(ms):>8.3f}s"
                  f"{med([x['p50'] for x in rs]):>8.3f}s"
                  f"{med([x['p90'] for x in rs]):>8.3f}s"
                  f"{med([x['p99'] for x in rs]):>8.3f}s"
                  f"  [{lo:.3f},{hi:.3f}]"
                  f"  慢机={sorted({x.get('slow') for x in rs if x.get('slow')})}")
        print()

    print("=" * 96)
    print("目标线 vs 实测（vs Parrot / vs Ayo，负值=我们更快）")
    print("=" * 96)
    print(f"{'λ':>4} {'对手':<10}{'均值↓':>9}{'目标':>12}{'达标':>6}{'p90↓':>9}{'目标':>12}{'达标':>6}")
    for rate in RATES:
        ours = data.get((rate, "ours"))
        if not ours:
            continue
        for opp in ("parrot", "ayo"):
            base = data.get((rate, opp))
            if not base:
                continue
            dm = 100 * (med([x["mean"] for x in ours]) - med([x["mean"] for x in base])) / med([x["mean"] for x in base])
            dp = 100 * (med([x["p90"] for x in ours]) - med([x["p90"] for x in base])) / med([x["p90"] for x in base])
            tm, tp = TARGET[opp]["mean"], TARGET[opp]["p90"]
            ok_m = "✅" if dm <= -tm else "❌"
            ok_p = "✅" if dp <= -tp else "❌"
            print(f"{rate:>4} {opp:<10}{dm:>8.1f}%{-tm:>11.1f}%{ok_m:>6}{dp:>8.1f}%{-tp:>11.1f}%{ok_p:>6}")
