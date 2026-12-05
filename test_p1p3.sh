#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 验证 P1+P3：ServiceModel 接入 + admission 默认修正
set -u
cd ${CERES_ROOT}
FAIL=0

# 清理可能从 selftest 继承的 CERES_* 变量（否则前一个测试的设置会污染本测试）
unset_all_ceres () {
  for v in $(env | grep -oE '^CERES_[A-Z0-9_]+' 2>/dev/null); do
    unset "$v"
  done
}
unset_all_ceres

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile ../dispatch/balancer.py && echo "  PASS"

echo
echo "=== 2. admission 默认已是 capacitated（D-1）==="
grep -q 'CERES_ADMISSION", "capacitated"' ../dispatch/balancer.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 3. 探测值会成为 ServiceModel 先验 ==="
grep -q 'self.service_model.set_prior(u, a, b)' ../dispatch/balancer.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 4. _est 优先走 ServiceModel ==="
grep -q 'self.service_model.est(u, tok)' ../dispatch/balancer.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 5. 端到端：设先验后 _pick_url 不再选慢机 ==="
./venv/bin/python - <<'PY'
import os, sys, threading
sys.path.insert(0, "${CERES_ROOT}/Kairos")
_orig = threading.Thread
class _NT:
    def __init__(self, *a, **k): self.daemon = True
    def start(self): pass
threading.Thread = _NT
from serving.balancer import Balancer, Slot
threading.Thread = _orig

os.environ.pop("CERES_ADMISSION", None)   # 用默认（capacitated）
ur = ["http://127.0.0.1:801%d" % i for i in range(3)]
slow = "http://127.0.0.1:18010"
urls = ur + [slow]
b = Balancer(urls, dispatch="dualmaps")

with b.lock:
    b.inflight = {u: (4 if u != slow else 0) for u in urls}
    b.inflight_work = {u: 0 for u in urls}
    b.engine_cap = {u: 8 for u in urls}
    b.svc_ewma = {u: 0.5 for u in ur}
    b.svc_ewma[slow] = 5.0
    b.served_tokens = {u: 5000 for u in urls}
    b.served_time = {u: 10.0 for u in urls}
    # 通过 ServiceModel 的先验接口设置（这是生产路径）
    for u in ur:
        b.service_model.set_prior(u, 0.20, 0.0055)
    b.service_model.set_prior(slow, 6.17, 0.0173)
    b.svc_fixed = {u: 0.20 for u in ur}
    b.svc_fixed[slow] = 6.17
    b.svc_pertok = {u: 0.0055 for u in ur}
    b.svc_pertok[slow] = 0.0173

slot = Slot(key="k", prompt="p", max_tokens=128, sig="s=2|b=1|m=0", s=2, b=1, m=0)
base = dict(b.inflight)
picks = []
for i in range(20):
    u = b._pick_url(slot)
    picks.append(u.rsplit(":", 1)[-1])
    with b.lock:
        b.inflight = dict(base)

slow_n = picks.count("18010")
print(f"  20 次派发，慢机占 {slow_n} 次（{100*slow_n/20:.0f}%）")
ok = slow_n == 0
print(f"  {'PASS（快机 inflight=4 < cap=8，不该用慢机）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 6. 快机真满时的行为（P5 后：排队等，而非立刻用慢机）==="
./venv/bin/python - <<'PY'
import os, sys, threading
sys.path.insert(0, "${CERES_ROOT}/Kairos")
_orig = threading.Thread
class _NT:
    def __init__(self, *a, **k): self.daemon = True
    def start(self): pass
threading.Thread = _NT
from serving.balancer import Balancer, Slot
threading.Thread = _orig

os.environ.pop("CERES_ADMISSION", None)
ur = ["http://127.0.0.1:801%d" % i for i in range(3)]
slow = "http://127.0.0.1:18010"
urls = ur + [slow]
b = Balancer(urls, dispatch="dualmaps")

with b.lock:
    # 快机 = cap（真满）
    b.inflight = {u: (8 if u != slow else 0) for u in urls}
    b.inflight_work = {u: 0 for u in urls}
    b.engine_cap = {u: 8 for u in urls}
    b.svc_ewma = {u: 0.5 for u in ur}
    b.svc_ewma[slow] = 5.0
    b.served_tokens = {u: 5000 for u in urls}
    b.served_time = {u: 10.0 for u in urls}
    for u in ur:
        b.service_model.set_prior(u, 0.20, 0.0055)
    b.service_model.set_prior(slow, 6.17, 0.0173)

slot = Slot(key="k", prompt="p", max_tokens=128, sig="s=2|b=1|m=0", s=2, b=1, m=0)
u = b._pick_url(slot)
name = "(None=排队)" if u is None else u.rsplit(":", 1)[-1]
print(f"  快机全满、无排队时: {name}")
# P5 后：快机满但排队不深 -> 返回 None（让请求排队，比用慢机快）
# 这才是"慢机是最后手段"的正确实现：不是"满了就用慢机"，
# 而是"等快机 vs 用慢机哪个快就用哪个"。
ok = u is None
print(f"  {'PASS（选择排队等快机）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
