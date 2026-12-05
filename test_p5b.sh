#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：P5 单一出口 + 等待vs慢机比较（D-4, D-6）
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
echo "=== 2. DM_CHEAP 不再覆盖 primary（排除注释）==="
if grep -v '^\s*#' ../dispatch/balancer.py | grep -q 'primary = min(_fast_free\|primary = min(_slow'; then
  echo "  FAIL 仍有覆盖"; FAIL=$((FAIL+1))
else
  echo "  PASS"
fi

echo
echo "=== 3. 单一出口开关存在 ==="
grep -q 'CERES_DM_SINGLE_EXIT' ../dispatch/balancer.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 4. 量纲：queued 请求数被乘成秒 ==="
grep -q '_waiting_n = float(self.engine_waiting.get(u, 0.0))' ../dispatch/balancer.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

cat > /tmp/_p5case.py <<'PYEOF'
import os, sys, threading
sys.path.insert(0, "${CERES_ROOT}/Kairos")
_o = threading.Thread
class _N:
    def __init__(self, *a, **k): self.daemon = True
    def start(self): pass
threading.Thread = _N
from serving.balancer import Balancer, Slot
threading.Thread = _o

os.environ.pop("CERES_ADMISSION", None)

def build(fast_inflight, fast_queued=0.0, tok=128):
    ur = ["http://127.0.0.1:801%d" % i for i in range(3)]
    slow = "http://127.0.0.1:18010"
    urls = ur + [slow]
    b = Balancer(urls, dispatch="dualmaps")
    with b.lock:
        b.inflight = {u: (fast_inflight if u != slow else 0) for u in urls}
        b.inflight_work = {u: 0 for u in urls}
        b.engine_cap = {u: 8 for u in urls}
        b.engine_waiting = {u: (fast_queued if u != slow else 0.0) for u in urls}
        b.svc_ewma = {u: 0.5 for u in ur}
        b.svc_ewma[slow] = 5.0
        b.served_tokens = {u: 5000 for u in urls}
        b.served_time = {u: 10.0 for u in urls}
        for u in ur:
            b.service_model.set_prior(u, 0.20, 0.0055)
        b.service_model.set_prior(slow, 6.17, 0.0173)
    slot = Slot(key="k", prompt="p", max_tokens=tok,
                sig="s=2|b=1|m=0", s=2, b=1, m=0)
    u = b._pick_url(slot)
    return None if u is None else u.rsplit(":", 1)[-1]

print("=== 5. 快机空闲 -> 选快机 ===")
n_slow = 0
for i in range(10):
    if build(0) == "18010":
        n_slow += 1
print(f"  10 次中慢机 {n_slow} 次")
ok5 = n_slow == 0
print(f"  {'PASS' if ok5 else 'FAIL'}")

print()
print("=== 6. 快机满、无排队 -> 等（返回 None）===")
r6 = build(8, fast_queued=0.0)
print(f"  结果: {r6}")
ok6 = r6 is None
print(f"  {'PASS（不急着用慢机，先排队）' if ok6 else 'FAIL'}")

print()
print("=== 7. 快机满 + 排队很深 -> 慢机自然胜出 ===")
r7 = build(8, fast_queued=10.0)
print(f"  结果: {r7}")
ok7 = r7 == "18010"
print(f"  {'PASS（等太久，用慢机）' if ok7 else 'FAIL'}")

# 用 os._exit 规避解释器退出时的 segfault（_NoThread 替换的副作用）
import os as _os
_os._exit(0 if (ok5 and ok6 and ok7) else 1)
PYEOF

echo
./venv/bin/python /tmp/_p5case.py
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
