# -*- coding: utf-8 -*-
"""v2 流水线：把 designer 与 executor 按 DyFlow 的主循环接起来。

    for t in range(Tmax):
        z = f_summary(s_t)
        G_t = designer(z)
        if G_t is None: break          # designer 判定可以结束（C_end / TERMINATE）
        executor.run_stage(G_t)
        s_{t+1} = update(s_t, G_t, M)

这是"自动感知工作流"的最小实现：形状不是预先写死的，而是每阶段现算。
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import List, Optional

from .designer import DESIGNERS
from .executor import Executor
from .memory import Memory
from .types import LLMFn, Request, State


@dataclass
class Result:
    qid: str
    answer: str
    calls: int
    stages: int
    traces: List[str] = field(default_factory=list)


class Pipeline:
    def __init__(self, llm: LLMFn, designer: str = "rule", max_stages: int = 3,
                 budget: int = 6, memory: Optional[Memory] = None):
        self.memory = memory or Memory()
        self.executor = Executor(llm, self.memory)
        self.designer_cls = DESIGNERS.get(designer, DESIGNERS["rule"])
        self.designer = self.designer_cls()
        self.max_stages = max_stages
        self.budget = budget

    def run(self, req: Request) -> Result:
        self.memory.begin_request()
        state = State(budget=self.budget)
        traces: List[str] = []

        while state.stage < self.max_stages:
            summary = state.summary(req.question, self.memory)
            graph = self.designer.design(req.question, req.task_type, state, self.memory)
            if graph is None:
                traces.append(f"stage{state.stage}: designer stop")
                break
            graph.stage = state.stage
            traces.append(f"stage{state.stage}: " +
                          ",".join(o.kind.value for o in graph.ops))
            self.executor.run_stage(graph, req.question, state)
            ans = self.memory.find_answer()
            state.history.append(f"stage{state.stage} -> {'answer' if ans else 'no answer'}")
            state.stage += 1
            if ans:
                break

        answer = self.memory.find_answer()
        # LTS：把本请求里"被引用过"的 L1 条目提升到 L2（选择性共享）
        self.memory.promote_to_global(
            [k for k in self.memory.local if not k.startswith("__")])
        return Result(qid=req.qid, answer=answer, calls=state.calls,
                      stages=state.stage, traces=traces)
