#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：DyFlow 自适应分解深度（§185）
set -u
cd ${CERES_ROOT}
FAIL=0

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile Kairos/serving/frontend.py && echo "  PASS"

echo
echo "=== 2. plan suffix 要求 difficulty ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _PLAN_SUFFIX
d = _PLAN_SUFFIX["dynamic"]
ok = ('"difficulty"' in d or "difficulty" in d) and "easy|medium|hard" in d
print(f"  含 difficulty 字段: {'PASS' if ok else 'FAIL'}")
print(f"  片段: {d[:100]!r}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 3. 内在难度分级（按数字个数/长度）==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _intrinsic_level

cases = [
    ("Tom has 2 apples.", 0, "简短少数字 -> easy"),
    ("A box has 4 red, 5 blue, 6 green and 7 white balls. How many balls?", 1, "4数字 -> medium"),
    ("A store sells 5 kinds of items at 12, 15, 20 and 30 dollars each; "
     "if a customer buys 3 of each and gets a 10% discount, plus 7 tax, "
     "how much does he pay in total after also returning 2 items costing 8 each?",
     2, "长且多数字 -> hard"),
]
ok = True
for q, want, desc in cases:
    got = _intrinsic_level(q)
    good = (got == want)
    ok = ok and good
    print(f"  {'PASS' if good else 'FAIL'}  want={want} got={got}  {desc}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 4. 校准：简单题不该被分解成 4 个 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _calibrate_subs

q_easy = "Tom has 2 apples."
spec = {"difficulty": "hard", "subproblems": ["a", "b", "c", "d"], "combine": "x"}
subs, lvl, trimmed = _calibrate_subs(spec, q_easy)
print(f"  简单题 + 模型自称 hard + 4 个子问题 -> level={lvl} n={len(subs)} trimmed={trimmed}")
ok = (lvl == 0 and len(subs) == 1 and trimmed)
print(f"  {'PASS（压回 1 个）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 5. 校准：难题允许 3-4 个 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _calibrate_subs

q_hard = ("A store sells 5 kinds of items at 12, 15, 20 and 30 dollars; "
          "buy 3 of each, 10% discount, 7 tax, return 2 items at 8 each, "
          "and split the bill among 4 people. How much per person?")
for n in (3, 4, 5):
    spec = {"difficulty": "hard", "subproblems": [f"s{i}" for i in range(n)],
            "combine": "c"}
    subs, lvl, trimmed = _calibrate_subs(spec, q_hard)
    print(f"  难题 + {n} 个子问题 -> level={lvl} n={len(subs)} trimmed={trimmed}")
# 3 和 4 应保留，5 应裁到 4
ok = True
for n, want in ((3, 3), (4, 4), (5, 4)):
    spec = {"difficulty": "hard", "subproblems": [f"s{i}" for i in range(n)], "combine": "c"}
    subs, lvl, _ = _calibrate_subs(spec, q_hard)
    ok = ok and len(subs) == want
print(f"  {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 6. 中等题下限 2 个 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
from frontend import _calibrate_subs

q_med = "A box has 4 red, 5 blue, 6 green and 7 white balls. How many?"
spec = {"difficulty": "medium", "subproblems": ["only_one"], "combine": ""}
subs, lvl, _ = _calibrate_subs(spec, q_med)
print(f"  中等题 + 只给 1 个 -> level={lvl} n={len(subs)}（floor=2，但只有 1 个可用）")
# floor=2 但 subs 只有 1 个，n 应为 1（不能凭空造）
ok = lvl == 1 and len(subs) == 1
print(f"  {'PASS（不凭空造子问题）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
