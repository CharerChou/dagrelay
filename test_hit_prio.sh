#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
cd ${CERES_ROOT}
${CERES_ROOT}/venv/bin/python - <<'PY'
import os, sys
sys.path.insert(0, "${CERES_ROOT}/Kairos")
from framework.v2.scheduler import struct_priority, Pending

print("=" * 72)
print("SCHED_HIT 与 PRIO_WORKLOAD 的组合行为")
print("=" * 72)
print()

CASES = [
    ("未命中 tiny  w=16",  dict(s=1, b=1, m=0, w=16)),
    ("未命中 short w=32",  dict(s=1, b=1, m=0, w=32)),
    ("未命中 mid   w=64",  dict(s=1, b=1, m=0, w=64)),
    ("未命中 math  w=128", dict(s=1, b=1, m=0, w=128)),
    ("未命中 code  w=192", dict(s=1, b=1, m=0, w=192)),
    ("未命中 wf7   w=1152", dict(s=7, b=1, m=0, w=1152)),
    ("命中   wf7   w=1152", dict(s=7, b=1, m=1, w=1152)),
    ("命中   1步   w=16",   dict(s=1, b=1, m=1, w=16)),
]

for hit, prio in ((0, 0), (1, 0), (0, 1), (1, 1)):
    os.environ["CERES_SCHED_HIT"] = str(hit)
    os.environ["CERES_PRIO_WORKLOAD"] = str(prio)
    label = f"HIT={hit} PRIO={prio}"
    vals = [struct_priority(Pending(key=str(i), **c)) for i, (_, c) in enumerate(CASES)]
    print(f"  {label:<18}: {vals}")

print()
print("=" * 72)
print("关键检查")
print("=" * 72)
os.environ["CERES_SCHED_HIT"] = "1"
os.environ["CERES_PRIO_MODE"] = "multi"
v = [struct_priority(Pending(key=str(i), **c)) for i, (_, c) in enumerate(CASES)]
# 前 6 个是未命中（应 >=2 且随 w 单调），后 2 个是命中（应 ==1）
unhit = v[:6]
hitv = v[6:]
ok1 = all(x >= 2 for x in unhit)
ok2 = all(x == 1 for x in hitv)
ok3 = unhit == sorted(unhit)          # 未命中之间按 w 单调不减
print(f"  未命中全部 >=2 : {'PASS' if ok1 else 'FAIL'}  {unhit}")
print(f"  命中全部 ==1   : {'PASS' if ok2 else 'FAIL'}  {hitv}")
print(f"  未命中随 w 单调 : {'PASS' if ok3 else 'FAIL'}")

os.environ["CERES_SCHED_HIT"] = "0"
os.environ["CERES_PRIO_MODE"] = "multi"
v2 = [struct_priority(Pending(key=str(i), **c)) for i, (_, c) in enumerate(CASES)]
ok4 = v2[0] < v2[1] < v2[2] < v2[3]      # tiny < short < mid < math
print(f"  仅 PRIO 时仍有区分度: {'PASS' if ok4 else 'FAIL'}  {v2}")

sys.exit(0 if (ok1 and ok2 and ok3 and ok4) else 1)
PY
