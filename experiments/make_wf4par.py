# -*- coding: utf-8 -*-
"""生成 wf4par：GSM8K 真答案 + 并行兄弟（共享 reuse_key）。

用途：LAS 需要一个"可判分 + 有并行兄弟"的负载才能测。
注意：必须配 CERES_WF_PLAN_MODE=static，否则 dynamic plan 会重写 DAG 并丢掉 reuse_key。
"""
import json
import os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "data/datasets/wf200.jsonl")
DST = os.path.join(ROOT, "data/datasets/wf4par.jsonl")
SUF = "\n\nSolve it step by step, then end with 'Final answer: <number>'.\nSolution:"

rows = []
for i, line in enumerate(open(SRC, encoding="utf-8")):
    if i >= 50:
        break
    r = json.loads(line)
    r["steps"] = [
        {"sid": "s1", "kind": "plan", "deps": [], "reuse_key": None,
         "suffix": "\n\nWrite a one-line plan for solving this problem.\nPlan:"},
        {"sid": "s2a", "kind": "solve", "deps": ["s1"], "reuse_key": "solve:main", "suffix": SUF},
        {"sid": "s2b", "kind": "solve", "deps": ["s1"], "reuse_key": "solve:main", "suffix": SUF},
        {"sid": "s3", "kind": "refine", "deps": ["s2a", "s2b"], "reuse_key": None,
         "suffix": "\n\nRestate the final number clearly in one line.\nFinal answer:"},
    ]
    r.update({"n_steps": 4, "n_branches": 2, "shape": 4})
    rows.append(r)

with open(DST, "w", encoding="utf-8") as fh:
    for r in rows:
        fh.write(json.dumps(r, ensure_ascii=False) + "\n")
print("写出 %s：%d 条" % (DST, len(rows)))
