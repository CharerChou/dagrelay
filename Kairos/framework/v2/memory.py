# -*- coding: utf-8 -*-
"""v2 记忆层：DyFlow 的记忆字典 M + LTS 的选择性准入。

两层含义：
- DyFlow：M 是**算子之间的数据总线**，算子通过 ψ（输入键）从 M 取值，
  执行完把结果写回 M 的新键。没有 M 就没有动态工作流。
- LTS：M 不能什么都记（会污染上下文），所以要"选择性准入"——
  只记可复用、可验证的中间产物；最终答案单独存放。
"""
from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Dict, Iterable, List, Optional

_ANSWER_RE = re.compile(r"final answer|\\boxed|the answer is", re.I)


@dataclass
class Entry:
    key: str
    value: str
    kind: str
    scope: str          # "L1"（同请求）| "L2"（跨请求）
    tokens: int = 0


@dataclass
class Admission:
    """LTS 的准入控制器（规则版）：只放行"可复用、可验证"的步骤。"""

    admit_kinds: frozenset = frozenset({"lookup", "analyze", "verify", "test"})
    min_chars: int = 24

    def judge(self, kind: str, value: str, scope: str) -> bool:
        if kind not in self.admit_kinds:
            return False
        if len((value or "").strip()) < self.min_chars:
            return False
        return True


@dataclass
class Memory:
    admission: Admission = field(default_factory=Admission)
    global_entries: Dict[str, Entry] = field(default_factory=dict)   # L2
    local: Dict[str, Entry] = field(default_factory=dict)            # L1（当前请求）
    hits: int = 0
    misses: int = 0

    # ---- 读写
    def put(self, key: str, value: str, kind: str, scope: str = "L1") -> bool:
        if not self.admission.judge(kind, value, scope):
            return False
        entry = Entry(key=key, value=value, kind=kind, scope=scope,
                      tokens=len(value) // 4)
        if scope == "L2":
            self.global_entries[key] = entry
        else:
            self.local[key] = entry
        return True

    def put_answer(self, value: str) -> None:
        self.local["__answer__"] = Entry("__answer__", value, "answer", "L1")

    def get(self, key: str) -> Optional[Entry]:
        e = self.local.get(key) or self.global_entries.get(key)
        if e is None:
            self.misses += 1
        else:
            self.hits += 1
        return e

    def get_many(self, keys: Iterable[str]) -> str:
        parts = []
        for k in keys:
            e = self.get(k)
            if e is not None:
                parts.append(e.value)
        return "\n\n".join(parts)

    def find_answer(self) -> str:
        e = self.local.get("__answer__")
        return e.value if e else ""

    # ---- 生命周期
    def begin_request(self) -> None:
        self.local.clear()

    def promote_to_global(self, keys: Iterable[str]) -> int:
        """把 L1 里"被复用过的"条目提升到 L2（LTS 的选择性共享）。"""
        n = 0
        for k in keys:
            e = self.local.get(k)
            if e is not None and self.admission.judge(e.kind, e.value, "L2"):
                self.global_entries[k] = Entry(k, e.value, e.kind, "L2", e.tokens)
                n += 1
        return n

    @staticmethod
    def looks_like_answer(text: str) -> bool:
        return bool(_ANSWER_RE.search(text or ""))


def default_keys(question: str, task_type: str) -> Dict[str, str]:
    """LTS 的"摘要为键"：用题面归一化 + 步骤类型做稳定键。"""
    norm = re.sub(r"\s+", " ", (question or "").strip().lower())[:120]
    return {"base": f"{task_type}|{norm}"}
