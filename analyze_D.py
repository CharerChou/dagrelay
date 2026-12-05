
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""实验 D（更大模型）分析：口径同 A，但换成 Qwen2.5-14B-Instruct。

目标线（Kairos 原文，Llama2-13B）：
  vs Parrot 均值 −42.1~57.4%
  vs Ayo    均值 −21.8~24.6%
"""
import glob
import os
import re
import statistics

BASE = f"{_BASE}/e2e"
ARMS = {"parrot": "Parrot（FCFS+RR）", "ayo": "Ayo（优先级+RR）", "ours": "我们"}
REPS = [1, 2, 3]
TARGET = {"parrot": 42.1, "ayo": 21.8}


def load(arm, rep):
    dirs = sorted(glob.glob(os.path.join(BASE, f"D_{arm}_{rep}_*")), key=os.path.getmtime)
    if not dirs:
        return None
    p = os.path.join(dirs[-1], "summary.txt")
    if not os.path.exists(p):
        return None
    txt = open(p, encoding="utf-8").read()
    m = re.search(r"mean=([\d.]+)s p50=([\d.]+)s p90=([\d.]+)s p99=([\d.]+)s", txt)
    if not m:
        return None
    return {"mean": float(m.group(1)), "p90": float(m.group(3)), "p99": float(m.group(4))}


data = {}
for arm in ARMS:
    rs = [load(arm, r) for r in REPS]
    rs = [x for x in rs if x]
    if rs:
        data[arm] = rs

if "ours" not in data:
    print("（还没有 D 实验数据；GPU 空出来后跑 run_D.sh）")
    raise SystemExit(0)

print("=" * 76)
print("实验 D：更大模型（Qwen2.5-14B-Instruct，16 req/s）")
print("=" * 76)
print(f"{'臂':<22}{'均值':>9}{'p90':>9}{'p99':>9}  极差(均值)")
for arm, name in ARMS.items():
    rs = data.get(arm)
    if not rs:
        continue
    ms = [x["mean"] for x in rs]
    print(f"{name:<22}{statistics.median(ms):>8.3f}s"
          f"{statistics.median([x['p90'] for x in rs]):>8.3f}s"
          f"{statistics.median([x['p99'] for x in rs]):>8.3f}s"
          f"  [{min(ms):.3f},{max(ms):.3f}]")

ours = statistics.median([x["mean"] for x in data["ours"]])
print(f"\n{'对手':<12}{'均值↓':>9}{'目标':>10}{'达标':>6}{'p90↓':>9}")
for opp in ("parrot", "ayo"):
    base = data.get(opp)
    if not base:
        continue
    b = statistics.median([x["mean"] for x in base])
    b90 = statistics.median([x["p90"] for x in base])
    o90 = statistics.median([x["p90"] for x in data["ours"]])
    dm = 100 * (ours - b) / b
    dp = 100 * (o90 - b90) / b90
    print(f"{opp:<12}{dm:>8.1f}%{-TARGET[opp]:>9.1f}%"
          f"{'✅' if dm <= -TARGET[opp] else '❌':>6}{dp:>8.1f}%")
