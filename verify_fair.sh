#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 验证四条臂的公平性：基线与我们的实现的差异必须只来自"应改的部分"
cd ${CERES_ROOT}
set -a
_BASELINE_OFF="CERES_PLAN_CACHE=0 CERES_WF_CACHE=0 CERES_LTS_MAX_ENTRIES=0 CERES_WF_PLAN_MODE=basic CERES_WF_PLAN_INJECT=0 CERES_PRIO_MODE=table CERES_DM_PREDICT=0 CERES_DM_CHEAP=0 CERES_PREFER_FAST=0"
ENV_PARROT="${_BASELINE_OFF} CERES_ADMISSION=capacitated CERES_SCHED=fcfs CERES_SIG_MODE=uniform DISPATCH=rr"
ENV_AYO="${_BASELINE_OFF} CERES_ADMISSION=capacitated CERES_SCHED=srpt CERES_SIG_MODE=struct DISPATCH=rr"
ENV_BASE="CERES_ADMISSION=capacitated CERES_SCHED=srpt CERES_SIG_MODE=struct DISPATCH=dualmaps CERES_PRIO_MODE=table CERES_PRIO_WORKLOAD=1 CERES_DM_PREDICT=0 CERES_DM_LAT=1 CERES_DM_CHEAP=1 CERES_PREFER_FAST=1 CERES_PLAN_CACHE=0 CERES_WF_CACHE=0 CERES_LTS_MAX_ENTRIES=0 CERES_WF_PLAN_MODE=basic CERES_WF_PLAN_INJECT=0"
ENV_FULL="CERES_ADMISSION=capacitated CERES_SCHED=srpt CERES_SIG_MODE=struct DISPATCH=dualmaps"
set +a

printf "%-8s %-14s %-14s %-12s\n" "臂" "调度" "派发" "我们的模块"
printf "%-8s %-14s %-14s %-12s\n" "--------" "--------------" "--------------" "------------"

for arm in PARROT AYO BASE FULL; do
  eval "envs=\$ENV_$arm"
  sched=$(echo "$envs" | grep -oE 'CERES_SCHED=[a-z]+' | cut -d= -f2)
  disp=$(echo "$envs" | grep -oE 'DISPATCH=[a-z]+' | cut -d= -f2)
  if echo "$envs" | grep -q 'CERES_PLAN_CACHE=0'; then mods="关闭"; else mods="开启"; fi
  printf "%-8s %-14s %-14s %-12s\n" "$arm" "${sched:-?}" "${disp:-?}" "$mods"
done

echo
echo "============================================================"
echo "逐臂协议检查"
echo "============================================================"
for arm in PARROT AYO BASE FULL; do
  eval "envs=\$ENV_$arm"
  echo "--- $arm ---"
  ( export $envs 2>/dev/null
    ./venv/bin/python protocol_check.py 2>&1 | grep -E '模块开关|旧架构' | sed 's/^/  /'
  )
done
