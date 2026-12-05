#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# P7-A：验证消融路径仍能复现旧行为（用于 A/B 对比）
# 这三个旧机制完整保留，只是不再是默认。
set -u
cd ${CERES_ROOT}
FAIL=0
for _v in $(env | grep -oE '^CERES_[A-Z0-9_]+' 2>/dev/null); do unset "$_v"; done

echo "============================================================"
echo "P7-A：消融路径验证（旧机制仍可显式复现）"
echo "============================================================"

echo
echo "=== 1. PRIO_MODE=table：退回单维度排序 ==="
./venv/bin/python - <<'PY'
import os, sys, time
sys.path.insert(0, "${CERES_ROOT}/Kairos")
os.environ["CERES_PRIO_MODE"] = "table"
os.environ["CERES_PRIO_WORKLOAD"] = "0"
from framework.v2.scheduler import struct_priority, Pending
now = time.time()
# table 模式：只看步数，w 不影响
a = struct_priority(Pending(key="a", s=2, b=1, m=0, w=16, enqueued_at=now))
b = struct_priority(Pending(key="b", s=2, b=1, m=0, w=1024, enqueued_at=now))
print(f"  同一步数、w 差 64 倍: a={a} b={b}")
ok = a == b          # 表格模式只看步数，两者应相同
print(f"  {'PASS（table 忽略 w，符合旧行为）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 2. PRIO_MODE=table + PRIO_WORKLOAD=1：按 w 分档（更早的旧行为）==="
./venv/bin/python - <<'PY'
import os, sys, time
sys.path.insert(0, "${CERES_ROOT}/Kairos")
os.environ["CERES_PRIO_MODE"] = "table"
os.environ["CERES_PRIO_WORKLOAD"] = "1"
from framework.v2.scheduler import struct_priority, Pending
now = time.time()
a = struct_priority(Pending(key="a", s=1, b=1, m=0, w=16, enqueued_at=now))
b = struct_priority(Pending(key="b", s=1, b=1, m=0, w=1024, enqueued_at=now))
print(f"  w=16 -> {a}   w=1024 -> {b}")
ok = a < b
print(f"  {'PASS（按 w 分档，旧行为可复现）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 3. DM_PREDICT=0 + DM_LAT=1：退回旧成本 ==="
./venv/bin/python - <<'PY'
import os, sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")
os.environ["CERES_DM_PREDICT"] = "0"
os.environ["CERES_DM_LAT"] = "1"
# 只验证开关被正确读取（行为测试在 test_dm_lat2.py）
src = open("${CERES_ROOT}/../dispatch/balancer.py", encoding="utf-8").read()
ok = ('CERES_DM_LAT", "0"' in src
      and 'CERES_DM_PREDICT", "1"' in src
      and '_lat_mode' in src)
print(f"  DM_LAT 开关存在: {'是' if 'CERES_DM_LAT' in src else '否'}")
print(f"  PREDICT 默认 1（新机制）: {'是' if 'CERES_DM_PREDICT\", \"1\"' in src else '否'}")
print(f"  {'PASS（旧路径保留，默认走新路径）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 4. DM_WARMUP：仍可显式启用 ==="
./venv/bin/python - <<'PY'
import sys
src = open("${CERES_ROOT}/../dispatch/balancer.py", encoding="utf-8").read()
ok = 'CERES_DM_WARMUP' in src
# 默认值应为 0（探测接管冷启动）
import re
m = re.search(r'CERES_DM_WARMUP",\s*"(\d+)"', src)
dflt = m.group(1) if m else "?"
print(f"  DM_WARMUP 默认 = {dflt}（应为 0）")
ok = ok and dflt == "0"
print(f"  {'PASS（路径保留，默认关闭）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
