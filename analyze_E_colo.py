
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""实验 E（共置版）分析：共置负载下，去掉优先级/派发的代价。

读 e2e/EC_<arm>_<rep>*/summary.txt（共置汇总格式：[app] / [ALL ] 行）
用 [ALL ] 的加权均值做对比。
"""
import glob
import os
import re
import statistics

BASE = f"{_BASE}/e2e"
ARMS = {"full": "完整", "no_prio": "去掉优先级", "no_disp": "去掉派发", "none": "都去掉"}
REPS = [1, 2, 3]


def load(arm, rep):
    dirs = sorted(glob.glob(os.path.join(BASE, f"EC_{arm}_{rep}_*")), key=os.path.getmtime)
    if not dirs:
        return None
    sp = os.path.join(dirs[-1], "summary.txt")
    if not os.path.exists(sp):
        return None
    txt = open(sp, encoding="utf-8").read()
    m = re.search(r"\[ALL \] n=(\d+) wmean=([\d.]+)s", txt)
    if not m:
        return None
    return {"n": int(m.group(1)), "wmean": float(m.group(2))}


data = {}
for arm in ARMS:
    rs = [load(arm, r) for r in REPS]
    rs = [x for x in rs if x]
    if rs:
        data[arm] = rs

if "full" not in data:
    print("（还没有共置消融数据；GPU 空出来后跑 run_E_colo.sh）")
    raise SystemExit(0)

print("=" * 70)
print("实验 E（共置）：去掉机制后的代价")
print("=" * 70)
full = statistics.median([x["wmean"] for x in data["full"]])
print(f"{'臂':<14}{'加权均值':>12}{'vs 完整':>10}")
for arm, name in ARMS.items():
    rs = data.get(arm)
    if not rs:
        continue
    m = statistics.median([x["wmean"] for x in rs])
    print(f"{name:<14}{m:>11.3f}s{100*(m-full)/full:>9.1f}%")

print("\n目标线（Kairos）：去掉优先级 → +38.8%；去掉派发 → +9.5~10.6%")
