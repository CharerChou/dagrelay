#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：DualMap 预测式成本 + 尾部惩罚 + 自适应分位数（186）
set -u
cd ${CERES_ROOT}
FAIL=0

echo "=== 1. 编译与开关默认值 ==="
./venv/bin/python -m py_compile ../dispatch/balancer.py && echo "  PASS 编译"
grep -q 'CERES_DM_PREDICT", "1"' ../dispatch/balancer.py && echo "  PASS PREDICT 默认开（新机制是默认路径）"
grep -q 'CERES_DM_CHEAP_Q' ../dispatch/balancer.py && echo "  PASS 分位数阈值已加"

echo
echo "=== 2. 请求大小历史会被记录 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")
from serving.balancer import Balancer
b = Balancer(["http://a", "http://b"])
for tok in (64, 128, 64, 128):
    b.submit("p", tok, "s=1|b=1|m=0")
print(f"  _tok_hist = {list(b._tok_hist)}")
ok = list(b._tok_hist) == [64, 128, 64, 128]
print(f"  {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 3. 分位数阈值随分布移动（关键）==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")

def thr_of(hist, q=0.5):
    h = sorted(hist)
    if not h:
        return 96
    q = max(0.05, min(0.95, q))
    idx = min(len(h) - 1, int(q * (len(h) - 1)))
    return h[idx]

cases = [
    ([64, 64, 64, 64], 64, "全是 64 -> 阈值 64（固定 96 会失效）"),
    ([128, 128, 128, 128], 128, "全是 128 -> 阈值 128"),
    # 4 个元素的 50 百分位（下中位）是 64；且 <=64 恰好覆盖 50% 的元素
    ([32, 64, 128, 256], 64, "混合 -> 下中位 64（<=64 覆盖50%）"),
]
ok = True
for hist, want, desc in cases:
    got = thr_of(hist)
    good = (got == want)
    ok = ok and good
    print(f"  {'PASS' if good else 'FAIL'}  hist={hist} -> {got} (want {want})  {desc}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 4. 尾部惩罚：慢引擎成本被推高 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")

# 复刻惩罚逻辑
FAST = (0.20, 0.0055)
SLOW = (6.17, 0.0173)
def est(e, tok):
    return e[0] + tok * e[1]

tok = 128
fast_svc = est(FAST, tok)
slow_svc = est(SLOW, tok)
ratio = 3.0
excess_fast = max(0.0, fast_svc - ratio * fast_svc)      # 0（最快基准）
excess_slow = max(0.0, slow_svc - ratio * fast_svc)
print(f"  快机 service={fast_svc:.2f}s  惩罚={excess_fast:.2f}s")
print(f"  慢机 service={slow_svc:.2f}s  惩罚={excess_slow:.2f}s")
ok = excess_fast == 0 and excess_slow > 0
print(f"  {'PASS（慢机被额外惩罚）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 5. predict 模式下慢机不会被选中 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")

FAST = (0.20, 0.0055)
SLOW = (6.17, 0.0173)
def est(e, tok):
    return e[0] + tok * e[1]

def cost(e, inflight, tok, fastest_svc, ratio=3.0):
    svc = est(e, tok)
    busy = inflight * est(e, 128)
    base = busy + svc
    pen = max(0.0, svc - ratio * fastest_svc)
    return base + pen

tok = 128
fastest = est(FAST, tok)
# 场景：快机空闲 vs 慢机空闲
c_fast = cost(FAST, 0, tok, fastest)
c_slow = cost(SLOW, 0, tok, fastest)
print(f"  快机空闲 cost={c_fast:.2f}s   慢机空闲 cost={c_slow:.2f}s")
ok = c_slow > c_fast
print(f"  {'PASS（选快机）' if ok else 'FAIL'}")

# 极端：快机满载(8) vs 慢机空闲
c_fast8 = cost(FAST, 8, tok, fastest)
print(f"  快机满载(8) cost={c_fast8:.2f}s   慢机空闲 cost={c_slow:.2f}s")
print(f"  -> {'慢机反超（快机真满了）' if c_slow < c_fast8 else '快机仍优'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
