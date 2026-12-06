# -*- coding: utf-8 -*-
"""由 S1 分层重构自动生成（import 块复用原文，常量集中在 core.constants）。"""
from __future__ import annotations
import argparse
import hashlib
import json
import sys
import subprocess
import os
from cache_key import make_key  # LTS 结构化缓存键
import re
import threading
import time
from sig import build as _sps_sig, uniform as _sps_sig_uniform
from concurrent.futures import ThreadPoolExecutor
import urllib.request
import os as _os, sys as _sys
_ROOT = _os.path.dirname(_os.path.dirname(_os.path.abspath(__file__)))
if _ROOT not in _sys.path:
    _sys.path.insert(0, _ROOT)
from core.constants import *  # noqa: F401,F403


from workflow.answers import extract_answer
from transport.client import ask_direct


def _las_enabled():
    # P1 已通过预注册判据（调用 −27.3%、acc −1.5pp，3 次重复），按原则②进主路径：
    # 默认开启；CERES_LAS_EXIT=0 为明确命名的消融/复现路径。
    v = os.environ.get("CERES_LAS_EXIT", "1")
    return "" if v in ("0", "", "off") else v

def _las_pfx_w():
    try:
        return float(os.environ.get("CERES_LAS_PFXW", "0"))
    except (TypeError, ValueError):
        return 0.0

def _las_pfx_observe(out):
    """从 balancer 响应读 preble_hit_rates 并更新 EMA。

    只有接了 Preble 派发器时响应里才有这个字段；没有就什么都不做，
    因此对"用我们自己的 balancer"的路径完全无副作用。
    """
    try:
        hr = (out or {}).get("preble_hit_rates")
        if not hr:
            return
        mx = max(float(x) for x in hr)
    except Exception:
        return
    try:
        a = float(os.environ.get("CERES_LAS_PFX_ALPHA", "0.3"))
    except (TypeError, ValueError):
        a = 0.3
    _LAS_PFX["ema"] = (1.0 - a) * _LAS_PFX["ema"] + a * mx
    _LAS_PFX["n"] += 1

# LAS_QUEUE（新增）：真实排队压力通道。
# 由 balancer 响应的 inflight_max 驱动（transport/client 调 _las_note_queue）。
# 默认关闭（CERES_LAS_USE_QUEUE=0），保证既有基线与 smoke 完全不变。
_LAS_Q = {"ema": 0.0, "n": 0}


def _las_note_queue(v):
    """记录一次"派发瞬间的最大在飞数"，转成 0~1 的压力 EMA。

    归一化：1 个在飞 = 空闲(0)，每引擎容量上限 cap = 满载(1)。
    cap 取 PREBLE_GUARD_CAP（默认 8），与实际并发上限一致。
    """
    try:
        if v is None:
            return
        x = float(v)
    except (TypeError, ValueError):
        return
    try:
        cap = float(os.environ.get("PREBLE_GUARD_CAP", "8"))
    except (TypeError, ValueError):
        cap = 8.0
    cap = max(1.0, cap)
    p = min(1.0, max(0.0, (x - 1.0) / cap))
    try:
        a = float(os.environ.get("CERES_LAS_Q_ALPHA", "0.5"))
    except (TypeError, ValueError):
        a = 0.5
    _LAS_Q["ema"] = (1.0 - a) * _LAS_Q["ema"] + a * p
    _LAS_Q["n"] += 1


def _las_pressure():
    # LAS_QUEUE：开关打开且有真实队列样本时，用它（否则回退到旧的耗时比）
    if os.environ.get("CERES_LAS_USE_QUEUE", "0") == "1" and _LAS_Q["n"] > 0:
        return min(1.0, max(0.0, _LAS_Q["ema"]))
    if len(_LAS_LAT) < 8:
        return 0.0
    recent = sorted(_LAS_LAT[-32:])
    med = recent[len(recent) // 2]
    if med <= 0:
        return 0.0
    return min(1.0, max(0.0, _LAS_LAT[-1] / med - 1.0))

def _las_probe(balancer_url, question, answer):
    """LAS 的 s_lite 替代：用一个 4-token 的极小探针判断答案对不对。

    论文用 DistilBERT 做质量信号；我们没有，故用同一个模型的最小调用代替。
    成本约 4 token + 一次往返（~0.2s），换来省掉 s2b+combine（约 1.1s）——
    只要探针的准确率高于 20%，净收益仍为正。
    """
    if not balancer_url:
        return False
    q = (question or "").replace("\n", " ")[:600]
    a = (answer or "").replace("\n", " ")[:80]
    prompt = (q + "\n\nProposed final answer: " + a +
              "\n\nIs the proposed answer correct? Reply with only yes or no.\nAnswer:")
    try:
        txt, _dt, _m = ask_direct(balancer_url, prompt, 4, "s=1|b=1|m=0|w=4", 0.0, [])
        return "yes" in (txt or "").strip().lower()
    except Exception:
        return False

def _las_gate(answer, kind="?", question=None, balancer=None):
    a = (answer or "").strip()
    _dbg = os.environ.get("CERES_LAS_DEBUG", "0") == "1"
    if _dbg and _LAS_STAT.get("dbg", 0) < 6:
        _LAS_STAT["dbg"] = _LAS_STAT.get("dbg", 0) + 1
        print(f"[las_gate] kind={kind} len={len(a)} head={a[:40]!r}", flush=True)
    if not a:
        return False
    num = extract_answer(a)
    if _dbg and _LAS_STAT.get("dbg2", 0) < 6:
        _LAS_STAT["dbg2"] = _LAS_STAT.get("dbg2", 0) + 1
        print(f"[las_gate]   extract={num!r}", flush=True)
    if os.environ.get("CERES_LAS_ALLOW_TEXT", "0") == "1":
        # LAS_TEXT：允许非数值答案退出；但要求够长且不是截断态
        _tail = a.rstrip()
        if len(a) < 3 or _tail.endswith((":", "=", "...", ",", "(", "->")):
            return False
    else:
        # 旧行为：必须抽到含数字的答案
        if not num or not any(ch.isdigit() for ch in num):
            return False
    try:
        base = float(os.environ.get("CERES_LAS_THETA", "0.0"))
    except (TypeError, ValueError):
        base = 0.0
    if _las_enabled() == "probe":
        return _las_probe(balancer, question, num)
    # C2：第三信号 —— 前缀命中率高 ⇒ 继续算便宜 ⇒ 抬高左边 ⇒ 不退出
    _pfx_term = _las_pfx_w() * _LAS_PFX["ema"]
    try:
        _pw = float(os.environ.get("CERES_LAS_PW", "0.15"))
    except (TypeError, ValueError):
        _pw = 0.15
    _r = (base - _pw * _las_pressure() + _pfx_term) <= 0.0
    if _dbg and _LAS_STAT.get("dbg3", 0) < 6:
        _LAS_STAT["dbg3"] = _LAS_STAT.get("dbg3", 0) + 1
        print(f"[las_gate]   theta={base} press={_las_pressure():.3f} -> {_r}", flush=True)
    return _r

__all__ = ['_las_enabled', '_las_gate', '_las_pfx_observe', '_las_pfx_w', '_las_pressure', '_las_probe', '_las_note_queue']
