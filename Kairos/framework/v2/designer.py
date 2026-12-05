# -*- coding: utf-8 -*-
"""v2 编排层：DyFlow 的 designer（每阶段产出一张阶段子图）。

设计要点（严格对齐论文 Algorithm 1）：
- 输入是"状态摘要"s_t，而不是整段上下文；
- 输出是 G_t = (V_t, E_t, v_start, C_end)，每个算子 o=(Op_k, φ, ψ)；
- designer 每次只看当前状态，决定"下一阶段做什么 / 是否终止"；
- 工作流的形状因此是**执行中逐步生成**的，不是一次定死。

这里给三个 designer：
- `rule_designer`：规则版（离线可测，默认）；
- `two_stage_designer`：固定两阶段（lookup→solve），用来做对照；
- `adaptive_designer`：按状态决定是否加 verify / refine（LAS 的动作）。
"""
from __future__ import annotations

import re
from typing import List, Optional

from .types import OpKind, Operator, StageGraph, State

_ANSWER_RE = re.compile(r"final answer|\\boxed|the answer is", re.I)


class RuleDesigner:
    """规则版设计师：按题型给出"当前阶段"的子图。"""

    name = "rule"

    def __init__(self, depth: int = 2):
        self.depth = depth

    # ---- 阶段 0：先取资料 / 直接求解
    def design(self, question: str, task_type: str, state: State,
               memory) -> Optional[StageGraph]:
        answer = memory.find_answer()
        if state.stage > 0:
            return self._later_stage(question, task_type, state, memory, answer)
        if task_type in ("mbpp", "code"):
            return StageGraph([Operator("s1", OpKind.SOLVE, "编写实现",
                                        max_tokens=512)], "代码已产出", 0)
        if task_type == "mmlu":
            return StageGraph([Operator("s1", OpKind.SOLVE, "选择答案",
                                        max_tokens=96)], "已给出选项", 0)
        if task_type == "multihop":
            return StageGraph([
                Operator("r1", OpKind.SOLVE, "先求第一问，只给数字", max_tokens=256),
                Operator("r2", OpKind.SOLVE, "用上一步的数字完成后续计算",
                         inputs=["r1"], deps=["r1"], max_tokens=160),
            ], "两步链完成", 0)
        # 通用：先取资料，再求解
        return StageGraph([
            Operator("l1", OpKind.LOOKUP, "整理题干里的数量与关系", max_tokens=96),
            Operator("a1", OpKind.SOLVE, "结合资料求解", inputs=["l1"],
                     deps=["l1"], max_tokens=256),
        ], "已得到候选答案", 0)

    # ---- 后续阶段：基于"当前有没有答案/有没有冲突"决定动作（LAS 的四个动作的简化）
    def _later_stage(self, question, task_type, state, memory, answer) -> Optional[StageGraph]:
        if answer:
            return None                      # 已有答案 → 交给收敛层
        if state.calls >= state.budget:
            return None
        stage = state.stage
        if stage == 1:
            return StageGraph([Operator(f"v{stage}", OpKind.VERIFY,
                                        "核对上面的结果是否自洽，只回答 ok 或 conflict",
                                        max_tokens=96)], "核对完成", stage)
        return StageGraph([Operator(f"f{stage}", OpKind.REFINE,
                                    "按前面的问题修正，重新给出答案",
                                    max_tokens=256)], "修正完成", stage)


class TwoStageDesigner(RuleDesigner):
    """对照组：固定两阶段（lookup → solve），不做任何动态调整。"""

    name = "two_stage"

    def _later_stage(self, *args, **kwargs):
        return None


class AdaptiveDesigner(RuleDesigner):
    """更激进的动态版：答案缺失时补一次重算，冲突时补核对。"""

    name = "adaptive"

    def _later_stage(self, question, task_type, state, memory, answer) -> Optional[StageGraph]:
        if answer and state.stage >= 1:
            return None
        if state.calls >= state.budget:
            return None
        return StageGraph([Operator(f"a{state.stage}", OpKind.SOLVE,
                                    "换一种表述重新独立求解，最后一行写 Final answer: <答案>",
                                    max_tokens=256)], "重算完成", state.stage)


DESIGNERS = {
    "rule": RuleDesigner,
    "two_stage": TwoStageDesigner,
    "adaptive": AdaptiveDesigner,
}
