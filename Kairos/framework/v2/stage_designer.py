# -*- coding: utf-8 -*-
"""v2 阶段设计师：把 DyFlow 官方"designer LLM 返回 stage JSON"落成规则版 + LLM 版。

官方要求 designer 返回：
    {"stage_id": ..., "stage_description": ..., "operators": [{"instruction_type":...,"params":{...}}]}

这里给两个实现：
- `rule_stage_designer(task_type)`：规则版（离线可跑，单测用）；
- `llm_stage_designer(llm)`：把 state.summary() 塞进 DESIGN_STAGE_PROMPT，解析 JSON。
"""
from __future__ import annotations

import json
import re
from typing import Any, Callable, Dict, Optional

from .workflow import WorkflowState

DESIGN_STAGE_PROMPT = """You are the designer of an agentic workflow. Decide the NEXT stage only.

{state_summary}

Rules:
- Return strict JSON: {{"stage_id": "...", "stage_description": "...", "operators": [{{"instruction_type": "...", "params": {{...}}}}]}}
- Allowed instruction_type: GENERATE_ANSWER, REVIEW_SOLUTION, DECOMPOSE_PROBLEM,
  GENERATE_PLAN, ORGANIZE_SOLUTION, SELF_CONSISTENCY_ENSEMBLE, TEST_CODE, TERMINATE
- Keep each stage to 1-3 operators.
- When a candidate answer already exists, use ORGANIZE_SOLUTION to finish.
JSON:"""


def _op(kind: str, **params) -> Dict[str, Any]:
    return {"instruction_type": kind, "params": params}


def rule_stage_designer(task_type: str = "") -> Callable[[WorkflowState], Optional[Dict[str, Any]]]:
    """规则版：按题型与传统的工作流阶段推进（对应官方 designer 的"分阶段"语义）。"""

    def design(state: WorkflowState) -> Optional[Dict[str, Any]]:
        n = len(state.stages)
        if state.final_answer and n >= 1:
            return {"stage_id": "final", "stage_description": "整理最终答案",
                    "operators": [_op("ORGANIZE_SOLUTION")]}
        if n == 0:
            if task_type in ("mbpp", "code"):
                # 没有沙箱执行环境：不出 TEST_CODE，避免假失败触发 refinement
                return {"stage_id": "s0", "stage_description": "写实现",
                        "operators": [_op("GENERATE_ANSWER", answer_hint=False)]}
            if task_type in ("math", "gsm8k"):
                return {"stage_id": "s0", "stage_description": "求解（保留表达式）",
                        "operators": [_op("GENERATE_ANSWER", answer_hint="text")]}
            if task_type == "multihop":
                return {"stage_id": "s0", "stage_description": "先把问题拆开",
                        "operators": [_op("DECOMPOSE_PROBLEM"), _op("GENERATE_ANSWER")]}
            return {"stage_id": "s0", "stage_description": "生成候选解",
                    "operators": [_op("GENERATE_ANSWER")]}
        if n == 1:
            return {"stage_id": "s1", "stage_description": "复核候选解",
                    "operators": [_op("REVIEW_SOLUTION")]}
        return {"stage_id": f"s{n}", "stage_description": "整理并终止",
                "operators": [_op("ORGANIZE_SOLUTION"), _op("TERMINATE")]}

    return design


def llm_stage_designer(llm: Callable[[str], str]) -> Callable[[WorkflowState], Optional[Dict[str, Any]]]:
    """LLM 版：与官方一致——让模型输出 JSON 阶段设计。"""

    def design(state: WorkflowState) -> Optional[Dict[str, Any]]:
        prompt = DESIGN_STAGE_PROMPT.format(state_summary=state.summary())
        if state.loop_warning:
            prompt += f"\n\n{state.loop_warning}"
        raw = llm(prompt) or ""
        try:
            body = re.search(r"\{.*\}", raw, re.S)
            return json.loads(body.group(0)) if body else None
        except Exception:
            return None

    return design
