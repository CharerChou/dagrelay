#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：五臂实验设计（结构混杂已修复）
set -u
cd ${CERES_ROOT}
FAIL=0

echo "=== 1. 语法 ==="
bash -n run_all_final.sh && echo "  PASS"

echo
echo "=== 2. FULL 用 basic（与 BASE 结构相同）==="
if grep -A2 '^ENV_FULL=' run_all_final.sh | grep -q 'WF_PLAN_MODE=basic'; then
  echo "  PASS"
else
  echo "  FAIL FULL 未设 basic"; FAIL=$((FAIL+1))
fi

echo
echo "=== 3. DYN 用 dynamic ==="
if grep -A2 '^ENV_DYN=' run_all_final.sh | grep -q 'WF_PLAN_MODE=dynamic'; then
  echo "  PASS"
else
  echo "  FAIL DYN 未设 dynamic"; FAIL=$((FAIL+1))
fi

echo
echo "=== 4. 四个实验都加了 DYN 臂 ==="
for g in A B D E; do
  n=$(grep -c "\"Fin${g}_dyn_r" run_all_final.sh)
  if [ "$n" -ge 1 ]; then
    echo "  PASS ${g} 组有 DYN"
  else
    echo "  FAIL ${g} 组缺 DYN"; FAIL=$((FAIL+1))
  fi
done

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

full = env_of("FULL")
dyn = env_of("DYN")
if not full or not dyn:
    print("  FAIL 解析失败")
    sys.exit(1)

only_full = {k: v for k, v in full.items() if dyn.get(k) != v}
only_dyn = {k: v for k, v in dyn.items() if full.get(k) != v}
diff = set(only_full) | set(only_dyn)
print(f"  FULL: {len(full)} 个设置   DYN: {len(dyn)} 个设置")
print(f"  差异项: {sorted(diff)}")
ok = diff == {"CERES_WF_PLAN_MODE"}
print(f"  {'PASS（只差 WF_PLAN_MODE）' if ok else 'FAIL（差异不止一处）'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 6. 运行数统计 ==="
./venv/bin/python - <<'PY'
import re
s = open("${CERES_ROOT}/run_all_final.sh", encoding="utf-8").read()
for g in ("A", "B", "D", "E"):
    n = len(re.findall(rf'"Fin{g}_\w+_r\$\{{r\}}"', s))
    print(f"  {g} 组: {n} 个臂")
PY

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
