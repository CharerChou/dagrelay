# -*- coding: utf-8 -*-
"""v2 LTS 对齐：官方 `SharedMemory` 的键约定与摘要。

官方实现（autogen-lts 的 MemoryParallelAgents/VerifiedMemoryParallelAgents）：
- `SharedMemory`：线程安全字典，键形如 `team0-step1-<AgentName>`；
- 值可先经 summarizer 压缩，**摘要作键/值**，需要时再取原文；
- 支持落到 JSON 文件（跨进程共享），并有事件日志。
"""
from __future__ import annotations

import json
import os
import threading
from dataclasses import dataclass, field
from typing import Callable, Dict, Optional


def team_step_key(team: int, step: int, agent: str) -> str:
    """官方的键约定：team{k}-step{k}-{Agent}。"""
    return f"team{team}-step{step}-{agent}"


@dataclass
class SharedMemory:
    """线程安全的共享记忆；可选落盘与摘要。"""

    summarizer: Optional[Callable[[str], str]] = None
    persistence_file: str = ""
    _mem: Dict[str, str] = field(default_factory=dict)
    _lock: threading.Lock = field(default_factory=threading.Lock)

    def __post_init__(self):
        if self.persistence_file and os.path.exists(self.persistence_file):
            try:
                with open(self.persistence_file, encoding="utf-8") as fh:
                    self._mem = json.load(fh)
            except Exception:
                self._mem = {}

    def put(self, key: str, value: str, summarize: bool = True) -> None:
        stored = value
        if summarize and self.summarizer is not None and len(value) > 800:
            try:
                stored = self.summarizer(value)
            except Exception:
                stored = value[:800]
        with self._lock:
            self._mem[key] = stored
        self._flush()

    def get(self, key: str) -> Optional[str]:
        with self._lock:
            return self._mem.get(key)

    def keys(self):
        with self._lock:
            return list(self._mem.keys())

    def _flush(self) -> None:
        if not self.persistence_file:
            return
        try:
            with self._lock:
                snapshot = dict(self._mem)
            tmp = self.persistence_file + ".tmp"
            with open(tmp, "w", encoding="utf-8") as fh:
                json.dump(snapshot, fh, ensure_ascii=False)
            os.replace(tmp, self.persistence_file)
        except Exception:
            pass
