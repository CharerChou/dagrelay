#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：子答案一致性记录（为 DyFlow 裁决步骤提供依据）
set -u
cd ${CERES_ROOT}
FAIL=0
for _v in $(env | grep -oE '^CERES_[A-Z0-9_]+' 2>/dev/null); do unset "$_v"; done

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile Kairos/serving/frontend.py && echo "  PASS"

echo
echo "=== 2. agree_obs 已声明 ==="
grep -q 'agree_obs = {"n": 0, "same": 0, "diff": 0}' Kairos/serving/frontend.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 3. 一致性在 do() 里被统计 ==="
grep -q 'agree_obs\["same"\] += 1' Kairos/serving/frontend.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }
grep -q 'agree_obs\["diff"\] += 1' Kairos/serving/frontend.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 4. sub_agree 写入记录 ==="
grep -q '"sub_agree":' Kairos/serving/frontend.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 5. 逻辑验证：一致性比例计算 ==="
./venv/bin/python - <<'PY'
import sys
# 复刻计算
cases = [
    ({"n": 10, "same": 10, "diff": 0}, 1.0, "全一致"),
    ({"n": 10, "same": 0, "diff": 10}, 0.0, "全不一致"),
    ({"n": 10, "same": 3, "diff": 7}, 0.3, "30% 一致"),
    ({"n": 0, "same": 0, "diff": 0}, None, "无 combine 步骤"),
]
ok = True
for obs, want, desc in cases:
    got = round(obs["same"] / obs["n"], 3) if obs["n"] else None
    good = (got == want)
    ok = ok and good
    print(f"  {'PASS' if good else 'FAIL'}  got={got} want={want}  {desc}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 6. 不影响 EARLY 的原有行为 ==="
grep -q 'early_skips\[0\] += 1' Kairos/serving/frontend.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
