# -*- coding: utf-8 -*-
"""由 S1 分层重构自动生成（import 块复用原文，常量集中在 core.constants）。"""
from __future__ import annotations

import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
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




def _pad_text():
    global _PREFIX_PAD
    if _PREFIX_PAD is None:
        n = int(os.environ.get("CERES_PREFIX_PAD", "0"))
        if n <= 0:
            _PREFIX_PAD = ""
        else:
            unit = ("The following is reference material for the task. "
                    "It contains general notes and does not affect the answer. ")
            _PREFIX_PAD = (unit * (n // len(unit) + 1))[:n]
    return _PREFIX_PAD   # 默认开：命中就省，不命中不额外花钱

def _sig_measured(task_type: str) -> int:
    """按实测时延中位数给优先级：越短的题 s 越小（越先服务）。"""
    global _SIG_MEASURED
    if _SIG_MEASURED is None:
        import json as _json
        path = os.environ.get("CERES_SIG_TABLE", f"{_BASE}/sig_measured.json")
        try:
            _SIG_MEASURED = _json.load(open(path, encoding="utf-8"))
        except Exception:
            _SIG_MEASURED = {}
    return _SIG_MEASURED

def build_signature(task_type: str, mem_hit: int = 0, maxtok: int = 0) -> str:
    # CERES_SIG_MODE=uniform：所有请求给同一个签名 → 调度器退化成纯 FCFS。
    # CERES_SIG_SRC=measured：用实测时延中位数决定优先级，而不是"剩余步数"这种静态估计。
    if os.environ.get("CERES_SIG_MODE", "struct") == "uniform":
        return "s=2|b=1|m=0"
    if os.environ.get("CERES_SIG_COST", "1") == "1" and maxtok:
        # 成本分级：用"请求预算"当成本代理，按 64 token 一档映射到 1~9。
        # 成本均匀时（例如全部 128 token）所有请求同级，调度退化为 FCFS，不会引入额外抖动。
        s = max(1, min(9, int(round(maxtok / 64.0))))
        return f"s={s}|b=1|m={mem_hit}"
    if os.environ.get("CERES_SIG_SRC", "static") == "measured":
        tbl = _sig_measured(task_type) or {}
        med = float(tbl.get(str(task_type), 0.0))
        s = max(1, min(9, int(round(med / 2.0)))) if med > 0 else 2
        return f"s={s}|b=1|m={mem_hit}"
    s, b = SIG_TABLE.get(str(task_type or ""), (2, 1))
    return f"s={s}|b={b}|m={mem_hit}"

__all__ = ['_pad_text', '_sig_measured', 'build_signature']
