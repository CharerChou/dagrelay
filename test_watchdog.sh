#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：停滞看门狗（STALL_WATCHDOG, R62）
set -u
cd ${CERES_ROOT}
FAIL=0

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile ../dispatch/balancer.py && echo "  PASS"

echo
echo "=== 2. 队列非空 + 无派发 => 应打出 [stall] ==="
./venv/bin/python - <<'PY'
import io, sys, time, contextlib
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
sys.path.insert(0, "${CERES_ROOT}/Kairos")
import balancer as B

A = ["http://127.0.0.1:8010", "http://127.0.0.1:8011"]
b = B.Balancer(A, aging=0.0, seq_cap=4, dispatch="dualmaps")
for u in A:
    b.engine_cap[u] = 4
b.queue.append(object())                       # 队列非空
b.stats["dispatched"] = 7

# 第一次调用只初始化基线
buf = io.StringIO()
with contextlib.redirect_stdout(buf):
    b._stall_check()
first = buf.getvalue()

# 把基线推到 40 秒前，再调一次 => 应触发
b._stall_last = (time.time() - 40.0, 7)
buf2 = io.StringIO()
with contextlib.redirect_stdout(buf2):
    b._stall_check()
second = buf2.getvalue()

print(f"  第一次输出: {first.strip()!r}")
print(f"  第二次输出: {second.strip()[:120]!r}")
ok1 = first.strip() == ""
ok2 = "[stall]" in second and "q=1" in second and "dispatched=7" in second
print(f"  {'PASS' if ok1 else 'FAIL'} 首次不误报")
print(f"  {'PASS' if ok2 else 'FAIL'} 停滞时报出 q / dispatched / caps")
sys.exit(0 if (ok1 and ok2) else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 3. 有派发进展时不应误报 ==="
./venv/bin/python - <<'PY'
import io, sys, time, contextlib
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
sys.path.insert(0, "${CERES_ROOT}/Kairos")
import balancer as B

A = ["http://127.0.0.1:8010"]
b = B.Balancer(A, aging=0.0, seq_cap=4, dispatch="dualmaps")
b.queue.append(object())
b.stats["dispatched"] = 3
b._stall_last = (time.time() - 40.0, 3)
b.stats["dispatched"] = 9                        # 有进展
buf = io.StringIO()
with contextlib.redirect_stdout(buf):
    b._stall_check()
out = buf.getvalue()
ok = "[stall]" not in out
print(f"  输出: {out.strip()!r}")
print(f"  {'PASS' if ok else 'FAIL'} 有进展时不误报")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
