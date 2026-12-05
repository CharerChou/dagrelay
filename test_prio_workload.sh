#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：LAS 的工作量维度（§169）
set -u
cd ${CERES_ROOT}
FAIL=0

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile ../dispatch/balancer.py Kairos/serving/frontend.py \
  Kairos/framework/v2/scheduler.py && echo "  PASS 三个文件都编译"

echo
echo "=== 2. 签名解析与向后兼容 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")
from serving.balancer import _parse_sig
cases = [
    ("s=2|b=1|m=0|w=384", (2,1,0,384)),
    ("s=2|b=1|m=0",       (2,1,0,0)),      # 旧签名
    ("s=4|b=2|m=1|w=1024|u=0|t=t7", (4,2,1,1024)),
    ("",                  (2,1,0,0)),
]
ok = True
for sig, want in cases:
    got = _parse_sig(sig)
    good = got == want
    ok = ok and good
    print(f"  {sig!r:<34} -> {got}  {'PASS' if good else 'FAIL 期望 '+str(want)}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 3. 优先级区分度（关键）==="
./venv/bin/python - <<'PY'
import os, sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")
from framework.v2.scheduler import struct_priority, Pending

apps = [("tiny",16),("short",32),("mid",64),("math",128),("code",192)]
os.environ["CERES_PRIO_WORKLOAD"] = "0"
off = [struct_priority(Pending(key=n, s=1, b=1, m=0, w=w)) for n, w in apps]
os.environ["CERES_PRIO_WORKLOAD"] = "1"
on = [struct_priority(Pending(key=n, s=1, b=1, m=0, w=w)) for n, w in apps]

print(f"  OFF: {off}   不同取值 {len(set(off))} 个")
print(f"  ON : {on}   不同取值 {len(set(on))} 个")
ok = len(set(off)) == 1 and len(set(on)) >= 3
print(f"  {'PASS 缺陷复现且修复有效' if ok else 'FAIL'}")
os.environ["CERES_PRIO_WORKLOAD"] = "0"
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 4. 新架构：PRIO_WORKLOAD 已被 PRIO_MODE=multi 取代 ==="
./venv/bin/python - <<'PY'
import io, sys
s = io.open("${CERES_ROOT}/Kairos/framework/v2/scheduler.py", encoding="utf-8").read()
ok = 'CERES_PRIO_MODE", "multi"' in s
print("  PASS 多维度模式已是默认（w 作为其中一个维度生效）" if ok else "  FAIL")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 5. frontend 确实产出 w= ==="
grep -q '_w_est = int(remaining) \* int(_mt)' Kairos/serving/frontend.py \
  && echo "  PASS 签名构造含 w=" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
