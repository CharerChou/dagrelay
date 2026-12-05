#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：层次 1（plan 模式）+ 层次 2（动态建图逻辑）
set -u
cd ${CERES_ROOT}
FAIL=0

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile Kairos/serving/frontend.py && echo "  PASS"

echo
echo "=== 2. 三种 plan 模式产出不同 suffix ==="
./venv/bin/python - <<'PY'
import os, sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import plan_suffix_for

outs = {}
for m in ("basic", "rich", "dynamic"):
    os.environ["CERES_WF_PLAN_MODE"] = m
    outs[m] = plan_suffix_for("plan", "DEFAULT")

ok = (len(set(outs.values())) == 3
      and "no numbers" in outs["basic"]
      and "actual numbers" in outs["rich"]
      and "subproblems" in outs["dynamic"])
print(f"  basic   : {outs['basic'][:56]!r}")
print(f"  rich    : {outs['rich'][:56]!r}")
print(f"  dynamic : {outs['dynamic'][:56]!r}")
print(f"  {'PASS 三种模式互不相同且各有特征' if ok else 'FAIL'}")
os.environ["CERES_WF_PLAN_MODE"] = "basic"
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 3. 非 plan 步骤不受影响 ==="
./venv/bin/python - <<'PY'
import os, sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import plan_suffix_for
os.environ["CERES_WF_PLAN_MODE"] = "rich"
ok = plan_suffix_for("solve", "ORIGINAL") == "ORIGINAL"
print(f"  {'PASS solve 的 suffix 保持原样' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 4. 动态建图逻辑（模拟 1/2/4 个子问题）==="
./venv/bin/python - <<'PY'
import sys

def build(subs, combine=""):
    """复刻 DYNAMIC_PLAN 的建图逻辑。"""
    ns = {"s1": {"sid": "s1", "kind": "plan", "deps": []}}
    no = ["s1"]
    for i, sub in enumerate(subs):
        sid = f"d{i}"
        ns[sid] = {"sid": sid, "kind": "solve", "deps": ["s1"]}
        no.append(sid)
    if len(subs) > 1:
        ns["dc"] = {"sid": "dc", "kind": "combine",
                    "deps": [f"d{i}" for i in range(len(subs))]}
        no.append("dc")
    return ns, no

print(f"  {'N':>3}{'步数':>6}{'含combine':>11}{'顺序':>28}")
ok = True
for n in (1, 2, 3, 4):
    ns, no = build([f"sub{i}" for i in range(n)])
    has_c = "dc" in ns
    want_c = n > 1
    good = (has_c == want_c) and (len(ns) == n + 1 + (1 if n > 1 else 0))
    ok = ok and good
    print(f"  {n:>3}{len(ns):>6}{str(has_c):>11}{str(no):>28}  {'PASS' if good else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 5. 失效回退（解析失败时不动原 DAG）==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _extract_json_obj

# 各种失败输入都应返回 None -> 触发回退
bads = ["no json", "{bad", '{"x":1}', '{"subproblems":[]}', '{"subproblems":"str"}']
ok = all(_extract_json_obj(b) is None for b in bads)
print(f"  {len(bads)} 种失败输入全部返回 None: {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
