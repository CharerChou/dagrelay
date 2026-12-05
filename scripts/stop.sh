#!/usr/bin/env bash
# ============================================================================
#  scripts/stop.sh —— 只停**我们自己**的引擎与派发器
#  判归属：端口范围 + 命令行特征；不按用户名（多人共用同一账号）
# ============================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$HERE/../env.sh"

PORTS=""
for i in $(seq 0 $((NENG-1))); do PORTS="$PORTS $((CERES_ENG_BASE+i))"; done
PORTS="$PORTS $CERES_BAL_PORT"

echo "== 停派发器与前端 =="
pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null && echo "   killed preble_balancer"
pkill -9 -f 'dispatch/balancer.py' 2>/dev/null && echo "   killed balancer"
pkill -9 -f 'serving/frontend.py' 2>/dev/null && echo "   killed frontend"

echo "== 停引擎（端口 $PORTS）=="
for p in $PORTS; do
  pids=$(ss -lptnH "sport = :$p" 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u)
  for pid in $pids; do
    [ -n "$pid" ] || continue
    cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null)
    case "$cwd" in
      "$CERES_ROOT"*) kill -9 "$pid" 2>/dev/null && echo "   killed pid=$pid ($cwd)";;
      *) echo "   [protect] pid=$pid cwd=$cwd 不属于本包，跳过";;
    esac
  done
done
echo "== 完成 =="
