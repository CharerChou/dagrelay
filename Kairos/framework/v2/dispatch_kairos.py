# -*- coding: utf-8 -*-
"""复刻 Kairos 的 Memory-Aware Time-Slot 派发（Ceres: framework/balancer/memory_perceptor.py）。

机制：
1. 时间轴按 interval_length（0.5s）离散成槽；
2. 对每个槽累加该槽内所有请求的显存占用（KV 斜率模型：slope(k) 随并发数 k 增大）；
3. 取全程峰值 pred_max_tokens；超过 MAX_TOKENS 判 overflow；
4. 选“装得下且峰值最小”的实例；都装不下就返回 None（请求留在队列里等）。

羊群来源：所有实例都空时，各台算出的峰值几乎一样，取最小值 → 落到第一台；
一批请求同时到达会全部命中同一台。
"""
from __future__ import annotations

import time
from dataclasses import dataclass, field
from typing import Dict, List, Optional


def get_slope(k: int) -> float:
    """KV 斜率：并发越多，每请求单位时间增量越大（分段线性，取自论文的描述趋势）。"""
    if k <= 1:
        return 1.0
    if k <= 4:
        return 1.15
    if k <= 8:
        return 1.35
    return 1.6


@dataclass
class _Req:
    prompt_len: int
    pred_time: float
    interval_starts: List[float] = field(default_factory=list)


class TimeSlotMemoryDispatcher:
    def __init__(self, urls: List[str], interval_length: float = 0.5,
                 max_tokens: int = 24000, bias: int = 512):
        self.urls = list(urls)
        self.interval_length = interval_length
        self.max_tokens = max_tokens
        self.bias = bias
        self.intervals: Dict[str, Dict[float, List[_Req]]] = {u: {} for u in urls}
        self.decisions = 0

    # ---- 单实例试装
    def _try(self, url: str, prompt_len: int, pred_time: float) -> Optional[float]:
        req = _Req(prompt_len, pred_time)
        slots = {k: list(v) for k, v in self.intervals[url].items()}
        now = time.time()
        start = now - (now % self.interval_length)
        end = start + max(pred_time, self.interval_length)
        peak = 0.0
        t = start
        while t < end:
            t = round(t, 1)
            slots.setdefault(t, []).append(req)
            k = len(slots[t])
            slope = get_slope(k)
            total = sum(r.prompt_len + slope * self.interval_length * 60
                        for r in slots[t]) + self.bias
            peak = max(peak, total)
            if total > self.max_tokens:
                return None
            t += self.interval_length
        return peak

    def _commit(self, url: str, prompt_len: int, pred_time: float) -> None:
        req = _Req(prompt_len, pred_time)
        now = time.time()
        start = now - (now % self.interval_length)
        end = start + max(pred_time, self.interval_length)
        t = start
        while t < end:
            t = round(t, 1)
            self.intervals[url].setdefault(t, []).append(req)
            t += self.interval_length

    def choose(self, sig: str, load: Dict[str, int], key: str = "",
               key_mode: str = "struct", new_tokens: int = 0,
               rate: Dict[str, float] = None) -> str:
        self.decisions += 1
        if len(self.urls) == 1:
            return self.urls[0]
        prompt_len = max(1, int(new_tokens))
        pred_time = max(0.5, prompt_len / max(1.0, (rate or {}).get("__avg__", 240.0)))
        best, best_peak = None, float("inf")
        for url in self.urls:                     # 顺序遍历：全空时落到第一台（羊群）
            peak = self._try(url, prompt_len, pred_time)
            if peak is None:
                continue
            if peak < best_peak:
                best, best_peak = url, peak
        if best is None:                          # 全 overflow → 交给队列等
            best = min(self.urls, key=lambda u: load.get(u, 0))
        else:
            self._commit(best, prompt_len, pred_time)
        return best
