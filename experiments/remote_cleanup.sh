#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 只清理 CharerChou 自己的进程：
#   1) 基线（Ceres 适配层）与我们的系统（Kairos/serving）的入口进程
#   2) 任何 cwd 在 ${CERES_ROOT} 下、且命令行像 vLLM/EngineCore 的进程（vLLM 会改写进程名）
#   3) 监听我们端口的进程连同其子进程（EngineCore 由父进程拉起，单杀父会留下占卡的孤儿）
BASE=${CERES_ROOT}
PORTS="8000 8001 8002 8003 8010 8011 8012 8013 8080 8081"

pkill -9 -f "run_backend.py" 2>/dev/null
pkill -9 -f "run_frontend.py" 2>/dev/null
# PROTECT_SLOW_8014 (R33)：8014 是外部慢机，不能被这里清掉。
#
# 原来这行是 `pkill -9 -f "vllm_api_server.py"` —— 无条件杀掉所有 vLLM 入口，
# 包括 8014。而本脚本由 run_trace_reuse.sh 在**每次运行结束时**调用，
# 于是慢机每轮必死：rr 臂只剩 3 台引擎干活（实测 url 分布 8010/8011/8012 各 33%，
# 8014 为 0%），dualmaps 臂则把流量打到已死的 8014（历史 dist[8014=86%]）。
#
# 现在逐个检查命令行：带 --port 8014 的一律放过。
# PROTECT_PORTS_CONFIG（R115）：保护名单改为可配置。
#   原来只硬编码放过 8014，导致"复用外部引擎"的场景下（引擎跑在 8210-8213）
#   每次 cleanup 都把 4 个引擎全杀掉 —— E30 冒烟实测：custom 臂刚跑完，
#   rr 臂就 [abort] engines not ready (0/4)。
#   用法：CERES_PROTECT_PORTS="8210,8211,8212,8213"
_PROTECT="${CERES_PROTECT_PORTS:-8014}"
_protected() {
  local cmd="$1" pp
  for pp in $(echo "$_PROTECT" | tr ',' ' '); do
    case "$cmd" in *"--port $pp "*) return 0 ;; esac
    case "$cmd" in *"--port $pp") return 0 ;; esac
  done
  return 1
}
for _p in $(pgrep -f "vllm_api_server.py" 2>/dev/null); do
  _cmd=$(tr '\0' ' ' < /proc/$_p/cmdline 2>/dev/null)
  if _protected "$_cmd"; then
    :                                        # 受保护（默认 8014，可加 82xx）
  else
    kill -9 "$_p" 2>/dev/null
  fi
done
# PROTECT_SLOW_8014_CHILD (R33)：慢机的 vLLM 子进程也受保护。
#
# `runtime/vllm_api_server.py` 是个 shim：自己监听 8014，再 spawn 一个
# `python -m vllm.entrypoints.openai.api_server --port 9014` 作为真正的推理服务。
# 上一条 pkill 只保护了外层（cmdline 含 --port 8014），而这一行 pkill 会把
# 子进程（cmdline 含 --port 9014）杀掉 → EngineDeadError → 外层跟着退出。
# 实测：只修外层时，cleanup 后 8014 health=000、GPU1 仍占 95 GB（孤儿 EngineCore）。
#
# 现在同样逐个检查：带 --port 9014 的放过。
# 内层推理进程：保护 9014，以及每个受保护端口的"内层端口 = 外 + 1000"
for _p in $(pgrep -f "vllm.entrypoints.openai.api_server" 2>/dev/null); do
  _cmd=$(tr '\0' ' ' < /proc/$_p/cmdline 2>/dev/null)
  _keep=0
  for pp in $(echo "$_PROTECT" | tr ',' ' '); do
    _inner="90${pp#8}"                      # 8210 -> 9010 不行；改为下面的通用做法
    case "$pp" in
      8014) _inner=9014 ;;
      *) _inner=$((pp + 1000)) ;;
    esac
    case "$_cmd" in *"--port $_inner"*) _keep=1 ;; esac
    case "$_cmd" in *"--port $_inner "*) _keep=1 ;; esac
  done
  case "$_cmd" in *"--port 9014"*) _keep=1 ;; esac
  if [ "$_keep" = "1" ]; then :; else kill -9 "$_p" 2>/dev/null; fi
done
pkill -9 -f "runtime/engine.py" 2>/dev/null
pkill -9 -f "dispatch/balancer.py" 2>/dev/null
pkill -9 -f "dispatch/orchestrator.py" 2>/dev/null
pkill -9 -f "serving/frontend.py" 2>/dev/null

