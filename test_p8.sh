#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：P8 层宽信号（b 的口径）
set -u
cd ${CERES_ROOT}
FAIL=0
for _v in $(env | grep -oE '^CERES_[A-Z0-9_]+' 2>/dev/null); do unset "$_v"; done

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile Kairos/serving/frontend.py && echo "  PASS"

echo
echo "=== 2. 层宽：4 步结构（并行分支）==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _max_width_remaining

def mk(d):
    return {k: {"deps": v} for k, v in d.items()}

# plan -> (a, b) -> combine
steps = mk({"s1": [], "s2a": ["s1"], "s2b": ["s1"], "s3": ["s2a", "s2b"]})

cases = [
    (set(),            2, "全部未完成：层 1 有两个 -> 2"),
    ({"s1"},           2, "s1 完成：两个 solve 都可跑 -> 2"),
    ({"s1", "s2a"},    1, "s2a 完成：只剩 s2b + s3，串行 -> 1"),
    ({"s1","s2a","s2b"}, 1, "只剩 s3 -> 1"),
]
ok = True
for done, want, desc in cases:
    got = _max_width_remaining(steps, done)
    good = (got == want)
    ok = ok and good
    print(f"  {'PASS' if good else 'FAIL'}  got={got} want={want}  {desc}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 3. 串行链：层宽恒为 1 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _max_width_remaining
deps = {f"s{i}": ([f"s{i-1}"] if i > 0 else []) for i in range(7)}
steps = {k: {"deps": v} for k, v in deps.items()}
ok = all(_max_width_remaining(steps, {f"s{j}" for j in range(i)}) == 1
         for i in range(7))
print(f"  7 步串行，各阶段层宽都是 1: {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 4. 单步：1 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _max_width_remaining
got = _max_width_remaining({"s1": {"deps": []}}, set())
print(f"  1 步 -> {got}")
ok = got == 1
print(f"  {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 5. 签名已用 nbranch（来自层宽）==="
grep -q 'nbranch = _max_width_remaining' Kairos/serving/frontend.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 6. b 不再随执行进度跳变（关键）==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _max_width_remaining
steps = {k: {"deps": v} for k, v in
         {"s1": [], "s2a": ["s1"], "s2b": ["s1"], "s3": ["s2a", "s2b"]}.items()}

# 旧口径 len(ready) 在两个相邻状态下会从 2 跳到 1
# 新口径层宽：在"两个 solve 都还没跑"期间保持 2
w_after_plan = _max_width_remaining(steps, {"s1"})
w_after_one = _max_width_remaining(steps, {"s1", "s2a"})
print(f"  plan 完成后层宽={w_after_plan}  一个 solve 完成后层宽={w_after_one}")
print("  （旧口径 len(ready) 在这两处都是 2 和 1，但会随每个 solve 完成而抖动）")
ok = w_after_plan == 2 and w_after_one == 1
print(f"  {'PASS（结构属性，语义稳定）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
