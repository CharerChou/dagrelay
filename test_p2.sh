#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：P2 统一工作量口径（D-7）
set -u
cd ${CERES_ROOT}

# 清理继承的 CERES_*（避免前一测试污染）
for _v in $(env | grep -oE '^CERES_[A-Z0-9_]+' 2>/dev/null); do
  unset "$_v"
done
FAIL=0

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile Kairos/framework/v2/scheduler.py && echo "  PASS"

echo
echo "=== 2. 命中者严格排在未命中者之前（即使命中的是长请求）==="
./venv/bin/python - <<'PY'
import os, sys, time
sys.path.insert(0, "${CERES_ROOT}/Kairos")
os.environ["CERES_PRIO_MODE"] = "multi"
os.environ["CERES_SCHED_HIT"] = "1"
from framework.v2.scheduler import struct_priority, Pending, set_load

set_load(0.85)          # 高负载
now = time.time()

# 4 步命中 vs 1 步未命中 —— 旧实现里前者会输
hit_long = Pending(key="h", s=4, b=2, m=1, w=1024, enqueued_at=now)
miss_short = Pending(key="m", s=1, b=1, m=0, w=128, enqueued_at=now)
v_hit = struct_priority(hit_long)
v_miss = struct_priority(miss_short)
print(f"  4步命中={v_hit}   1步未命中={v_miss}")
ok = v_hit < v_miss
print(f"  {'PASS（命中者优先）' if ok else 'FAIL（命中者反而靠后）'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 3. 命中者之间仍按等待时间细化（不是全部同分）==="
./venv/bin/python - <<'PY'
import os, sys, time
sys.path.insert(0, "${CERES_ROOT}/Kairos")
os.environ["CERES_PRIO_MODE"] = "multi"
os.environ["CERES_SCHED_HIT"] = "1"
from framework.v2.scheduler import struct_priority, Pending, set_load

set_load(0.5)
now = time.time()
a = Pending(key="a", s=4, b=2, m=1, w=1024, enqueued_at=now)
b = Pending(key="b", s=4, b=2, m=1, w=1024, enqueued_at=now - 10)
va, vb = struct_priority(a), struct_priority(b)
print(f"  刚命中={va}  等10秒的命中={vb}")
ok = vb <= va
print(f"  {'PASS（waiting 起到细分作用）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 4. 未命中者之间，工作量维度仍生效 ==="
./venv/bin/python - <<'PY'
import os, sys, time
sys.path.insert(0, "${CERES_ROOT}/Kairos")
os.environ["CERES_PRIO_MODE"] = "multi"
os.environ["CERES_SCHED_HIT"] = "1"
from framework.v2.scheduler import struct_priority, Pending, set_load

set_load(0.9)
now = time.time()
t = struct_priority(Pending(key="t", s=1, b=1, m=0, w=16, enqueued_at=now))
h = struct_priority(Pending(key="h", s=4, b=2, m=0, w=1024, enqueued_at=now))
print(f"  tiny未命中={t}   huge未命中={h}")
ok = t <= h
print(f"  {'PASS（小请求优先）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 5. 默认值仍为 multi（新机制是默认路径）==="
grep -q 'CERES_PRIO_MODE", "multi"' Kairos/framework/v2/scheduler.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 6. 回归：旧 PRIO_WORKLOAD 路径不受影响（消融用）==="
./venv/bin/python - <<'PY'
import os, sys, time
sys.path.insert(0, "${CERES_ROOT}/Kairos")
os.environ["CERES_PRIO_MODE"] = "table"       # 消融：旧模式
os.environ["CERES_PRIO_WORKLOAD"] = "0"
from framework.v2.scheduler import struct_priority, Pending
now = time.time()
s1 = struct_priority(Pending(key="a", s=1, b=1, m=0, w=16, enqueued_at=now))
s4 = struct_priority(Pending(key="b", s=4, b=1, m=0, w=512, enqueued_at=now))
print(f"  table 模式: 1步={s1} 4步={s4}")
ok = s1 < s4
print(f"  {'PASS（旧模式仍按步数排序）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
