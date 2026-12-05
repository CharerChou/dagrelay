# -*- coding: utf-8 -*-
"""Round-Robin 派发（论文 SOTA 基线）。单独成文件，避免与 balancer 的追加顺序问题。"""
from __future__ import annotations


class RRDispatcher:
    def __init__(self, urls):
        self.urls = list(urls)
        self._i = 0
        self.decisions = 0

    def choose(self, sig, load, key="", key_mode="struct", new_tokens=0, rate=None):
        self.decisions += 1
        url = self.urls[self._i % len(self.urls)]
        self._i += 1
        return url
