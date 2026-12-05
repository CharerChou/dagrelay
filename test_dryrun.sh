#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：实验脚本 dry-run（不启动引擎，验证五臂配置）
set -u
cd ${CERES_ROOT}
FAIL=0
export CERES_DRYRUN=1

echo "=== 1. 语法 ==="
bash -n run_all_final.sh && echo "  PASS"

echo
echo "=== 2. dry-run 不启动引擎（无 summary 产出）==="
before=$(ls -d e2e/Fin*_r* 2>/dev/null | wc -l)
REPS=1 bash experiments/run_all_final.sh A > /dev/null 2>&1
after=$(ls -d e2e/Fin*_r* 2>/dev/null | wc -l)
if [ "$before" = "$after" ]; then
  echo "  PASS（未产生新运行目录）"
else
  echo "  FAIL 产生了 $((after-before)) 个运行目录"; FAIL=$((FAIL+1))
fi

echo
echo "=== 3. 四组臂数正确 ==="
check_arms () {
  local ph=$1 want=$2
  local n
  n=$(REPS=1 bash experiments/run_all_final.sh "$ph" 2>&1 | grep -c '\[DRY\]')
  if [ "$n" = "$want" ]; then
    echo "  PASS $ph 组: $n 臂"
  else
    echo "  FAIL $ph 组: $n 臂（应为 $want）"; FAIL=$((FAIL+1))
  fi
}
check_arms A 5
check_arms B 5
check_arms D 4
check_arms E 5
check_arms E2 2
check_arms A2 2
check_arms FACT 4
check_arms E3 2
check_arms E4 3
check_arms E5 3
check_arms A3 2
check_arms REPRO 4
check_arms D4 1

echo
echo "=== 4. D 组跟随 REPS（不再是硬编码 2）==="
n1=$(REPS=1 bash experiments/run_all_final.sh D 2>&1 | grep -c '\[DRY\]')
n3=$(REPS=3 bash experiments/run_all_final.sh D 2>&1 | grep -c '\[DRY\]')
if [ "$n3" = "$((n1*3))" ]; then
  echo "  PASS（REPS=1 -> $n1, REPS=3 -> $n3）"
else
  echo "  FAIL（REPS=1 -> $n1, REPS=3 -> $n3，不成 3 倍）"; FAIL=$((FAIL+1))
fi

echo
echo "=== 5. FULL 与 DYN 只差 WF_PLAN_MODE ==="
./venv/bin/python - <<'PY'
import re, sys
s = open("${CERES_ROOT}/run_all_final.sh", encoding="utf-8").read()

def env_of(name):
    m = re.search(rf'^ENV_{name}="([^"]*(?:\\\n[^"]*)*)"', s, re.M)
    if not m:
        return None
    txt = m.group(1).replace("\\\n", " ")
    return dict(kv.split("=", 1) for kv in txt.split() if "=" in kv)

f, d = env_of("FULL"), env_of("DYN")
diff = {k for k in set(f) | set(d) if f.get(k) != d.get(k)}
ok = diff == {"CERES_WF_PLAN_MODE"}
print(f"  {'PASS' if ok else 'FAIL'}  差异项={sorted(diff)}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
