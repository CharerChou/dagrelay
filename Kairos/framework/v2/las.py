# -*- coding: utf-8 -*-
"""v2 门控/路由层：对齐 LAS 官方实现（`las_mbpp/workflows/mbpp_las_distilbert.py`）。

官方两级：
1. **Cascade Gate**（廉价）：四个特征加权求 gate_score，超过阈值才调用昂贵的调度器
       gate_score = w_d * distilbert + w_l * local_agreement + w_a * spec_adherence + w_h * history
       官方权重：0.85 / 0.07 / 0.06 / 0.02；阈值 0.803（MBPP）
2. **LLM-as-Scheduler**（昂贵）：只有 gate 通过时才调用，输出四个动作之一
       early_exit / verification / test / refinement

我们保留结构，但把第二级默认换成规则版（`rule_route`），LLM 版作为可选。
"""
from __future__ import annotations

from dataclasses import dataclass, field
from enum import Enum
from typing import Callable, Dict, Optional


class Action(str, Enum):
    EARLY_EXIT = "early_exit"
    VERIFICATION = "verification"
    TEST = "test"
    REFINEMENT = "refinement"


@dataclass
class GateConfig:
    """官方 GateConfig 的四个权重 + 阈值。"""

    weight_distilbert: float = 0.85
    weight_local_agreement: float = 0.07
    weight_adhere: float = 0.06
    weight_history: float = 0.02
    threshold: float = 0.803

    def score(self, distilbert: float, local_agreement: float = 0.0,
              adhere: float = 0.0, history: float = 0.0) -> float:
        return (self.weight_distilbert * distilbert
                + self.weight_local_agreement * local_agreement
                + self.weight_adhere * adhere
                + self.weight_history * history)


@dataclass
class GateResult:
    score: float
    passed: bool
    reason: str


def evaluate_gate(cfg: GateConfig, distilbert: float, local_agreement: float = 0.0,
                  adhere: float = 0.0, history: float = 0.0) -> GateResult:
    s = cfg.score(distilbert, local_agreement, adhere, history)
    return GateResult(score=s, passed=s >= cfg.threshold,
                      reason=f"gate_score={s:.4f} {'>=' if s >= cfg.threshold else '<'} "
                             f"threshold={cfg.threshold}")


@dataclass
class RouteState:
    """调度器做决定时能看到的中间产物状态。"""

    has_answer: bool = False
    test_passed: Optional[bool] = None
    error: str = ""
    attempts: int = 0
    budget_left: int = 3


def rule_route(state: RouteState) -> Action:
    """规则版调度器：用中间产物直接选动作（替代 LLM 调用）。"""
    if state.has_answer and (state.test_passed is not False):
        return Action.EARLY_EXIT
    if state.test_passed is False or state.error:
        return Action.REFINEMENT
    if state.attempts == 0:
        return Action.VERIFICATION
    return Action.TEST


LLMRoute = Callable[[Dict[str, str]], str]


def parse_action(text: str) -> Optional[Action]:
    t = (text or "").lower()
    for a in Action:
        if a.value in t:
            return a
    return None


def route(state: RouteState, llm: Optional[LLMRoute] = None) -> Action:
    """两级：先走规则版；传入 llm 时用 LLM 输出覆盖（对齐官方的第二级）。"""
    base = rule_route(state)
    if llm is None:
        return base
    try:
        out = llm({"has_answer": str(state.has_answer),
                   "test_passed": str(state.test_passed),
                   "error": state.error[:200],
                   "attempts": str(state.attempts),
                   "budget_left": str(state.budget_left)})
        return parse_action(out) or base
    except Exception:
        return base
