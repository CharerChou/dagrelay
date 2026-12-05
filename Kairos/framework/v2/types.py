# -*- coding: utf-8 -*-
"""v2 基础类型：严格按 DyFlow 的记号建模。

DyFlow 的核心抽象（论文 Algorithm 1）：
    G_t = (V_t, E_t, v_start, C_end)
    o = (Op_k, φ, ψ)   —— 算子种类、指令、输入键列表
    M: 全局记忆字典，算子输出写入新键
这和 LTS 的"全局键值记忆 + 选择性准入"是同一套东西，所以两者天然可以共用一层。
"""
from __future__ import annotations

from dataclasses import dataclass, field
from enum import Enum
from typing import Callable, Dict, List, Optional


class OpKind(str, Enum):
    LOOKUP = "lookup"        # 取资料
    ANALYZE = "analyze"      # 推理/归纳
    SOLVE = "solve"          # 产出答案
    VERIFY = "verify"        # 核对
    TEST = "test"            # 跑测试（LAS 的 test 动作）
    REFINE = "refine"        # 按反馈修改（LAS 的 refinement）
    EARLY_EXIT = "early_exit"  # 早退（LAS 的 early_exit）


@dataclass
class Operator:
    """一个算子实例 o = (Op_k, φ, ψ)。"""

    oid: str
    kind: OpKind
    instruction: str = ""
    inputs: List[str] = field(default_factory=list)   # ψ：从记忆里取的键
    max_tokens: int = 192
    deps: List[str] = field(default_factory=list)     # E_t：依赖的算子 id


@dataclass
class StageGraph:
    """一个阶段的子图 G_t。"""

    ops: List[Operator]
    end_condition: str = ""     # C_end 的自然语言描述（由 designer 写）
    stage: int = 0

    def by_id(self, oid: str) -> Optional[Operator]:
        return next((o for o in self.ops if o.oid == oid), None)

    def topo_order(self) -> List[Operator]:
        """按 deps 做拓扑排序；出现环时按原顺序兜底。"""
        done, order = set(), []
        remaining = list(self.ops)
        guard = 0
        while remaining and guard < len(self.ops) * len(self.ops) + 5:
            guard += 1
            for op in list(remaining):
                if all(d in done for d in op.deps):
                    order.append(op)
                    done.add(op.oid)
                    remaining.remove(op)
        order.extend(remaining)
        return order


@dataclass
class Request:
    qid: str
    question: str
    task_type: str = ""
    answer: str = ""
    slo: float = 0.0


@dataclass
class State:
    """s_t：当前请求的可见状态（不含记忆本体）。"""

    stage: int = 0
    calls: int = 0
    budget: int = 6
    done: bool = False
    answer: str = ""
    history: List[str] = field(default_factory=list)

    def summary(self, question: str, memory) -> str:
        """DyFlow 的 f_summary(s_t)：给 designer 看的摘要。"""
        parts = [f"问题：{question[:400]}"]
        if self.history:
            parts.append("已完成阶段：\n" + "\n".join(self.history[-3:]))
        ans = memory.find_answer()
        if ans:
            parts.append(f"当前候选答案：{ans}")
        parts.append(f"已用调用：{self.calls}/{self.budget}")
        return "\n".join(parts)


LLMFn = Callable[[str, int], str]
