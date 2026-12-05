# -*- coding: utf-8 -*-
"""v2 派发层：DualMap 的"双哈希两候选 + 局部比较"。

论文机制（ICLR 2026）：
1. 两个独立哈希把请求映射到两个候选实例；
2. 在这两个候选里做局部比较（论文按 SLO 选；我们按"预期完成时间"选）；
3. 哈希输入换成**工作流结构签名**（s|b|m），这样同结构的请求会落在相近的实例上。

我们只借骨架，不采用其 KV-Cache 亲和目标（那是前缀共享场景的优化）。
"""
from __future__ import annotations

import hashlib
import time
from dataclasses import dataclass, field
from typing import Dict, List


class HashRing:
    """一致性哈希环：md5 风格（ring A）与 ketama 风格（ring B）。"""

    def __init__(self, nodes: List[str], style: str = "md5", vnodes: int = 64):
        self.style = style
        self.vnodes = vnodes
        self.ring = []
        for node in nodes:
            for i in range(vnodes):
                point = self._hash(f"{node}#{i}")
                self.ring.append((point, node))
        self.ring.sort()

    def _hash(self, key: str) -> int:
        if self.style == "ketama":
            d = hashlib.md5(key.encode()).digest()
            return ((d[3] << 24) | (d[2] << 16) | (d[1] << 8) | d[0]) & 0xFFFFFFFF
        return int(hashlib.md5(key.encode()).hexdigest()[:8], 16)

    def get(self, key: str) -> str:
        if not self.ring:
            raise ValueError("empty ring")
        point = self._hash(key)
        for p, node in self.ring:
            if point <= p:
                return node
        return self.ring[0][1]


@dataclass
class Candidate:
    url: str
    cost: float


@dataclass
class Dispatcher:
    """两个环 + 局部比较。"""

    urls: List[str] = field(default_factory=list)
    ring_a: HashRing = None
    ring_b: HashRing = None
    decisions: int = 0

    def __post_init__(self):
        if self.urls and self.ring_a is None:
            self.ring_a = HashRing(self.urls, style="md5")
            self.ring_b = HashRing(self.urls, style="ketama")

    @staticmethod
    def signature(s: int, b: int, m: int) -> str:
        return f"s={s}|b={b}|m={m}"

    @staticmethod
    def estimated_cost(pending_tokens: int, rate: float = 900.0) -> float:
        """预期完成时间 = 待生成 token / 服务速率（与 Kairos 的预测口径一致）。"""
        return max(1e-6, pending_tokens / max(1e-6, rate))

    def choose(self, sig: str, load: Dict[str, int], key: str = "",
               key_mode: str = "struct", new_tokens: int = 0,
               rate: Dict[str, float] = None) -> str:
        """选实例。

        key_mode="struct"      只用结构签名做哈希（旧实现，结构亲和强）
        key_mode="struct+rid"  签名+请求号（同结构请求在候选对里散开）
        """
        self.decisions += 1
        if len(self.urls) == 1:
            return self.urls[0]
        if key_mode == "struct+rid" and key:
            hkey = f"{sig}#{key}"
        else:
            hkey = sig
        c1 = self.ring_a.get(hkey)
        c2 = self.ring_b.get(hkey)
        if c1 == c2:
            i = self.urls.index(c1)
            c2 = self.urls[(i + 1) % len(self.urls)]
        rate = rate or {}

        def cost(u):
            tokens = load.get(u, 0) + max(0, new_tokens)
            return tokens / max(1e-6, rate.get(u, 900.0))

        cands = [Candidate(c1, cost(c1)), Candidate(c2, cost(c2))]
        cands.sort(key=lambda c: c.cost)
        return cands[0].url


class MemoryDispatcher:
    """Kairos 式“预测峰值显存”派发：每 0.5s 刷新一次快照，同窗口内的请求看到同一份状态。

    这正是羊群效应的来源：突发流量下，所有请求在同一窗口内都选中“看起来最空”的那台。
    """

    def __init__(self, urls: List[str], window: float = 0.5, seq_cap: int = 4):
        self.urls = list(urls)
        self.window = window
        self.seq_cap = seq_cap
        self._t0 = 0.0
        self._choice = None
        self.decisions = 0

    def choose(self, sig: str, load: Dict[str, int], key: str = "",
               key_mode: str = "struct", new_tokens: int = 0,
               rate: Dict[str, float] = None) -> str:
        self.decisions += 1
        if len(self.urls) == 1:
            return self.urls[0]
        now = time.time()
        if now - self._t0 >= self.window or self._choice is None:
            # 预测：占用比 = 在途 token / (容量 * seq_cap)，取最小者
            best = min(self.urls, key=lambda u: load.get(u, 0) / max(1, self.seq_cap))
            self._choice = best
            self._t0 = now
        return self._choice
