#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：P6 LTS 全局容量 + 净收益淘汰
set -u
cd ${CERES_ROOT}
FAIL=0
for _v in $(env | grep -oE '^CERES_[A-Z0-9_]+' 2>/dev/null); do unset "$_v"; done

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile Kairos/serving/frontend.py && echo "  PASS"

echo
echo "=== 2. 有全局容量开关 ==="
grep -q 'CERES_LTS_MAX_ENTRIES' Kairos/serving/frontend.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 3. 写入后触发容量检查 ==="
n=$(grep -c '# P6：超限按净收益淘汰' Kairos/serving/frontend.py)
echo "  触发点 $n 处"
[ "$n" -ge 3 ] && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 4. 估值：命中率 × 平均服务时间 ==="
./venv/bin/python - <<'PY'
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
import frontend as fe

# 设置服务时间
for dt in (1.0, 1.0, 1.0, 1.0, 1.0):
    fe._lts_note_service(dt)
avg = fe._lts_avg_service()
print(f"  平均服务时间 = {avg:.3f}s（喂了 5 次 1.0s）")
ok1 = 0.8 < avg <= 1.0

# 高采用率 vs 低采用率
h_good = fe._vh("good")
fe._PLAN_USE[h_good] = 8
fe._PLAN_TRY[h_good] = 10
h_bad = fe._vh("bad")
fe._PLAN_USE[h_bad] = 0
fe._PLAN_TRY[h_bad] = 10

v_good = fe._lts_key_value("good")
v_bad = fe._lts_key_value("bad")
print(f"  高价值条目 value={v_good:.3f}   低价值 value={v_bad:.3f}")
ok2 = v_good > v_bad * 3
print(f"  {'PASS' if (ok1 and ok2) else 'FAIL'}")
sys.exit(0 if (ok1 and ok2) else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 5. 超限按 value 淘汰（不是按新旧）==="
./venv/bin/python - <<'PY'
import os, sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
import frontend as fe

os.environ["CERES_LTS_MAX_ENTRIES"] = "3"
fe._PLAN_CACHE.clear()
fe._WF_CACHE.clear()

# 三个高价值 + 两个低价值
for i in range(3):
    k = f"keep{i}"
    fe._PLAN_CACHE[k] = ["v"]
    fe._PLAN_USE[fe._vh(k)] = 9
    fe._PLAN_TRY[fe._vh(k)] = 10
for i in range(2):
    k = f"drop{i}"
    fe._WF_CACHE[k] = "v"
    fe._PLAN_USE[fe._vh(k)] = 0
    fe._PLAN_TRY[fe._vh(k)] = 10

before = len(fe._PLAN_CACHE) + len(fe._WF_CACHE)
fe._lts_enforce_capacity()
after = len(fe._PLAN_CACHE) + len(fe._WF_CACHE)
print(f"  淘汰前 {before} 条 -> 淘汰后 {after} 条（上限 3）")

kept = set(fe._PLAN_CACHE) | set(fe._WF_CACHE)
ok = (after <= 3
      and all(f"keep{i}" in kept for i in range(3))
      and not any(f"drop{i}" in kept for i in range(2)))
print(f"  保留: {sorted(kept)}")
print(f"  {'PASS（高价值保留、低价值淘汰）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 6. 未超限时不淘汰 ==="
./venv/bin/python - <<'PY'
import os, sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
import frontend as fe

os.environ["CERES_LTS_MAX_ENTRIES"] = "100"
fe._PLAN_CACHE.clear()
fe._WF_CACHE.clear()
for i in range(5):
    fe._PLAN_CACHE[f"k{i}"] = ["v"]
before = len(fe._PLAN_CACHE)
fe._lts_enforce_capacity()
after = len(fe._PLAN_CACHE)
print(f"  {before} -> {after}")
ok = before == after
print(f"  {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
