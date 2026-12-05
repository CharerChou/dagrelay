#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成 multi_turn_chat 的两个档位（TURNS 可配），并验证 LCP 关系。

为什么要两档：
  · T=3 时 token 加权覆盖率约 56%，低于 Preble 论文的 85%~97% 区间；
  · 提高轮数是**忠实于 Preble 的 workload 家族**（它的 data_gen 就有 --turns 参数），
    不是调参让结果好看 —— 但**两档都要报**，让读者看到敏感性。
"""
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
import io
import json
import os
import random
import string

BASE = f"{_BASE}/Kairos/data"
PREAMBLE = ("You are continuing a conversation. The conversation history follows, "
            "then answer the last line.\n\n")
CHARS = string.ascii_letters + string.digits


def build(turns, base_len, n_conv, seed=42, path=None):
    random.seed(seed)
    rows = []
    qid = 0
    for c in range(n_conv):
        ctx = ""
        for t in range(turns):
            ctx = ctx + "".join(random.choices(CHARS, k=base_len)) + "\n"
            prompt = PREAMBLE + ctx + "\nReply with one token.\nAnswer:"
            rows.append({
                "qid": f"pm{qid}", "tid": f"c{c}", "turn": t,
                "dataset": "gsm8k", "task_type": "gsm8k",
                "question": prompt, "answer": "",
                "shape": 1, "n_steps": 1, "n_branches": 1,
                "steps": [{
                    "sid": "s1", "kind": "solve", "deps": [],
                    "reuse_key": None,
                    "own_prompt": prompt,
                    "skey_body": PREAMBLE + ctx,   # 正式实验前改为纯 ctx（A2）
                    "suffix": "\nAnswer:",
                }],
            })
            qid += 1
    if path:
        io.open(path, "w", encoding="utf-8", newline="\n").write(
            "\n".join(json.dumps(x, ensure_ascii=False) for x in rows) + "\n")
    return rows


def lcp(a, b):
    n = min(len(a), len(b))
    i = 0
    while i < n and a[i] == b[i]:
        i += 1
    return i


def check(rows, turns, label):
    """验证：同一对话内，后一轮与前一轮的 LCP 应等于"前一轮长度 − 指令长度"。"""
    print(f"\n[{label}] LCP 关系验证（对话 0）")
    ps = [r["steps"][0]["own_prompt"] for r in rows[:turns]]
    instr = len("\nReply with one token.\nAnswer:")
    for i in range(1, len(ps)):
        l = lcp(ps[i], ps[i - 1])
        expected = len(ps[i - 1]) - instr
        print(f"  turn{i} vs turn{i-1}: LCP={l}  期望={expected}  "
              f"{'✓' if l == expected else '✗'}   覆盖率={l/len(ps[i])*100:.1f}%")


print("=== 生成两档 ===")
r3 = build(turns=3, base_len=200, n_conv=40, path=os.path.join(BASE, "preble_mt_t3.jsonl"))
print(f"  preble_mt_t3.jsonl : {len(r3)} 请求")
r10 = build(turns=10, base_len=100, n_conv=40, path=os.path.join(BASE, "preble_mt_t10.jsonl"))
print(f"  preble_mt_t10.jsonl: {len(r10)} 请求")

check(r3, 3, "T=3")
check(r10, 10, "T=10")