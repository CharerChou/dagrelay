#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：ServiceModel（P1，目标第 2 步）
set -u
cd ${CERES_ROOT}

# 清理继承的 CERES_*（避免前一测试污染）
for _v in $(env | grep -oE '^CERES_[A-Z0-9_]+' 2>/dev/null); do
  unset "$_v"
done
FAIL=0

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile ../dispatch/balancer.py && echo "  PASS"

echo
echo "=== 2. 无信息时返回 None（调用方退回旧口径）==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")
from serving.balancer import ServiceModel
m = ServiceModel()
ok = m.est("a", 128) is None
print(f"  {'PASS' if ok else 'FAIL'}  est={m.est('a', 128)}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 3. 只有先验时直接用先验 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")
from serving.balancer import ServiceModel
m = ServiceModel()
m.set_prior("fast", 0.20, 0.0055)
v = m.est("fast", 128)
want = 0.20 + 128 * 0.0055
ok = abs(v - want) < 1e-6
print(f"  {'PASS' if ok else 'FAIL'}  est={v:.4f} want={want:.4f}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 4. 观测足够后，估计向观测靠拢 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")
from serving.balancer import ServiceModel

m = ServiceModel(k_prior=20, k_min=3)
m.set_prior("e", 0.20, 0.0055)          # 先验：128tok -> 0.904
# 真实值：fixed=1.0, per_tok=0.02 -> 128tok = 3.56
for i in range(60):
    m.observe("e", 32 + i, 1.0 + (32 + i) * 0.02)

v = m.est("e", 128)
conf = m.confidence("e")
print(f"  est(128)={v:.3f}  confidence={conf:.2f}  (先验 0.904 / 真实 3.56)")
ok = v > 2.5 and conf > 0.7
print(f"  {'PASS（已向观测靠拢）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 5. 样本少时仍信先验 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")
from serving.balancer import ServiceModel

m = ServiceModel(k_prior=20, k_min=3)
m.set_prior("e", 0.20, 0.0055)
for i in range(4):          # 只有 4 个样本
    m.observe("e", 32 + i, 5.0)   # 观测值很离谱

v = m.est("e", 128)
conf = m.confidence("e")
print(f"  est(128)={v:.3f}  confidence={conf:.2f}  (应先验附近 0.904)")
ok = v < 1.5
print(f"  {'PASS（少数样本不足以推翻先验）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 6. 最小二乘比两点法更稳（加噪声仍接近真值）==="
./venv/bin/python - <<'PY'
import random, sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")
from serving.balancer import ServiceModel

random.seed(7)
m = ServiceModel(k_prior=1, k_min=3)   # 几乎不信先验，纯看观测
m.set_prior("e", 0.0, 0.0)
TRUE_F, TRUE_P = 0.5, 0.01
for i in range(50):
    tok = random.randint(16, 512)
    noise = random.gauss(0, 0.05)
    m.observe("e", tok, TRUE_F + tok * TRUE_P + noise)

v = m.est("e", 256)
want = TRUE_F + 256 * TRUE_P     # 3.06
err = abs(v - want) / want
print(f"  est(256)={v:.3f}  真值={want:.3f}  相对误差={err*100:.1f}%")
ok = err < 0.10
print(f"  {'PASS（<10% 误差）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