kill_tree () {
  for c in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$c"; done
  kill -9 "$1" 2>/dev/null
}

# 扫一遍：cwd 在我们的目录下 + 命令行像 vLLM/EngineCore 的
for p in $(pgrep -f "EngineCore|vllm|multiprocessing.spawn" 2>/dev/null); do
  cwd=$(readlink /proc/$p/cwd 2>/dev/null)
  # PROTECT_SLOW_8014_SCAN (R33)：先按"是不是慢机"排除。
  #
  # 这个循环按 pgrep "vllm" + cwd 判断归属，会把慢机的**外层 api_server** 也匹配到
  # （它名字里有 vllm，但不占 GPU，所以下面按 GPU 判定的那步查不到 UUID，
  #  _gidx 为空 → 不等于 1 → 被 kill_tree 连同子进程一起杀掉）。
  # 实测：修了前两处 pkill 后，8014 仍然每轮死。
  #
  # 因此在进入 cwd 判定前，先看命令行是否属于慢机（外层 --port 8014 / 子进程 --port 9014）。
  _cmd0=$(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null)
  # PROTECT_PORTS_SCAN（R115）：**第三个**清场点是这个按 "EngineCore|vllm|multiprocessing.spawn"
  # 扫全机 + 按 cwd 判定归属的循环。我们的引擎 cwd 正是 ${CERES_ROOT}，
  # 因此无论前两处怎么保护，都会被这里 kill_tree 杀掉。
  # 这一处不改，"复用外部引擎"永远不可能成立（实测：设了 CERES_PROTECT_PORTS 仍 0/4）。
  if _protected "$_cmd0"; then
    echo "SKIP proc $p (protected by CERES_PROTECT_PORTS=$_PROTECT)"
    continue
  fi
  _keep_inner=0
  for _pp in $(echo "$_PROTECT" | tr ',' ' '); do
    case "$_pp" in
      8014) _in=9014 ;;
      *) _in=$((_pp + 1000)) ;;
    esac
    case "$_cmd0" in *"--port $_in"*) _keep_inner=1 ;; esac
  done
  if [ "$_keep_inner" = "1" ]; then
    echo "SKIP proc $p (inner port of a protected engine)"
    continue
  fi
  case "$_cmd0" in
    *--port\ 8014*|*--port\ 9014*)
      echo "SKIP proc $p (slow engine by cmdline)"
      continue
      ;;
  esac
  case "$cwd" in
    ${CERES_ROOT}*)
      # PROTECT_SLOW_8014：跳过物理落在 GPU 1 上的进程（慢机 8014 独占 GPU 1）。
      # 不用命令行判断——EngineCore 的 cmdline 是 `VLLM::EngineCore`，不含端口。
      _gidx=""
      _uuid=$(nvidia-smi --query-compute-apps=pid,gpu_uuid --format=csv,noheader 2>/dev/null \
              | awk -F', *' -v q="$p" '$1==q{print $2; exit}')
      if [ -n "${_uuid:-}" ]; then
        _gidx=$(nvidia-smi --query-gpu=uuid,index --format=csv,noheader 2>/dev/null \
                | awk -F', *' -v u="$_uuid" '$1==u{print $2; exit}')
      fi
      if [ "${_gidx:-}" = "1" ]; then
        echo "SKIP proc $p (gpu 1, slow engine)"
      else
        kill_tree "$p"; echo "killed proc $p ($cwd)"
      fi
      ;;
  esac
done

for port in $PORTS; do
  pid=$(ss -ltnp 2>/dev/null | grep ":$port " | grep -o "pid=[0-9]*" | head -1 | cut -d= -f2)
  if [ -n "$pid" ]; then
    cwd=$(readlink /proc/$pid/cwd 2>/dev/null)
    case "$cwd" in
      ${CERES_ROOT}*) kill_tree "$pid"; echo "killed port $port pid $pid ($cwd)";;
      *) echo "SKIP port $port pid $pid ($cwd) - not ours";;
    esac
  fi
done

sleep 2
echo "--- remaining listeners ---"
ss -ltnp 2>/dev/null | grep -E ":($(echo $PORTS | tr ' ' '|')) " || echo "none"
echo "--- remaining our procs ---"
pgrep -af "run_backend|run_frontend|vllm_api_server|serving/engine|serving/balancer|serving/orchestrator" | grep -v pgrep || echo "none"
echo "--- gpu ---"
nvidia-smi --query-gpu=index,memory.used --format=csv,noheader
