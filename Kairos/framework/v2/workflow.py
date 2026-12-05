# -*- coding: utf-8 -*-
"""v2 工作流执行器：对齐 DyFlow 官方 `WorkflowExecutor` 的主循环。

官方 `execute()` 的要点（已核对源码 work/oss/dyflow_workflow.py）：
1. `while should_continue and iteration < max_iterations`（官方 max=8）；
2. 每轮先 `_design_next_stage()`：把 `state.get_state_summary_for_designer()` 交给 designer，
   要求返回 JSON：{stage_id, stage_description, operators:[{instruction_type, params}]}；
3. 记录最近 3 个阶段的算子模式，若连续 REVIEW_SOLUTION → 置 `loop_warning`；
4. `_execute_stage()` 依次执行算子，把产物写入 state；
5. 拿到终止信号（TERMINATE / ORGANIZE_SOLUTION 产出答案）就跳出。
"""
from __future__ import annotations

import re

from dataclasses import dataclass, field
from typing import Any, Callable, Dict, List, Optional

from .operators import Operator, extract_answer


@dataclass
class WorkflowState:
    problem: str
    artifacts: Dict[str, str] = field(default_factory=dict)   # 官方 M
    stages: List[Dict[str, Any]] = field(default_factory=list)
    calls: int = 0
    budget: int = 8
    final_answer: str = ""
    loop_warning: str = ""

    def add_stage(self, description: str, stage_id: str) -> None:
        self.stages.append({"stage_id": stage_id, "description": description, "outputs": []})

    def summary(self) -> str:
        """官方 get_state_summary_for_designer() 的简化版。"""
        parts = [f"Problem: {self.problem[:600]}"]
        if self.stages:
            parts.append("Completed stages:")
            for st in self.stages[-4:]:
                parts.append(f"- {st['stage_id']}: {st['description']}")
        # 只给"最近的、有实质内容"的产物，避免上下文爆掉
        for k, v in list(self.artifacts.items())[-3:]:
            parts.append(f"[{k}] {v[:400]}")
        if self.final_answer:
            parts.append(f"Candidate final answer: {self.final_answer}")
        parts.append(f"Calls used: {self.calls}/{self.budget}")
        return "\n".join(parts)


StageDesigner = Callable[[WorkflowState], Dict[str, Any]]
LLMFn = Callable[[str], str]


class WorkflowExecutor:
    """官方主循环的最小复现。"""

    MAX_ITERATIONS = 8

    def __init__(self, designer: StageDesigner, llm: LLMFn, state: WorkflowState):
        self.designer = designer
        self.llm = llm
        self.state = state
        self.design_history: List[Dict[str, str]] = []

    # ---- 单个阶段
    def _execute_stage(self, stage: Dict[str, Any]) -> Dict[str, str]:
        produced = {}
        for i, op_spec in enumerate(stage.get("operators") or []):
            if self.state.calls >= self.state.budget:
                break
            op = Operator(op_spec.get("instruction_type", "GENERATE_ANSWER"),
                          op_spec.get("params") or {})
            context = "\n\n".join(
                self.state.artifacts.get(k, "") for k in op.input_keys
            ) or self.state.summary()
            # 归因实验开关：编排路径原本用 DyFlow 官方模板（"You are an expert problem
            # solver…"，还带 Calls used / Output Format 段落），与直连用的 MathAgent 模板
            # 完全不同。CERES_ORCH_PROMPT=ceres 时改成与直连逐字一致。
            import os as _os
            if (_os.environ.get("CERES_ORCH_PROMPT", "dyflow") == "ceres"
                    and op.instruction_type == "GENERATE_ANSWER"):
                _q = self.state.problem
                if _os.environ.get("CERES_Q_WRAP", "list") == "list":
                    _q = f"['{_q}']"
                prompt = ("You are a math expert. Solve the problem step by step.\n"
                          "Keep each step to one short line. Do not restate the question.\n"
                          f"\nQuestion: {_q}\n\nSolution:")
            else:
                prompt = op.build_prompt(context, op.params.get("guidance", ""))
            text = self.llm(prompt) or ""
            self.state.calls += 1
            out = op.process(text)
            key = f"{stage.get('stage_id')}-{i}-{op.instruction_type}"
            self.state.artifacts[key] = out.get("content", "")
            produced[key] = out.get("content", "")
            _ans = out.get("answer")
            if not _ans:
                # 兜底：预算截断导致没有收尾行时，取最后一个数字（与直连同口径）
                _nums = re.findall(r"-?\d+(?:\.\d+)?", text or "")
                if _nums:
                    _ans = _nums[-1]
            if _ans:
                # 统一抽取口径：优先"final answer:"，否则取最后一个数字。
                # 原来 answer_hint=="text" 时直接取原文（往往是第一行半截表达式），
                # 这是编排路径准确率远低于直连的直接原因之一。
                _ext = extract_answer(text) or _ans
                self.state.final_answer = _ext
            if op.instruction_type == "TEST_CODE" and not out.get("passed", True):
                self.state.artifacts[key + "-fail"] = "test failed"
        return produced

    # ---- 主循环
    def execute(self) -> str:
        should_continue = True
        pattern_history: List[tuple] = []

        while should_continue and len(self.state.stages) < self.MAX_ITERATIONS:
            stage = self.designer(self.state)
            if stage is None:
                break
            sid = stage.get("stage_id") or f"stage{len(self.state.stages)}"
            self.state.add_stage(stage.get("stage_description", ""), sid)

            pattern = tuple(op.get("instruction_type") for op in stage.get("operators") or [])
            pattern_history.append(pattern)
            if len(pattern_history) >= 3 and all(
                    p and "REVIEW_SOLUTION" in p for p in pattern_history[-3:]):
                self.state.loop_warning = ("LOOP DETECTED: three consecutive REVIEW_SOLUTION "
                                           "stages; switch strategy.")
            else:
                self.state.loop_warning = ""

            self._execute_stage(stage)
            self.design_history.append({"input": self.state.summary(),
                                        "stage_id": sid,
                                        "operators": list(pattern)})

            # 终止条件：拿到答案，或本阶段含 TERMINATE
            if self.state.final_answer or "TERMINATE" in pattern:
                should_continue = False
        return self.state.final_answer
