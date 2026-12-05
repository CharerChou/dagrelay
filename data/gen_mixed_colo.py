#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""P0-2 共置（co-located）负载生成器。

把两类负载按比例混流成一条 trace：
  · preble_tip —— 6 步工作流、前缀高共享（L1/L2 都活跃）
  · wf200      —— 1~4 步工作流、几乎无跨请求共享（阴性对照）

输出：
  data/datasets/colo_<tag>.jsonl   交错后的数据集（顺序与 trace 一致）
  data/traces/colo_<tag>_<rate>tps.csv  到达时间戳

用法：
  python data/gen_mixed_colo.py --tip 25 --wf 25 --rate 4 --tag tip25_wf25
"""
import argparse
import json
import os
import random

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def load(p):
    with open(p, encoding="utf-8") as fh:
        return [json.loads(l) for l in fh if l.strip()]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tip", type=int, default=25)
    ap.add_argument("--wf", type=int, default=25)
    ap.add_argument("--rate", type=float, default=4.0, help="总到达率 req/s")
    ap.add_argument("--tag", default="tip25_wf25")
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--sep", action="store_true",
                    help="重复对在时间上分离：前半首次、后半重复（忠实 preble_tip 原始布局）")
    ap.add_argument("--pair", action="store_true",
                    help="tip 按 tid 整组抽样（保留重复对，使 L1 能命中）")
    a = ap.parse_args()

    rnd = random.Random(a.seed)
    tip = load(os.path.join(ROOT, "data/datasets/preble_tip.jsonl"))
    wf = load(os.path.join(ROOT, "data/datasets/wf200.jsonl"))

    if a.pair:
        # 按 tid 分组，抽若干组，取**每组全部重复**，直到达到目标条数
        from collections import OrderedDict
        groups = OrderedDict()
        for r in tip:
            groups.setdefault(str(r.get("tid") or r.get("qid")), []).append(r)
        keys = list(groups.keys())
        rnd.shuffle(keys)
        tip_s = []
        for k in keys:
            if len(tip_s) + len(groups[k]) > a.tip:
                continue
            tip_s.extend(groups[k])
            if len(tip_s) >= a.tip:
                break
        print("  [pair] tip 分 %d 组，取 %d 组 → %d 条（每组重复数=%d）"
              % (len(keys), len({r.get("tid") for r in tip_s}), len(tip_s),
                 len(groups[keys[0]]) if keys else 0))
    else:
        tip_s = rnd.sample(tip, min(a.tip, len(tip)))
    wf_s = rnd.sample(wf, min(a.wf, len(wf)))

    rows, mix = [], []

    if a.sep:
        # 分离布局：每个 tid 的"首次"排在前半段，"重复"排在后半段，
        # 与 preble_tip 原始布局一致，保证前一次已完成、后一次才能命中。
        from collections import OrderedDict
        g = OrderedDict()
        for r in tip_s:
            g.setdefault(str(r.get("tid") or r.get("qid")), []).append(r)
        firsts = [v[0] for v in g.values() if len(v) >= 1]
        seconds = [x for v in g.values() for x in v[1:]]
        rnd.shuffle(firsts); rnd.shuffle(seconds)

        def interleave(a_list, b_list):
            out, i, j = [], 0, 0
            while i < len(a_list) or j < len(b_list):
                # 按剩余量比例交错
                take_a = j >= len(b_list) or (i < len(a_list) and
                                              rnd.random() < len(a_list) / max(1, (len(a_list) - i) + (len(b_list) - j)))
                if take_a:
                    out.append(("tip", a_list[i])); i += 1
                else:
                    out.append(("wf", b_list[j])); j += 1
            return out

        n_wf_half = len(wf_s) // 2
        seq = interleave(firsts, wf_s[:n_wf_half]) + interleave(seconds, wf_s[n_wf_half:])
        for kind, r0 in seq:
            r = dict(r0); r["_colo"] = kind
            rows.append(r); mix.append(kind)
    else:
        # 交错：保证两类在时间上均匀分布（不是先跑完一类再跑另一类）
        ti = wi = 0
        while ti < len(tip_s) or wi < len(wf_s):
            take_tip = wi >= len(wf_s) or (ti < len(tip_s) and
                                           rnd.random() < len(tip_s) / max(1, (len(tip_s) - ti) + (len(wf_s) - wi)))
            if take_tip:
                r = dict(tip_s[ti]); r["_colo"] = "tip"; ti += 1
            else:
                r = dict(wf_s[wi]); r["_colo"] = "wf"; wi += 1
            rows.append(r)
            mix.append(r["_colo"])

    # 到达时间：固定间隔（可复核、可复现）
    gap = 1.0 / a.rate
    base = 0.0
    ds = os.path.join(ROOT, "data/datasets/colo_%s.jsonl" % a.tag)
    tr = os.path.join(ROOT, "data/traces/colo_%s_%gtps.csv" % (a.tag, a.rate))

    with open(ds, "w", encoding="utf-8") as fh:
        for r in rows:
            fh.write(json.dumps(r, ensure_ascii=False) + "\n")

    # trace 用绝对时间戳（frontend 会减去首条作为相对偏移）
    import datetime
    t0 = datetime.datetime(2026, 1, 1, 0, 0, 0)
    with open(tr, "w", encoding="utf-8") as fh:
        fh.write("TIMESTAMP\n")
        for i in range(len(rows)):
            ts = t0 + datetime.timedelta(seconds=base + i * gap)
            fh.write(ts.strftime("%Y-%m-%d %H:%M:%S.%f") + "\n")

    # 构成打印（验收要求：可复核）
    n_tip = mix.count("tip")
    n_wf = mix.count("wf")
    steps = sum(len(r.get("steps") or []) for r in rows)
    print("生成: %s (%d 条) / %s" % (os.path.relpath(ds, ROOT), len(rows), os.path.relpath(tr, ROOT)))
    print("  构成: tip=%d (%.0f%%)  wf=%d (%.0f%%)  总步数=%d"
          % (n_tip, 100.0 * n_tip / len(rows), n_wf, 100.0 * n_wf / len(rows), steps))
    print("  前 12 条顺序: %s" % "".join("T" if m == "tip" else "W" for m in mix[:12]))
    # 复核：重复对的时间间距（必须 > 单请求时长，否则并发下无法命中）
    _pos = {}
    for _i, _r in enumerate(rows):
        if _r.get("_colo") == "tip":
            _pos.setdefault(str(_r.get("tid") or _r.get("qid")), []).append(_i)
    _gaps = sorted(v[-1] - v[0] for v in _pos.values() if len(v) >= 2)
    if _gaps:
        print("  重复对间距: min=%d median=%d 条  ⇒ 中位 %.2fs"
              % (_gaps[0], _gaps[len(_gaps)//2], _gaps[len(_gaps)//2] * gap))
    print("  到达率: %.1f req/s  间隔 %.3fs  总时长 %.1fs"
          % (a.rate, gap, (len(rows) - 1) * gap))


if __name__ == "__main__":
    main()
