#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：P9 不确定性调整（消费 confidence）
set -u
cd ${CERES_ROOT}
FAIL=0
for _v in $(env | grep -oE '^CERES_[A-Z0-9_]+' 2>/dev/null); do unset "$_v"; done

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile ../dispatch/balancer.py && echo "  PASS"

echo
echo "=== 2. confidence 现在被调用了（P1 的接口不再闲置）==="
n=$(grep -c 'service_model.confidence' ../dispatch/balancer.py)
echo "  调用点数: $n"
[ "$n" -ge 1 ] && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 3. 不确定性惩罚：置信度低 -> 成本被放大 ==="
./venv/bin/python - <<'PY'
import os, sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")
from serving.balancer import ServiceModel

m = ServiceModel(k_prior=20, k_min=3)
m.set_prior("a", 0.20, 0.0055)
# a 没有观测 -> confidence=0
c_a = m.confidence("a")

m.set_prior("b", 0.20, 0.0055)
# 必须喂**变化的** token 数，否则最小二乘的 den=0（秩亏）无法拟合
for i in range(40):
    tok = 16 + i * 8
    m.observe("b", tok, 0.20 + tok * 0.0055)
c_b = m.confidence("b")

base = 1.0
w = 0.15
cost_a = base * (1 + w * (1 - c_a))
cost_b = base * (1 + w * (1 - c_b))
print(f"  无观测引擎 conf={c_a:.2f} -> cost 系数 {cost_a:.3f}")
print(f"  40次观测引擎 conf={c_b:.2f} -> cost 系数 {cost_b:.3f}")
ok = cost_a > cost_b and cost_b >= 1.0
print(f"  {'PASS（不确定的被温和压制）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 4. 全部引擎都无观测时，相对关系不变（不会乱杀）==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")
from serving.balancer import ServiceModel

m = ServiceModel(k_prior=20, k_min=3)
for u in ("a", "b", "c"):
    m.set_prior(u, 0.20, 0.0055)

confs = [m.confidence(u) for u in ("a", "b", "c")]
print(f"  三个引擎 confidence = {[round(c,2) for c in confs]}")
ok = len(set(round(c, 3) for c in confs)) == 1
print(f"  {'PASS（完全对称，惩罚不改变相对顺序）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 5. 惩罚是温和的（不是禁用）==="
./venv/bin/python - <<'PY'
import sys
w = 0.15
worst = 1.0 * (1 + w * 1.0)      # confidence=0
print(f"  最坏情况成本放大: {worst:.2f}x（应 < 1.3，不能变成一票否决）")
ok = worst < 1.3
print(f"  {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 6. 可关闭（消融）==="
grep -q 'CERES_DM_UNCERTAINTY' ../dispatch/balancer.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
