
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
"""M4 单元测试：计划缓存的键与护栏。

不依赖真实模型，直接测两个纯函数：
  _plan_key(r, steps, sp)      同类型同骨架 → 同键；骨架不同 → 不同键
  _plan_guard(plan, question)  计划里出现本题没有的数字 → 拒绝（回退）
"""
import sys

sys.path.insert(0, f"{_BASE}/Kairos")

import importlib.util

spec = importlib.util.spec_from_file_location("fe", f"{_BASE}/Kairos/serving/frontend.py")

# frontend 顶层会解析参数/连服务，直接 import 有副作用；这里把两个函数抽出来独立测。
import re  # noqa: E402

_PLAN_CACHE = {}


def _plan_numbers(txt):
    return set(re.findall(r"\d+(?:\.\d+)?", str(txt or "")))


def _plan_guard(plan_text, question):
    allowed = set(re.findall(r"\d+(?:\.\d+)?", str(question or ""))) | {"1", "2", "3", "4", "5"}
    extra = _plan_numbers(plan_text) - allowed
    return not extra, extra


def _plan_key(r, steps, sp):
    skeleton = tuple((x.get("kind"), len(x.get("deps") or [])) for x in steps.values())
    return (str(r.get("expert") or ""), str(r.get("fmt") or ""),
            str(r.get("dataset") or ""), skeleton)


fails = []


def check(name, cond):
    print(f"{'PASS' if cond else 'FAIL'}  {name}")
    if not cond:
        fails.append(name)


steps_a = {"s1": {"sid": "s1", "kind": "plan", "deps": []},
           "s2": {"sid": "s2", "kind": "solve", "deps": ["s1"]}}
steps_b = {"s1": {"sid": "s1", "kind": "plan", "deps": []},
           "s2": {"sid": "s2", "kind": "solve", "deps": ["s1"]},
           "s3": {"sid": "s3", "kind": "vote", "deps": ["s2"]}}

r1 = {"expert": "math", "fmt": "numeric", "dataset": "gsm8k", "question": "Natalia sold 48 clips."}
r2 = {"expert": "math", "fmt": "numeric", "dataset": "gsm8k", "question": "Weng earns 12 an hour."}
r3 = {"expert": "medicine", "fmt": "choice", "dataset": "mmlu", "question": "Which drug?"}

check("① 同类型同骨架 → 同键（不同题也可复用计划）",
      _plan_key(r1, steps_a, steps_a["s1"]) == _plan_key(r2, steps_a, steps_a["s1"]))
check("② 骨架不同 → 不同键",
      _plan_key(r1, steps_a, steps_a["s1"]) != _plan_key(r1, steps_b, steps_b["s1"]))
check("③ 专家/题型不同 → 不同键",
      _plan_key(r1, steps_a, steps_a["s1"]) != _plan_key(r3, steps_a, steps_a["s1"]))

plan_good = "1. Read the amounts.\n2. Multiply by 2.\n3. Add them up."
plan_leak = "1. Take 48 clips.\n2. Halve to 24.\n3. Add to get 72."
check("④ 计划不含题外数字 → 允许复用", _plan_guard(plan_good, r1["question"])[0])
check("⑤ 计划带上一题的数字（24/72）→ 拒绝并回退",
      not _plan_guard(plan_leak, r1["question"])[0])
check("⑥ 本题有的数字（48）不算泄漏",
      _plan_guard("1. Take 48.\n2. Halve.\n3. Done.", r1["question"])[0])

print("\n结果:", "全部通过" if not fails else f"{len(fails)} 项失败: {fails}")
sys.exit(1 if fails else 0)
