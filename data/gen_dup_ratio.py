#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""G2 负载生成器：可控 L1 命中率的同构负载。

思路：用 preble_tip 的 25 个 topic 作"种子"，按目标重复率 r 生成 N 条请求：
  · 前 n_seed = round(N*(1-r)) 条是**互不相同**的种子（按 --sep 先跑完）
  · 其余 N-n_seed 条是**种子的重复**（放后面，保证种子已完成 ⇒ L1 可命中）
所以 **L1 命中率（按请求）= r**，每个重复请求的 6 步全命中 ⇒ 按步也是 r。

用法：
  python data/gen_dup_ratio.py --n 24 --ratio 0.5 --rate 2 --tag r50
"""
import argparse
import datetime
import json
import os
import random

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--n", type=int, default=24, help="总请求数（≤25，用 tip 的 topic 数上限）")
    ap.add_argument("--ratio", type=float, default=0.5, help="目标 L1 命中率（按请求）")
    ap.add_argument("--rate", type=float, default=2.0, help="到达率 req/s")
    ap.add_argument("--tag", default="r50")
    ap.add_argument("--seed", type=int, default=11)
    ap.add_argument("--gap-seed-dup", type=float, default=0.0,
                    help="种子块与重复块之间的静默间隔（秒）")
    a = ap.parse_args()

    rnd = random.Random(a.seed)
    rows = [json.loads(l) for l in
            open(os.path.join(ROOT, "data/datasets/preble_tip.jsonl"), encoding="utf-8") if l.strip()]

    # 按 tid 分组（tip 是 25 topic × 2 次），每组取第一条作为种子
    groups = {}
    for r in rows:
        groups.setdefault(str(r.get("tid") or r.get("qid")), []).append(r)
    keys = list(groups.keys())
    rnd.shuffle(keys)
    n = min(a.n, len(keys))
    seeds = [groups[k][0] for k in keys[:n]]

    # 至少留 1 个种子：ratio=1.0 时实际可达 1.0 不可能（没有种子就没有可重复对象）
    n_dup = min(n - 1, int(round(n * a.ratio)))
    n_seed = n - n_dup
    assert n_seed >= 1

    seq = []
    for i in range(n_seed):
        r = dict(seeds[i]); r["_role"] = "seed"; seq.append(r)
    for i in range(n_dup):
        r = dict(seeds[rnd.randrange(n_seed)]); r["_role"] = "dup"; seq.append(r)

    # 顺序：种子全在前，重复在后（保证种子已完成，L1 才能命中）
    seq.sort(key=lambda x: 0 if x["_role"] == "seed" else 1)

    ds = os.path.join(ROOT, "data/datasets/dup_%s.jsonl" % a.tag)
    tr = os.path.join(ROOT, "data/traces/dup_%s_%gtps.csv" % (a.tag, a.rate))
    with open(ds, "w", encoding="utf-8") as fh:
        for r in seq:
            fh.write(json.dumps(r, ensure_ascii=False) + "\n")

    gap = 1.0 / a.rate
    t0 = datetime.datetime(2026, 1, 1)
    ts, t = [], 0.0
    for i in range(len(seq)):
        ts.append(t)
        t += gap
        # 从最后一个 seed 到第一个 dup 之间，插入静默间隔（用 n_seed 判断）
        if a.gap_seed_dup > 0 and i == n_seed - 1 and n_dup > 0:
            t += a.gap_seed_dup
    with open(tr, "w", encoding="utf-8") as fh:
        fh.write("TIMESTAMP\n")
        for x in ts:
            fh.write((t0 + datetime.timedelta(seconds=x)).strftime("%Y-%m-%d %H:%M:%S.%f") + "\n")

    roles = [r["_role"] for r in seq]
    print("生成 dup_%s: n=%d  seed=%d  dup=%d  目标L1=%.0f%%"
          % (a.tag, len(seq), roles.count("seed"), roles.count("dup"), 100 * a.ratio))
    print("  顺序: %s" % "".join("S" if x == "seed" else "D" for x in roles))
    print("  速率 %.1f req/s  总时长 %.1fs" % (a.rate, (len(seq) - 1) * gap))


if __name__ == "__main__":
    main()
