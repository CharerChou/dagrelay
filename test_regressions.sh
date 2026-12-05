#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# P7-B：缺陷回归测试（确认已修的问题不会回来）
set -u
cd ${CERES_ROOT}
FAIL=0
for _v in $(env | grep -oE '^CERES_[A-Z0-9_]+' 2>/dev/null); do unset "$_v"; done

echo "============================================================"
echo "P7-B：缺陷回归测试（已修复的问题不得复现）"
echo "============================================================"

echo
echo "=== R1. SKIP_PLAN 默认关闭（plan 必须执行）==="
./venv/bin/python - <<'PY'
import re, sys
src = open("${CERES_ROOT}/Kairos/serving/frontend.py", encoding="utf-8").read()
m = re.search(r'CERES_WF_SKIP_PLAN",\s*"(\d)"', src)
d = m.group(1) if m else "?"
print(f"  默认值 = {d}（应为 0）")
ok = d == "0"
print(f"  {'PASS（不跳过 plan）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== R2. DM_CHEAP 不再覆盖派发决策 ==="
if grep -v '^\s*#' ../dispatch/balancer.py | grep -q 'primary = min(_fast_free\|primary = min(_slow'; then
  echo "  FAIL 覆盖代码又出现了"; FAIL=$((FAIL+1))
else
  echo "  PASS（覆盖已移除）"
fi

echo
echo "=== R3. admission 默认用探测容量（不再 uniform）==="
./venv/bin/python - <<'PY'
import re, sys
src = open("${CERES_ROOT}/../dispatch/balancer.py", encoding="utf-8").read()
m = re.search(r'CERES_ADMISSION",\s*"(\w+)"', src)
d = m.group(1) if m else "?"
print(f"  默认值 = {d}（应为 capacitated）")
ok = d == "capacitated"
print(f"  {'PASS（探测容量生效）' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== R4. 成本量纲一致（waiting 乘了 service）==="
if grep -q '_waiting_n = float(self.engine_waiting.get(u, 0.0))' ../dispatch/balancer.py; then
  echo "  PASS（排队请求数被乘成秒）"
else
  echo "  FAIL 量纲修正丢失"; FAIL=$((FAIL+1))
fi

echo
echo "=== R5. 单一派发出口存在 ==="
if grep -q 'CERES_DM_SINGLE_EXIT' ../dispatch/balancer.py; then
  echo "  PASS"
else
  echo "  FAIL"; FAIL=$((FAIL+1))
fi

echo
echo "=== R6. ServiceModel 是默认路径（_est 优先调用）==="
if grep -q 'self.service_model.est(u, tok)' ../dispatch/balancer.py; then
  echo "  PASS"
else
  echo "  FAIL"; FAIL=$((FAIL+1))
fi

echo
echo "=== R7. PRIO_MODE 默认 multi（不是 table）==="
./venv/bin/python - <<'PY'
import re, sys
src = open("${CERES_ROOT}/Kairos/framework/v2/scheduler.py", encoding="utf-8").read()
m = re.search(r'CERES_PRIO_MODE",\s*"(\w+)"', src)
d = m.group(1) if m else "?"
print(f"  默认值 = {d}（应为 multi）")
ok = d == "multi"
print(f"  {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== R8. 签名用关键路径（在 sig.py 中生成）==="
if grep -q 's={cp}' Kairos/serving/sig.py; then
  echo "  PASS"
else
  echo "  FAIL"; FAIL=$((FAIL+1))
fi

echo
echo "=== R9. LTS 有全局容量上限 ==="
if grep -q 'CERES_LTS_MAX_ENTRIES' Kairos/serving/frontend.py; then
  echo "  PASS"
else
  echo "  FAIL"; FAIL=$((FAIL+1))
fi

echo
echo "=== R10. b 用层宽（不是 len(ready)）==="
if grep -q 'nbranch = _max_width_remaining' Kairos/serving/frontend.py; then
  echo "  PASS"
else
  echo "  FAIL"; FAIL=$((FAIL+1))
fi

echo
echo "=== R11. 协议检查会告警旧架构覆盖 ==="
if grep -q 'LEGACY_OVERRIDE' protocol_check.py; then
  echo "  PASS"
else
  echo "  FAIL"; FAIL=$((FAIL+1))
fi

echo
echo "=== R12. confidence 被消费（不再闲置）==="
if grep -q 'service_model.confidence' ../dispatch/balancer.py; then
  echo "  PASS"
else
  echo "  FAIL"; FAIL=$((FAIL+1))
fi

echo
echo "=== R13. 基线的两臂关掉了我们的模块（公平性）==="
if grep -q '_BASELINE_OFF' run_all_final.sh 2>/dev/null    && grep -q 'CERES_PLAN_CACHE=0' run_all_final.sh 2>/dev/null; then
  echo "  PASS"
else
  echo "  FAIL（基线可能又享受到我们的缓存）"; FAIL=$((FAIL+1))
fi

echo
echo "=== R14. FULL 臂不再被 PREFER_FAST 覆盖（单一出口）==="
if grep -q 'ENV_FULL=.*PREFER_FAST=1' run_all_final.sh 2>/dev/null; then
  echo "  FAIL（FULL 臂又设了 PREFER_FAST=1，会绕过单一出口）"; FAIL=$((FAIL+1))
else
  echo "  PASS"
fi

echo
echo "=== R15. 实验记录必须含 url（否则无法分析派发）==="
if grep -q '"url": "",' Kairos/serving/frontend.py; then
  echo "  FAIL url 又是硬编码空串"; FAIL=$((FAIL+1))
else
  echo "  PASS"
fi

echo
echo "=== R16. TARGET_TABLE 保留溯源警示 ==="
if [ -f TARGET_TABLE.md ] && grep -q '溯源警告' TARGET_TABLE.md; then
  echo "  PASS"
elif [ ! -f TARGET_TABLE.md ]; then
  echo "  SKIP（本节点无 TARGET_TABLE）"
else
  echo "  FAIL 溯源警示被删除"; FAIL=$((FAIL+1))
fi

echo
echo "=== R17. 记录 sub_agree（DyFlow 裁决步骤的依据）==="
if grep -q '"sub_agree":' Kairos/serving/frontend.py; then
  echo "  PASS"
else
  echo "  FAIL"; FAIL=$((FAIL+1))
fi

echo
echo "=== R18. FULL 与 BASE 结构相同（都用 basic）==="
if grep -A2 '^ENV_FULL=' run_all_final.sh 2>/dev/null | grep -q 'WF_PLAN_MODE=basic'; then
  echo "  PASS"
elif [ ! -f run_all_final.sh ]; then
  echo "  SKIP"
else
  echo "  FAIL FULL 未用 basic（结构混杂回来了）"; FAIL=$((FAIL+1))
fi

echo
echo "=== R19. DYN 臂存在且用 dynamic ==="
if grep -A2 '^ENV_DYN=' run_all_final.sh 2>/dev/null | grep -q 'WF_PLAN_MODE=dynamic'; then
  echo "  PASS"
elif [ ! -f run_all_final.sh ]; then
  echo "  SKIP"
else
  echo "  FAIL DYN 臂缺失"; FAIL=$((FAIL+1))
fi

echo
echo "=== R20. dry-run 支持存在（不启动引擎）==="
if grep -q 'CERES_DRYRUN' run_all_final.sh 2>/dev/null; then
  echo "  PASS"
elif [ ! -f run_all_final.sh ]; then
  echo "  SKIP"
else
  echo "  FAIL"; FAIL=$((FAIL+1))
fi

echo
echo "=== R21. GPU 前置检查存在（避免等 90 分钟）==="
if grep -q 'PREFLIGHT_GPU' run_all_final.sh 2>/dev/null; then
  echo "  PASS"
elif [ ! -f run_all_final.sh ]; then
  echo "  SKIP"
else
  echo "  FAIL"; FAIL=$((FAIL+1))
fi

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
