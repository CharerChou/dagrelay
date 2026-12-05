#!/usr/bin/env python3
"""造带"重叠率旋钮"的数据集（目标 §6.5）。

设计要点（为什么这么造）：
  · 每个问题 = 2 个**独立**基础子问题 + 1 个合并步。
  · 基础子问题的**文本完全相同**才可能被逐字复用；
    若让"前一步的结果喂给后一步"，文本就依赖上一步的值，无法复用。
  · 重叠率 r = 基础子问题实例中，之前题目已用过的比例。
    于是题级重复率 ≈ r，且**被复用的答案是一个与题目无关的固定数值** —— 天然安全。

输出：data/knob{0,20,40,60}.jsonl，并打印离线可复用性统计。
"""
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
import io
import json
import os
import random
import re
from collections import Counter

OUT_DIR = f"{_BASE}/Kairos/data"
N_Q = 120
N_BASE = 5000
SEED = 20261201


# C1_STRUCT_CTX：RAW-RAG 指出"有用的证据既包括答案值，也包括推导它所需的关系"。
# 我们之前的 own_prompt 是**完全自包含**的，把"这一问在整题中的位置"切掉了，
# 这可能是构造负载上 acc 只有 52.5% 的原因。这里补一句结构说明（不含任何数值，
# 因此不影响可复用性），用 knob40b 与 knob40 对照。
C1_STRUCT_CTX = ("This is one of two independent sub-questions of a larger problem. "
                 "Answer only this sub-question.\n")


def hkey(text: str) -> str:
    """T3 第②层：键必须含**参数指纹**，且用"子问题文本"而不是"结果值"。

    反例（本脚本最初就是这么写的）：key = f"sum:{结果}"。
    不同题目只要和相同就撞键 -> 会拿 A 题的答案去回答 B 题 —— 正是历史上 −24pp 的错误复用。
    正确做法：键 = 规范化文本的哈希。文本完全一致才可能复用，安全性由构造保证。
    """
    import hashlib
    t = re.sub(r"\s+", " ", (text or "").strip().lower())
    return "h:" + hashlib.md5(t.encode("utf-8")).hexdigest()[:12]


def make_base(i, rng):
    kind = rng.choice(["sum", "mul", "pct"])
    if kind == "sum":
        nums = [rng.randint(11, 99) for _ in range(3)]
        text = ("Add the following numbers: " + ", ".join(map(str, nums)) +
                ". Give only the number.")
        val = sum(nums)
        key = hkey(text)
    elif kind == "mul":
        a, b = rng.randint(3, 19), rng.randint(4, 24)
        text = f"Multiply {a} by {b}. Give only the number."
        val = a * b
        key = hkey(text)
    else:
        p, x = rng.choice([10, 20, 25, 50]), rng.randint(40, 480)
        text = f"What is {p}% of {x}? Give only the number."
        val = p * x // 100
        key = hkey(text)
    return {"bid": f"b{i}", "key": key, "text": text, "val": val}


def build(r_knob: float, rng):
    base = [make_base(i, rng) for i in range(N_BASE)]
    used = []          # 已被前面题目用过的 base 下标
    rows = []
    hits = 0
    total = 0
    for qi in range(N_Q):
        picks = []
        for _ in range(2):
            total += 1
            if used and rng.random() < r_knob:
                j = rng.choice(used)
                hits += 1
            else:
                j = rng.randrange(N_BASE)
            picks.append(j)
            if j not in used:
                used.append(j)
        a, b = base[picks[0]], base[picks[1]]
        ans = a["val"] + b["val"]
        # F2：叶子子问题必须是**自包含**的（own_prompt），否则不同题目里的
        # 同一子问题会因为 base_q 不同而 prompt 不同，缓存必然返回错答案。
        steps = [
            {"sid": "s1", "kind": "solve", "deps": [], "reuse_key": a["key"],
             "own_prompt": (C1_STRUCT_CTX + a["text"] +
                            "\nEnd with 'Final answer: <number>'.\nSolution:"),
             "suffix": "\n\nSolution:"},
            {"sid": "s2", "kind": "solve", "deps": [], "reuse_key": b["key"],
             "own_prompt": (C1_STRUCT_CTX + b["text"] +
                            "\nEnd with 'Final answer: <number>'.\nSolution:"),
             "suffix": "\n\nSolution:"},
            {"sid": "s3", "kind": "combine", "deps": ["s1", "s2"],
             "reuse_key": "combine:sum2",
             "suffix": "\n\nAdd the two numbers above. End with 'Final answer: <number>'.\nSolution:"},
        ]
        question = (a["text"] + "\n" + b["text"] +
                    "\nThen add the two results.\nFinal answer:")
        rows.append({
            "qid": f"k{qi}", "tid": f"t{qi}", "dataset": "gsm8k",
            "task_type": "gsm8k", "question": question,
            "answer": f"The answer is {ans}.",
            "shape": 1, "n_steps": 3, "n_branches": 1,
            "steps": steps,
        })
    return rows, (hits, total)


print("=== 生成带重叠率旋钮的数据集 ===")
for r in (0.0, 0.2, 0.4, 0.6):
    rng = random.Random(SEED)          # 同一 seed，保证四档可比
    rows, (hits, total) = build(r, rng)
    _suffix = "b" if os.environ.get("CERES_KNOB_CTX", "0") == "1" else ""
    p = os.path.join(OUT_DIR, f"knob{int(r*100)}{_suffix}.jsonl")
    io.open(p, "w", encoding="utf-8", newline="\n").write(
        "\n".join(json.dumps(x, ensure_ascii=False) for x in rows) + "\n")

    # 离线统计
    qs = [x["question"] for x in rows]
    keys = [st["reuse_key"] for x in rows for st in x["steps"]]
    sub_keys = [st["reuse_key"] for x in rows for st in x["steps"] if st["kind"] == "solve"]
    cnt = Counter(sub_keys)
    repeated = sum(v - 1 for v in cnt.values() if v > 1)
    print(f"  knob{int(r*100)}: 题数={len(rows)}  "
          f"子问题实例重复率={100*hits/total:.1f}%  "
          f"题面精确重复={len(qs)-len(set(qs))}  "
          f"子问题键唯一={len(cnt)}/{len(sub_keys)}  "
          f"可复用实例={repeated} ({100*repeated/max(1,len(sub_keys)):.1f}%)")

print()
print("=== 判定（目标 §六：潜力 ≥15% 才投入端到端）===")
print("  若 knob40 的可复用实例比例 ≥15%，则作为 P4 的端到端实验负载。")