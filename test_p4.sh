#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：P4 关键路径（D-3）
set -u
cd ${CERES_ROOT}

# 清理继承的 CERES_*（避免前一测试污染）
for _v in $(env | grep -oE '^CERES_[A-Z0-9_]+' 2>/dev/null); do
  unset "$_v"
done
FAIL=0

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile Kairos/serving/frontend.py && echo "  PASS"

echo
echo "=== 2. 关键路径计算正确（并行分支不算双倍）==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _critical_path_remaining

def mk(d):
    return {k: {"deps": v} for k, v in d.items()}

# 4 步：s1 -> (s2a, s2b) -> s3
steps = mk({"s1": [], "s2a": ["s1"], "s2b": ["s1"], "s3": ["s2a", "s2b"]})

cases = [
    (set(),                 3, "全部未完成：关键路径 s1->s2a->s3 = 3（总步数 4）"),
    ({"s1"},                2, "s1 完成：s2a->s3 = 2（剩余步数 3）"),
    ({"s1", "s2a"},         2, "s2a 完成：s2b->s3 = 2"),
    ({"s1", "s2a", "s2b"},  1, "只剩 s3：1"),
    ({"s1","s2a","s2b","s3"}, 0, "全部完成：0"),
]
ok = True
for done, want, desc in cases:
    got = _critical_path_remaining(steps, done)
    good = (got == want)
    ok = ok and good
    print(f"  {'PASS' if good else 'FAIL'}  got={got} want={want}  {desc}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 3. 串行链：关键路径 == 总步数 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _critical_path_remaining

# 7 步纯串行
deps = {f"s{i}": ([f"s{i-1}"] if i > 0 else []) for i in range(7)}
steps = {k: {"deps": v} for k, v in deps.items()}
got = _critical_path_remaining(steps, set())
print(f"  7 步串行 -> {got}（应为 7）")
ok = got == 7
print(f"  {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 4. 单步请求：1 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _critical_path_remaining
steps = {"s1": {"deps": []}}
got = _critical_path_remaining(steps, set())
print(f"  1 步 -> {got}")
ok = got == 1
print(f"  {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 5. 环不会死循环（防御）==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _critical_path_remaining
steps = {"a": {"deps": ["b"]}, "b": {"deps": ["a"]}}   # 人为构造环
try:
    got = _critical_path_remaining(steps, set())
    print(f"  环形 DAG -> {got}（未死循环）")
    ok = got >= 1
except RecursionError:
    ok = False
    print("  FAIL 递归溢出")
print(f"  {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 6. 签名里使用关键路径 cp（在 sig.py 中生成）==="
grep -q 's={cp}' Kairos/serving/sig.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
