#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""G3：造突发（burst）trace —— 4 tps 基底 + 中段 3× 尖峰。

TokenFlow（EuroSys'26）指出的缺口：现有评估多为稳态到达，突发下调度行为不同。
"""
import argparse
import datetime
import json
import os
import random

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default="data/datasets/preble_tip.jsonl")
    ap.add_argument("--n", type=int, default=50)
    ap.add_argument("--base-rate", type=float, default=4.0)
    ap.add_argument("--burst-mul", type=float, default=3.0)
    ap.add_argument("--burst-frac", type=float, default=0.3, help="尖峰覆盖的请求比例")
    ap.add_argument("--tag", default="burst")
    ap.add_argument("--seed", type=int, default=3)
    a = ap.parse_args()

    rows = [json.loads(l) for l in open(os.path.join(ROOT, a.src), encoding="utf-8") if l.strip()]
    rnd = random.Random(a.seed)
    if len(rows) >= a.n:
        rows = rows[:a.n]
    n = len(rows)

    # 中段 [lo, hi) 为尖峰区
    lo = int(n * (1 - a.burst_frac) / 2)
    hi = lo + int(n * a.burst_frac)

    gap_base = 1.0 / a.base_rate
    gap_burst = 1.0 / (a.base_rate * a.burst_mul)

    t = 0.0
    stamps = []
    for i in range(n):
        stamps.append(t)
        gap = gap_burst if lo <= i < hi else gap_base
        t += gap

    ds = os.path.join(ROOT, "data/datasets/%s_%s.jsonl" % (a.tag, os.path.basename(a.src).replace(".jsonl", "")))
    tr = os.path.join(ROOT, "data/traces/%s_%s_%gtps.csv" % (a.tag, os.path.basename(a.src).replace(".jsonl", ""), a.base_rate))
    with open(ds, "w", encoding="utf-8") as fh:
        for r in rows:
            fh.write(json.dumps(r, ensure_ascii=False) + "\n")
    t0 = datetime.datetime(2026, 1, 1)
    with open(tr, "w", encoding="utf-8") as fh:
        fh.write("TIMESTAMP\n")
        for s in stamps:
            fh.write((t0 + datetime.timedelta(seconds=s)).strftime("%Y-%m-%d %H:%M:%S.%f") + "\n")

    print("生成 %s (n=%d)" % (os.path.relpath(ds, ROOT), n))
    print("  尖峰区间: 第 %d~%d 条（%.0f%%），速率 %.1f→%.1f tps"
          % (lo, hi - 1, 100 * a.burst_frac, a.base_rate, a.base_rate * a.burst_mul))
    print("  总时长 %.1fs（等效平均 %.2f tps）" % (t, n / max(1e-9, t)))
    print("  前 20 条到达时刻: %s" % ", ".join("%.2f" % s for s in stamps[:20]))


if __name__ == "__main__":
    main()
