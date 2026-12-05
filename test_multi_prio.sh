#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：LAS 多维度优先级（§184）
set -u
cd ${CERES_ROOT}
FAIL=0

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile Kairos/framework/v2/scheduler.py \
  ../dispatch/balancer.py && echo "  PASS"

echo
echo "=== 2/3. 区分度随负载变化（SCALE_AGNOSTIC：不依赖 1..9 的量纲）==="
./venv/bin/python - <<'PY'
import os, sys, time
sys.path.insert(0, "${CERES_ROOT}/Kairos")
os.environ["CERES_PRIO_MODE"] = "multi"
from framework.v2.scheduler import struct_priority, Pending, set_load

def spread_and_vals(load):
    set_load(load)
    now = time.time()
    reqs = [("tiny", dict(s=1, b=1, m=0, w=16)),
            ("mid",  dict(s=1, b=1, m=0, w=128)),
            ("huge", dict(s=4, b=2, m=0, w=1024))]
    vals = [struct_priority(Pending(key=n, enqueued_at=now, **kw)) for n, kw in reqs]
    return vals, max(vals) - min(vals)

v_lo, s_lo = spread_and_vals(0.05)
v_hi, s_hi = spread_and_vals(0.95)
fmt = lambda vs: [round(v, 3) if isinstance(v, float) else v for v in vs]
print(f"  低负载(5%) : {fmt(v_lo)}  区分度={s_lo:.3f}")
print(f"  高负载(95%): {fmt(v_hi)}  区分度={s_hi:.3f}")

# 判据 1（不依赖量纲）：高负载的区分度必须显著大于低负载
ok_grow = s_hi > max(1e-6, s_lo) * 3
# 判据 2：高负载下工作量越大优先级越低（单调）
ok_mono = v_hi[0] <= v_hi[1] <= v_hi[2]
print(f"  {'PASS' if ok_grow else 'FAIL'} 区分度随负载增长（{s_hi/max(1e-9,s_lo):.1f}x > 3x）")
print(f"  {'PASS' if ok_mono else 'FAIL'} 高负载下工作量单调")
sys.exit(0 if (ok_grow and ok_mono) else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 4. 老化：等待久了优先级应上升 ==="
./venv/bin/python - <<'PY'
import os, sys, time
sys.path.insert(0, "${CERES_ROOT}/Kairos")
os.environ["CERES_PRIO_MODE"] = "multi"
from framework.v2.scheduler import struct_priority, Pending, set_load

set_load(0.5)
now = time.time()
fresh = struct_priority(Pending(key="f", s=4, b=1, m=0, w=512, enqueued_at=now))
old = struct_priority(Pending(key="o", s=4, b=1, m=0, w=512, enqueued_at=now - 10))
print(f"  刚入队={fresh}  等了10秒={old}")
ok = old < fresh or old == 1
print(f"  {'PASS（老化提升了优先级）' if ok else 'FAIL（老化无效）'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 5. 默认就是 multi（新机制是系统本身，不是可选开关）==="
./venv/bin/python - <<'PY'
import io, sys
s = io.open("${CERES_ROOT}/Kairos/framework/v2/scheduler.py", encoding="utf-8").read()
ok = 'CERES_PRIO_MODE", "multi"' in s
print(f"  {'PASS 默认 multi（新机制生效）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
