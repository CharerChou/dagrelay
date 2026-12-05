#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""离线统计「前缀共享」—— 同时给出三种口径，避免用一个数字自欺。

口径定义：
  (A) **token 加权前缀覆盖率** = Σ LCP_i / Σ len_i
      含义：整份工作负载中，有多大比例的 prompt token 是"之前已经算过的前缀"。
      ⇒ **这是最有经济意义的**，直接对应"能省多少 prefill"。
  (B) **请求级覆盖率** = (# 有共享前缀的请求) / n
      含义：有多少比例的请求能命中别人的前缀。
      ⚠️ **这个口径会被"统一 preamble"轻易拉高到 ~100%**，因为它只看"有没有"，
         不看"有多少"。论文报的 85%~97% 是这一类口径，必须与此区分。
  (C) **会话内占比** = LCP_i 来自同一 tid 的请求的占比
      含义：共享是"多轮对话内部"产生的，还是"跨请求"产生的。
      ⇒ 用来区分 L2（轮内增长）与 L1（跨请求语义重复）。

用法：python share_rate.py <dataset.jsonl> [...]
"""
import io
import json
import sys


def load_prompts(path):
    out = []
    for line in io.open(path, encoding="utf-8"):
        line = line.strip()
        if not line:
            continue
        r = json.loads(line)
        for st in (r.get("steps") or []):
            if st.get("deps"):
                continue
            p = st.get("own_prompt") or r.get("question") or ""
            if p:
                out.append((r.get("tid") or r.get("qid") or "", p))
    return out


def lcp_len(a, b):
    n = min(len(a), len(b))
    i = 0
    while i < n and a[i] == b[i]:
        i += 1
    return i


def analyze(path):
    items = load_prompts(path)
    if not items:
        return None
    tot_len = tot_lcp = 0
    has_share = 0
    intra = 0
    shares = []
    for i, (tid, p) in enumerate(items):
        best, best_tid = 0, None
        for j in range(i):
            l = lcp_len(p, items[j][1])
            if l > best:
                best, best_tid = l, items[j][0]
        tot_len += len(p)
        tot_lcp += best
        shares.append(best / max(1, len(p)))
        if best > 0:
            has_share += 1
            if best_tid == tid:
                intra += 1
    n = len(items)
    return dict(
        n=n, avg_len=tot_len / n,
        A=tot_lcp / max(1, tot_len),          # token 加权前缀覆盖率
        B=has_share / n,                       # 请求级覆盖率
        C=(intra / has_share) if has_share else 0.0,   # 共享里"会话内"占比
        mean_share=sum(shares) / n,            # 逐请求平均（供参考）
    )


if __name__ == "__main__":
    print(f"{'负载':<40}{'请求':>5}{'均长':>7}{'A:token加权':>12}{'B:请求级':>10}"
          f"{'C:会话内占比':>13}{'逐请求均值':>11}")
    print("-" * 100)
    for p in sys.argv[1:]:
        r = analyze(p)
        name = p.split("/")[-1]
        if not r:
            print(f"{name:<40}(无数据)")
            continue
        print(f"{name:<40}{r['n']:>5}{r['avg_len']:>7.0f}"
              f"{r['A']*100:>11.1f}%{r['B']*100:>9.1f}%"
              f"{r['C']*100:>12.1f}%{r['mean_share']*100:>10.1f}%")
    print()
    print("A = Σ最长公共前缀 / Σprompt长度 —— 最有经济意义（能省多少 prefill）")
    print("B = 有共享前缀的请求占比 —— 会被统一 preamble 轻易拉高，勿单独引用")
    print("C = 共享里来自同一会话的比例 —— 高 ⇒ L2(轮内增长)主导；低 ⇒ L1(跨请求)主导")
