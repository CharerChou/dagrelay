# -*- coding: utf-8 -*-
"""v2 执行层：按拓扑序执行阶段子图。

对应 DyFlow 的 executor：
    for o=(Op_k, φ, ψ) in V_t (topological order):
        inputs ← [M[k] for k in ψ]
        r ← π_exec(φ, inputs)
        M[k_r] ← r
"""
from __future__ import annotations

import re
from typing import Dict, Optional

from .memory import Memory
from .types import LLMFn, OpKind, StageGraph, State

_ANSWER_RE = re.compile(r"final answer\s*[:：]\s*(.+)", re.I)
_BOXED_RE = re.compile(r"\\boxed\{([^}]*)\}")

TEMPLATES = {
    OpKind.LOOKUP: ("You are gathering facts. Be compact and factual.",
                    "Question: {q}\nGoal: {goal}\nFacts:"),
    OpKind.ANALYZE: ("You reason over the given material.",
                     "Question: {q}\nGoal: {goal}\nMaterial: {inputs}\nAnalysis:"),
    OpKind.SOLVE: ("Solve the task. Keep reasoning short.",
                   "Question: {q}\nGoal: {goal}\nUseful context: {inputs}\n"
                   "End with a line: Final answer: <answer>\nSolution:"),
    OpKind.VERIFY: ("Check the material for contradictions.",
                    "Material: {inputs}\nQuestion: {q}\nAnswer ok or conflict:"),
    OpKind.TEST: ("Run the checks mentally and report pass or fail.",
                  "Task: {q}\nCandidate: {inputs}\nResult:"),
    OpKind.REFINE: ("Fix the candidate using the feedback.",
                    "Task: {q}\nCandidate: {inputs}\nFeedback: {goal}\nFixed:"),
}


def build_prompt(kind: OpKind, question: str, instruction: str, inputs: str) -> str:
    system, body = TEMPLATES.get(kind, TEMPLATES[OpKind.SOLVE])
    return system + "\n" + body.format(q=question[:1200], goal=instruction,
                                       inputs=(inputs or "(none)")[:1600])


def extract_answer(text: str) -> str:
    t = text or ""
    m = _ANSWER_RE.search(t)
    if m:
        return m.group(1).strip()
    m = _BOXED_RE.search(t)
    if m:
        return m.group(1).strip()
    # 兜底：输出被预算截断、没写出收尾行时，取最后一个数字——
    # 与直连路径的抽取口径一致。否则编排路径会把"没写完"判成"没答案"。
    import re as _re
    nums = _re.findall(r"-?\d+(?:\.\d+)?", t)
    return nums[-1] if nums else ""


class Executor:
    """执行一个阶段子图，返回本阶段的输出键。"""

    def __init__(self, llm: LLMFn, memory: Memory):
        self.llm = llm
        self.memory = memory

    def run_stage(self, graph: StageGraph, question: str, state: State) -> Dict[str, str]:
        produced: Dict[str, str] = {}
        # 与直连对齐用：把每个算子自己的 token 预算统一压到同一个上限之下
        # （operators 里写死了 512/256/160/96，外部无法控制，导致编排链路天然比直连贵）
        import os as _os
        _cap = int(_os.environ.get("CERES_OP_MAX_TOKENS", "0") or 0)
        for op in graph.topo_order():
            if state.calls >= state.budget:
                break
            inputs = self.memory.get_many(op.inputs)
            # 归因实验：编排路径原本用 DyFlow 官方模板（"You are an expert problem solver…"），
            # 与直连/基线用的 MathAgent 模板完全不同。这一步把它换成与直连逐字一致的提示，
            # 以便把"提示差异"从"分解代价"里剥离出来。
            if (_os.environ.get("CERES_ORCH_PROMPT", "dyflow") == "ceres"
                    and op.kind.value in ("solve", "GENERATE_ANSWER")):
                _q = question
                if _os.environ.get("CERES_Q_WRAP", "list") == "list":
                    _q = f"['{question}']"
                prompt = ("You are a math expert. Solve the problem step by step.\n"
                          "Keep each step to one short line. Do not restate the question.\n"
                          f"\nQuestion: {_q}\n\nSolution:")
            else:
                prompt = build_prompt(op.kind, question, op.instruction, inputs)
            budget = op.max_tokens if _cap <= 0 else min(op.max_tokens, _cap)
            if _os.environ.get("CERES_DEBUG_PROMPT") == "1":
                print("[op] kind=%s budget=%s prompt=%r" % (op.kind.value, budget, prompt[:220]),
                      flush=True)
            text = self.llm(prompt, budget) or ""
            state.calls += 1
            key = f"{graph.stage}:{op.oid}"
            self.memory.put(key, text, op.kind.value)
            produced[key] = text
            if op.kind == OpKind.SOLVE:
                ans = extract_answer(text)
                if ans:
                    self.memory.put_answer(ans)
            if op.kind in (OpKind.REFINE, OpKind.TEST):
                ans = extract_answer(text)
                if ans:
                    self.memory.put_answer(ans)
        return produced
