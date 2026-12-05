# -*- coding: utf-8 -*-
"""v2 算子库：对齐 DyFlow 官方 `dyflow/core/operator.py` 的 instruction_type 与模板。

官方实现的算子种类（从 PROMPT_TEMPLATES 与分支里提取）：
    GENERATE_ANSWER / REVIEW_SOLUTION / DECOMPOSE_PROBLEM / GENERATE_PLAN
    ORGANIZE_SOLUTION / SELF_CONSISTENCY_ENSEMBLE / TEST_CODE / TERMINATE

官方把"算子"实现为一个可执行对象：模板 + 参数 + 输出解析；我们保持同样的结构，
但把"调用 LLM"抽成注入的函数，便于离线单测。
"""
from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Callable, Dict, List, Optional

# ---- 官方模板（按原文抄录，保留 {context} / {guidance} 占位）
PROMPT_TEMPLATES: Dict[str, str] = {
    "GENERATE_ANSWER": """You are an expert problem solver. Think step by step to solve the problem using the context and guidance.

Context:
{context}

Guidance:
{guidance}

Instructions:
- For reasoning problems: provide step-by-step reasoning and final answer
- For coding problems: include Python code in ```python blocks
- Show complete reasoning or code logic

Output Format:
<your_solution_with_reasoning_and_or_code>""",

    "REVIEW_SOLUTION": """You are a careful reviewer trained to detect logical and mathematical errors. Your job is to critically evaluate the solution for correctness, soundness, and completeness — not just surface structure.

Context:
{context}

Guidance:
{guidance}

Instructions:
- You should try to find mistakes at every step of the given answer.
- You should bring the given answer into the original question to check if there is anything that does not meet the question setting.

Output Format:
Review Details: <step-by-step review>
Overall Verdict: <accept/minor_issues/major_issues/reject>""",

    "DECOMPOSE_PROBLEM": """You are an expert in decomposing problems. Break down the original problem into clearly defined, structured sub-tasks.

Context:
{context}

Guidance:
{guidance}

Instructions:
- Clearly outline each distinct sub-task.
- Do not attempt to solve any sub-task.
- Maintain logical completeness.
- Decompose the problem into 2-4 steps at most.

Output:
<your_decomposed_problem>""",

    "GENERATE_PLAN": """You are an expert planner. Produce a short step-by-step plan for solving the problem.

Context:
{context}

Guidance:
{guidance}

Output Format:
Solution Plan:
<plan>""",

    "ORGANIZE_SOLUTION": """You are an expert at consolidating solutions. Merge the available intermediate results into one final answer.

Context:
{context}

Guidance:
{guidance}

Instructions:
- Use the most reliable intermediate result.
- End with a line: Final answer: <answer>

Output:
Final answer: <answer>""",

    "SELF_CONSISTENCY_ENSEMBLE": """You are aggregating multiple candidate solutions to the same problem.

Context:
{context}

Guidance:
{guidance}

Instructions:
- Compare the candidates and pick the most consistent answer.
- End with a line: Final answer: <answer>

Output:
Final answer: <answer>""",

    "TEST_CODE": """Run the provided tests against the candidate implementation and report the outcome.

Context:
{context}

Guidance:
{guidance}

Output:
TEST RESULT: <pass|fail>
DETAILS: <error or empty>""",

    "TERMINATE": """The workflow is terminating. Produce the final answer from the context.

Context:
{context}

Output:
Final answer: <answer>""",
}

ANSWER_RE = re.compile(r"final answer\s*[:：]\s*(.+)", re.I)
BOXED_RE = re.compile(r"\\boxed\{([^}]*)\}")


_NUM = re.compile(r"-?\d+(?:\.\d+)?")


def extract_answer(text: str) -> str:
    t = text or ""
    m = ANSWER_RE.search(t)
    if m:
        cand = m.group(1).strip()
        if cand and "<" not in cand:
            num = _NUM.search(cand)
            if num:
                return num.group(0)
            return cand
    m = BOXED_RE.search(t)
    if m and m.group(1).strip():
        return m.group(1).strip()
    nums = _NUM.findall(t)
    return nums[-1] if nums else ""


@dataclass
class Operator:
    """算子实例：instruction_type + 参数（官方 o = (Op_k, φ, ψ) 的参数化版本）。"""

    instruction_type: str
    params: Dict[str, str] = field(default_factory=dict)

    # ψ：从记忆里读哪些键
    @property
    def input_keys(self) -> List[str]:
        return list(self.params.get("input_keys") or [])

    def build_prompt(self, context: str, guidance: str = "") -> str:
        tpl = PROMPT_TEMPLATES.get(self.instruction_type,
                                   PROMPT_TEMPLATES["GENERATE_ANSWER"])
        prompt = tpl.format(context=context[:2400], guidance=guidance or "(none)")
        # 我们的判分需要一个可解析的收尾行；官方模板本身不强制。
        # answer_hint=False 时（数学/代码）保留模型原始输出，避免被强行压成数字。
        hint = self.params.get("answer_hint", True)
        if hint is True and self.instruction_type in ("GENERATE_ANSWER",
                                                      "DECOMPOSE_PROBLEM",
                                                      "SELF_CONSISTENCY_ENSEMBLE"):
            prompt += "\nThe last line must be exactly: Final answer: 42 (replace 42 with the real number)"
        elif hint == "text" and self.instruction_type == "GENERATE_ANSWER":
            prompt += ("\nThe last line must start with: Final answer: "
                       "followed by your final expression or value (no placeholder).")
        return prompt

    def process(self, text: str) -> Dict[str, str]:
        """官方 `_process_output` 的简化版。"""
        if self.instruction_type == "REVIEW_SOLUTION":
            verdict = ""
            m = re.search(r"overall verdict\s*[:：]\s*(\w+)", text or "", re.I)
            if m:
                verdict = m.group(1).lower()
            return {"content": text or "", "verdict": verdict}
        if self.instruction_type == "TEST_CODE":
            passed = bool(re.search(r"test result\s*[:：]\s*pass", text or "", re.I))
            return {"content": text or "", "passed": passed}
        if (self.instruction_type == "GENERATE_ANSWER"
                and self.params.get("answer_hint") == "text"):
            raw = text or ""
            i = raw.lower().rfind("final answer:")
            keep = raw[i + len("final answer:"):].strip() if i >= 0 else raw.strip()
            line = keep.splitlines()[0].strip() if keep else raw.strip()
            for a in ("$", "**", "\\boxed{", "\\(", "\\)", "[", "]"):
                line = line.replace(a, "")
            line = line.strip().rstrip(".").strip("{}").strip()
            # 兜底：模型被预算截断、没写出 "Final answer:" 时，退回到"取最后一个数字"，
            # 与直连路径的抽取口径一致。不这么做，编排路径会因为"没有收尾行"被判成空答案。
            if not line:
                _nums = re.findall(r"-?\d+(?:\.\d+)?", raw)
                if _nums:
                    line = _nums[-1]
            return {"content": raw, "answer": line}
        if self.instruction_type == "GENERATE_PLAN":
            i = (text or "").find("Solution Plan:")
            body = (text or "")[i + len("Solution Plan:"):].strip() if i >= 0 else (text or "")
            return {"content": body}
        return {"content": text or "", "answer": extract_answer(text or "")}
