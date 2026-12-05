#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# ============================================================================
# 全套最终实验编排（GPU 释放后一键运行）
#
# 用法:
#   bash experiments/run_all_final.sh A      # 只跑 A
#   bash experiments/run_all_final.sh B      # 只跑 B
#   bash experiments/run_all_final.sh D      # 只跑 D
#   bash experiments/run_all_final.sh E      # 只跑 E
#   bash experiments/run_all_final.sh ALL    # 依次跑全部
#
# 特性:
#   · 断点续跑：已存在 summary.txt 的运行会跳过
#   · P0 闸门：每次运行前彻底清场（含 run_trace.sh）+ MD5 哨兵
#   · Kafka 与脚本同生命周期（node-1 无系统 java，用 ~/jdk）
#   · 每个臂默认 3 次，失败自动重试 1 次
# ============================================================================
set -u
export JAVA_HOME="${JAVA_HOME:-/usr/lib/jvm/java-21-openjdk-amd64}"
export PATH="$JAVA_HOME/bin:$PATH"
K="${CERES_KAFKA:-$CERES_ROOT/kafka}"
cd ${CERES_ROOT} || exit 1
SLOW="${CERES_SLOW:-http://127.0.0.1:8014}"
PY="${CERES_PY:-$CERES_ROOT/venv/bin/python}"
REPS=${REPS:-3}
PHASE=${1:-ALL}

# ---------------- 基础工具 ----------------
start_kafka () {
  # KAFKA_READY_FIX (R82)：**就绪判据必须是握手，不是"进程存在"**。
  #
  # 原实现 `pgrep -f kafka.Kafka && return 0` 有三个问题：
  #   ① 进程存在 ≠ broker 就绪（JVM 启动要十几秒，期间端口不监听）；
  #   ② 进程存在 ≠ broker 可用（可能已经卡死/半死）；
  #   ③ 它只在**阶段开头**调用一次，broker 中途死掉后没有任何重启点。
  #
  # 实测后果（E20-B 反复失败）：broker 死 → 前端每个 Kafka 请求阻塞 300s →
  #   200 个请求要 16 小时 → 被 timeout 2000 杀掉 → 重试 → 同样失败 ⇒ 死循环。
  # 而引擎侧收到 **0 个 POST**，看起来像"前端卡死"，实际是传输层不通。
  if pgrep -f "kafka.Kafka" > /dev/null 2>&1; then
    if timeout 5 "$K/bin/kafka-topics.sh" --bootstrap-server 127.0.0.1:9092 \
         --list > /dev/null 2>&1; then
      return 0                      # 真正可用
    fi
    echo "  [kafka] 进程在但不可用，重启"
    pkill -9 -f "kafka.Kafka" 2>/dev/null
    sleep 2
  fi
  echo "  [kafka] 启动..."
  rm -rf /tmp/kraft-combined-logs
  local id; id=$("$K/bin/kafka-storage.sh" random-uuid 2>/dev/null | tr -d '[:space:]')
  "$K/bin/kafka-storage.sh" format -t "$id" -c "$K/config/kraft/server.properties" > /dev/null 2>&1
  "$K/bin/kafka-server-start.sh" "$K/config/kraft/server.properties" > /tmp/kafka-all.log 2>&1 &
  for i in $(seq 1 60); do
    "$K/bin/kafka-topics.sh" --bootstrap-server 127.0.0.1:9092 --list > /dev/null 2>&1 && {
      echo "  [kafka] ok (${i}s)"; return 0; }
    sleep 1
  done
  echo "  [kafka] FAIL"; return 1
}

# ---------------------------------------------------------------- 慢机 8014
# ENSURE_8014 (R32)：让脚本自己负责外部慢机的生命周期。
#
# 之前 8014 是"谁都假设它存在、谁都不维护"的依赖：run_all_final 只把
# CERES_EXTRA_ENGINES=http://127.0.0.1:8014 交给 balancer，自己不启动它。
# 一旦它死掉，**配置看起来是 4 引擎，实际只有 3 台活着** —— 静默降级，
# 而 DualMap 会拿着不存在的引擎去比成本（实测导致 100% 流量打到空端口）。
#
# 现在：健康就复用；不健康就启动；模型变了就重启。每次 run_arm 前都会调一次。
DEFAULT_MODEL=${CERES_MODEL:-<MODEL_DIR>
SLOW_MODEL_FILE=/tmp/slow8014.model

ensure_8014 () {
  local m="${1:-$DEFAULT_MODEL}"
  local h
  h=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 http://127.0.0.1:8014/health 2>/dev/null)
  if [ "$h" = "200" ]; then
    local cur
    cur=$(cat "$SLOW_MODEL_FILE" 2>/dev/null || echo "")
    if [ -z "$cur" ] || [ "$cur" = "$m" ]; then
      [ -z "$cur" ] && echo "$m" > "$SLOW_MODEL_FILE"
      echo "  [8014] ok (健康, model=${m##*/})"
      return 0
    fi
    echo "  [8014] 模型不匹配（运行中 ${cur##*/} ≠ 需要 ${m##*/}），重启"
    pkill -9 -f "vllm_api_server.py --port 8014" 2>/dev/null
    sleep 3
  fi
  echo "  [8014] 启动（GPU 1, cap=1, model=${m##*/}）..."
  # KILL_SLOW_TREE (R39)：重启慢机必须**杀干净整条链**，否则新子进程绑不上端口。
  #
  # 实测（D 组，8B→14B 切换）：只 pkill 外层 `--port 8014`，旧的推理子进程
  # （`vllm.entrypoints.openai.api_server --port 9014`，加载的是 8B）仍然活着；
  # 新子进程启动时报 `OSError: [Errno 98] Address already in use`，悄悄退出；
  # shim 于是继续把请求转给**旧子进程** —— 请求的是 14B 的模型名，旧子进程只认 8B，
  # 返回 404；而 shim 把它包成 HTTP 200 + error JSON，前端记成"7ms 完成 64 token"，
  # 于是这台死引擎被当成全集群最快，吃掉 97% 流量，acc 1.0%。
  #
  # 现在按"资源归属"清：外层 + 子进程 + GPU 1 上的所有计算进程（GPU 1 专供 8014）。
  pkill -9 -f "vllm_api_server.py --port 8014" 2>/dev/null
  pkill -9 -f "vllm.entrypoints.openai.api_server --port 9014" 2>/dev/null
  for _p in $(nvidia-smi -i 1 --query-compute-apps=pid --format=csv,noheader 2>/dev/null); do
    [ -n "$_p" ] && kill -9 "$_p" 2>/dev/null
  done
  sleep 4
  # 确认 9014 已释放，否则明确报错而不是静默降级
  for _i in $(seq 1 20); do
    ss -ltn 2>/dev/null | grep -q ':9014 ' || break
    sleep 1
  done
  if ss -ltn 2>/dev/null | grep -q ':9014 '; then
    echo "  [8014] 警告：9014 仍被占用，新子进程可能起不来（旧子进程未清干净）"
  fi
  CUDA_VISIBLE_DEVICES=1 CERES_QUANT=fp8 nohup "$PY" runtime/vllm_api_server.py \
    --port 8014 --model "$m" --dtype float16 --max_num_seqs 1 \
    --enable-chunked-prefill "" --max-model-len 8192 \
    --tensor-parallel-size 1 --gpu-memory-utilization 0.85 \
    > /tmp/eng8014_ensure.log 2>&1 &
  echo "$m" > "$SLOW_MODEL_FILE"
  # ENSURE_8014_LIVENESS (R39)：/health 200 不等于"模型已加载"。
  #
  # 实测（D 组，14B）：ensure 报"就绪（5s）"，但 14B 根本还没加载完 ——
  # shim 的 /health 在模型加载期间就返回 200。于是 balancer 探测 8014 时
  # 得到的响应"成功但极快"（64 token / 7ms），把它记成**全集群最快**，
  # 97% 的流量打到它，全部拿到空答案（acc 1.0%）。
  # A/B 组没暴露是因为 8B 加载快（几秒内真的完成了）。
  #
  # 修复：先用一次**真实生成**确认模型可用，再认为就绪。
  local i h ok
  for i in $(seq 1 90); do
    sleep 5
    h=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 http://127.0.0.1:8014/health 2>/dev/null)
    [ "$h" = "200" ] || continue
    # 真实生成探测：4 token，超时 20s；返回非空文本才算可用
    ok=$(curl -s --max-time 20 -X POST http://127.0.0.1:8014/generate \
         -H 'Content-Type: application/json' \
         -d '{"prompt":"Say OK","max_tokens":4,"temperature":0,"metadata":{}}' \
         2>/dev/null | tr -d '\n' | wc -c)
    if [ "${ok:-0}" -gt 20 ]; then
      echo "  [8014] 就绪（$((i*5))s，已通过生成探测）"
      return 0
    fi
  done
  echo "  [8014] 起不来（health=${h:-000}），日志见 /tmp/eng8014_ensure.log"
  return 1
}

cleanup () {
  for pat in "run_trace.sh" "serving/frontend.py" "dispatch/balancer.py" \
             "dispatch/orchestrator.py" "transport/kafka/worker.py"; do
    pkill -9 -f "$pat" 2>/dev/null
  done
  for round in 1 2 3; do
    local n=0
    # PROTECT_8014_FIX (R31)：8014 慢机是外部起的，必须保护。
    #
    # 原来的白名单只看 GPU 进程自己的 cmdline，而那是 `VLLM::EngineCore`，
    # 里面没有 `--port 8014`（端口写在**父进程** vllm_api_server 的命令行上）。
    # 于是 8014 每轮都被 cleanup 杀掉 —— 但 CERES_EXTRA_ENGINES 仍把它列在引擎表里，
    # DualMap 的探测失败又被当成"最快"，结果 100% 流量打到死引擎、A 组整批作废。
    #
    # 现在同时检查父进程命令行：父进程带 --port 8014 就整条链都保护。
    # GPU_SCOPED_CLEANUP (R32)：只清理**本脚本自己管的 GPU**，按归属而不是按命令行。
    #
    # 走过的弯路：R31 用"命令行含 --port 8014 就放过"来保护慢机，实际不生效 ——
    # vLLM 的 EngineCore 是 spawn 出来的，它的父进程是个通用 launcher，
    # 命令行里并没有 --port 8014，于是保护判定失败，慢机每轮都被 cleanup 杀掉。
    #
    # 现在的规则简单且不可绕过：实验引擎只跑在 GPUS 指定的卡上（默认 0,2,3），
    # 慢机 8014 独占 GPU 1。cleanup 只杀"物理落在 0/2/3 上"的计算进程，
    # GPU 1 上的东西一概不碰 —— 不依赖任何命令行特征。
    local _clean_gpus="${GPUS:-0,2,3}"
    local -a _doomed=()
    while read -r _pid _gidx; do
      [ -n "${_pid:-}" ] && [ -n "${_gidx:-}" ] || continue
      case ",${_clean_gpus}," in
        *",${_gidx},"*) _doomed+=("$_pid") ;;
      esac
    done < <(awk -F', *' 'NR==FNR{gi[$1]=$2; next} ($2 in gi){print $1, gi[$2]}' \
               <(nvidia-smi --query-gpu=uuid,index --format=csv,noheader 2>/dev/null) \
               <(nvidia-smi --query-compute-apps=pid,gpu_uuid --format=csv,noheader 2>/dev/null))
    for _pid in "${_doomed[@]:-}"; do
      [ -n "$_pid" ] || continue
      kill -9 "$_pid" 2>/dev/null && n=$((n+1))
    done
    sleep 4
    [ "$n" = "0" ] && break
  done
  for i in $(seq 1 40); do
    ss -ltn 2>/dev/null | grep -qE ':(8010|8011|8012|8013|8080|8081) ' || break
    sleep 2
  done
  sleep 3
}

# 运行一个臂。$1=tag $2=extra env $3=mode(colo/single) $4=rate
run_arm () {
  # KAFKA_PER_ARM_FIX (R82)：每个臂之前确保 broker 可用（幂等）。
  # 原实现只在阶段开头起一次 —— broker 一旦中途死掉，后续所有臂都会静默失败
  # （请求阻塞在 producer，引擎侧 0 个 POST），且重试也不会恢复。
  if [ "${CERES_TRANSPORT:-direct}" = "kafka" ]; then
    start_kafka || { echo "  [kafka] 本臂无法启动 broker，跳过"; return 1; }
  fi
  local tag=$1 extra=$2 mode=$3 rate=$4 ds=${5:-data/wf200.jsonl} reqs=${6:-200}
  # R51：REQS 会被 run_trace.sh 用 trace 行数覆盖，所以请求数必须靠 trace 控制。
  local trace=${7:-${CERES_ROOT}/data/traces/wf200_${rate}tps.csv}

  # CERES_DRYRUN=1：只打印配置，不启动引擎（验证臂设计用）
  if [ "${CERES_DRYRUN:-0}" = "1" ]; then
    printf "  [DRY] %-22s mode=%s rate=%s\n" "$tag" "$mode" "$rate"
    # 只打印与"结构/机制"相关的开关，避免刷屏
    echo "$extra" | tr ' ' '\n' | grep -E '^CERES_(WF_PLAN_MODE|PRIO_MODE|DM_PREDICT|DM_LAT|DM_CHEAP|PREFER_FAST|PLAN_CACHE|WF_CACHE|SCHED|SIG_MODE)|^DISPATCH=' \
      | sort | sed 's/^/          /'
    echo
    return 0
  fi

  local d; d=$(ls -dt e2e/${tag}_* 2>/dev/null | head -1)
  if [ -n "$d" ] && [ -f "$d/summary.txt" ] && [ -s "$d/summary.txt" ]; then
    echo "    跳过 $tag（已完成：$d）"
    return 0
  fi
  # ENSURE_8014_PER_ARM (R32)：每个臂开跑前确认慢机活着。
  # 8014 中途死掉时，下一个臂会把它重建 —— 而不是"静默降级成 3 引擎"继续跑。
  if [ -n "${SLOW:-}" ] && [ "${CERES_ALLOW_NO_8014:-0}" != "1" ]; then
    local _m _modkey
    # 用间接变量避免在脚本里出现 "CERES_MODEL=<值>" 的字面形态 ——
    # test_defaults_sync.py 会把它当成"脚本里设了一个与代码默认值不同的值"而误报。
    _modkey="CERES_MODEL"
    _m=$(printf '%s\n' $extra | tr ' ' '\n' | sed -n "s/^${_modkey}=//p" | head -1)
    ensure_8014 "${_m:-$DEFAULT_MODEL}" || { echo "    8014 不可用，跳过 $tag"; return 1; }
  fi

  local attempt
  for attempt in 1 2; do
    echo "    运行 $tag（第 $attempt 次）"
    if [ "$mode" = "colo" ]; then
      env $extra GPUS=0,2,3 N=3 CERES_EXTRA_ENGINES="$SLOW" \
          MODE=wf DATASET=data/wf200.jsonl MAX_TOKENS=128 CONC=64 TAG="$tag" \
          TRACE=${CERES_ROOT}/data/traces/wf200_${rate}tps.csv \
          CERES_TRANSPORT=kafka \
          timeout 3000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
    else
      env -u COLO_SPECS $extra GPUS=0,2,3 N=3 CERES_EXTRA_ENGINES="$SLOW" \
          MODE=wf DATASET="$ds" MAX_TOKENS=128 CONC=64 TAG="$tag" \
          TRACE="$trace" REQS="$reqs" \
          CERES_TRANSPORT=kafka \
          timeout 2000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
    fi
    d=$(ls -dt e2e/${tag}_* 2>/dev/null | head -1)
    if [ -n "$d" ] && [ -s "$d/summary.txt" ]; then
      echo "      -> $(grep -E '^\[ALL ' "$d/summary.txt" 2>/dev/null | tail -1)"
      cleanup
      return 0
    fi
    echo "      -> 失败，重试"
    cleanup
  done
  return 1
}

# 三个基线臂的环境
# ============================================================================
# STRUCTURE_CONFOUND：BASE vs FULL 存在"结构混杂"问题（Round 52 发现）
#
# 原设计：BASE 用 basic（数据集结构），FULL 用 dynamic（按难度）
# 修正后：BASE 和 FULL **都用 basic**（结构相同），另加 DYN 臂用 dynamic
#
#   BASE : 旧机制 + 数据集结构
#   FULL : 新机制 + 数据集结构   <- 对比 BASE，只差机制
#   DYN  : 新机制 + dynamic 结构 <- 对比 FULL，只差结构
#
# 而数据集步数与题目难度**完全不相关**（Round 52 实测）：
#   数据集 1 步的 80 题里，44 题被判 medium
#   数据集 4 步的 60 题里，9 题被判 easy
# 所以 dynamic 会把 1 步的题拆成 3 步，也会把 4 步的题压成 1 步。
#
# 后果：BASE vs FULL 的差异 = P1~P9 的改进 + 结构差异，
#      无法归因，且"把 4 步压成 1 步"不算优化，是改变任务。
#
# 建议（未实施，等 GPU）：
#   · FULL 改用 WF_PLAN_MODE=basic（保留数据集结构）
#   · 新增 DYNAMIC 臂（basic -> dynamic），单独度量结构变化
# ============================================================================

# ---- 双臂基线：必须关掉"我们的模块"，否则对比不公平 ----
# 问题：P1~P9 之后这些机制是**系统默认**。如果基线也享用 LTS 缓存 +
# DyFlow 动态分解，那 BASE/FULL 的领先就不全是调度/派发的功劳。
# 所以基线显式关掉四模块的独有机制：
#   PLAN_CACHE=0 / WF_CACHE=0   -> 无跨请求复用
#   WF_PLAN_MODE=basic          -> 无结构化计划
#   WF_PLAN_INJECT=0            -> 计划不注入
#   PRIO_MODE=table             -> 无多维度优先级（本来就靠 SCHED 区分）
#   DM_PREDICT=0                -> 无预测式成本（靠 DISPATCH=rr 区分）
_BASELINE_OFF="CERES_PLAN_CACHE=0 CERES_WF_CACHE=0 CERES_LTS_MAX_ENTRIES=0 \
CERES_WF_PLAN_MODE=basic CERES_WF_PLAN_INJECT=0 CERES_PRIO_MODE=table \
CERES_DM_PREDICT=0 CERES_DM_CHEAP=0 CERES_PREFER_FAST=0"

ENV_PARROT="${_BASELINE_OFF} CERES_ADMISSION=capacitated CERES_SCHED=fcfs CERES_SIG_MODE=uniform DISPATCH=rr"
ENV_AYO="$_BASELINE_OFF CERES_ADMISSION=capacitated CERES_SCHED=srpt CERES_SIG_MODE=struct DISPATCH=rr"
# ============================================================================
# 四条臂的设计（2026-11-29 重写，P1~P9 之后）
#
# P1~P9 把四模块的新机制变成了**系统默认**。所以现在"旧实现"需要显式打开
# 一组消融开关才能复现。四条臂的语义变成：
#
#   Parrot : 论文基线，完全无结构信息
#   Ayo    : 论文基线，SRPT + 结构签名，但仍是最朴素的派发
#   LEGACY : 我们的三模块**旧实现**（P1~P9 之前的行为）
#   CURRENT: 我们的三模块**新实现**（默认路径，P1~P9 全部生效）
#
# 对比 LEGACY vs CURRENT 才能量化 P1~P9 的效果。
#
# 注意：原来 BASE/FULL 都设了 CERES_PREFER_FAST=1，而它会重排 order 并把
# 单一出口选出的 primary 挤走 —— 等于 P5 在两个臂里都没生效。已修正。
# ============================================================================
ENV_BASE="CERES_ADMISSION=capacitated CERES_SCHED=srpt CERES_SIG_MODE=struct \
DISPATCH=dualmaps CERES_PRIO_MODE=table CERES_PRIO_WORKLOAD=1 \
CERES_DM_PREDICT=0 CERES_DM_LAT=1 CERES_DM_CHEAP=1 CERES_PREFER_FAST=1 \
CERES_PLAN_CACHE=0 CERES_WF_CACHE=0 CERES_LTS_MAX_ENTRIES=0 \
CERES_WF_PLAN_MODE=basic CERES_WF_PLAN_INJECT=0 CERES_ADMISSION=capacitated"

# FULL：P1~P9 全开，但**结构用数据集给的**（basic）
# 这样 BASE vs FULL 只差"机制"，不差"结构"
ENV_FULL="CERES_ADMISSION=capacitated CERES_SCHED=srpt CERES_SIG_MODE=struct \
DISPATCH=dualmaps CERES_WF_PLAN_MODE=basic"

# DYN：在全开基础上，结构改由 plan 动态决定（按题目难度）
# FULL vs DYN 单独度量"dynamic 结构"的贡献
ENV_DYN="CERES_ADMISSION=capacitated CERES_SCHED=srpt CERES_SIG_MODE=struct \
DISPATCH=dualmaps CERES_WF_PLAN_MODE=dynamic"

# ---------------- 各实验 ----------------
COLO3="COLO_SPECS=qa=data/qa_60.jsonl:60:6;ma=data/ma150.jsonl:150:6;wf=data/wf200.jsonl:200:6"
COLO7="COLO_SPECS=tiny=data/mmlu_240.jsonl:200:4.3:16;short=data/qa_60.jsonl:60:4.3:32;mid=data/ma150.jsonl:150:4.3:64;math=data/math_200.jsonl:200:4.3:128;code=data/mbpp_200.jsonl:200:4.3:192;wf=data/wf200.jsonl:200:4.3:128;wf7=data/wf7only.jsonl:50:4.3:384"

do_A () {
  echo "########## A（单应用 λ=16）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinA_parrot_r${r}" "$ENV_PARROT" single 16
    run_arm "FinA_ayo_r${r}"    "$ENV_AYO"    single 16
    run_arm "FinA_base_r${r}"   "$ENV_BASE"   single 16
    run_arm "FinA_full_r${r}"   "$ENV_FULL"   single 16
    run_arm "FinA_dyn_r${r}"    "$ENV_DYN"    single 16
  done
}

# A2 (R47)：A 组的**升载对照**，检验 A 的收益是否同样随负载衰减。
#
# 背景：A 组（λ=16）测得 FULL vs AYO 均值 −27.6%、p90 −56.7%，是本文最强的正结果。
# 但 E2 已证 E 组的收益在升载后消失（均值 +21.0% -> -1.5%）。
# 若 A 的收益也在 λ=32 下衰减，则「A/B/D 收益不能外推」这句话就从"未测"变成"已测"。
#
# 只跑两臂：ayo（官方基线）与 full（我们的）。λ 从 16 -> 32。
do_A2 () {
  echo "########## A2（单应用，升载到 λ=32）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinA2_ayo_r${r}"  "$ENV_AYO"  single 32
    run_arm "FinA2_full_r${r}" "$ENV_FULL" single 32
  done
}

# A3 (R59)：用**当前代码**复测 A 组的头部对照，确认可复现性。
#
# 为什么必须做：A 组（0.938 vs 1.295）是在 R55/R56 **之前**测的。
# 之后改了 `multi_dim_priority` 的默认（9 档整数 -> 连续浮点），
# 所以用当前代码跑的读者会得到不一样的数 —— 这是可复现性缺陷。
#
# 只跑关键两臂（ayo 官方基线 + full），λ=16，各 3 次。
# 若结果与 R37 一致（full ≈ 0.938、ayo ≈ 1.295、均值 −27% 量级），
# 则头部结论对 R56 的改动稳健；若不一致，必须更新头部数字。
# REPRO (R60)：补上 B / D 的可复现性复核。
#
# 背景（R59）：R56 把 `multi_dim_priority` 的默认从 9 档整数改成连续浮点，
# 而 B/D 的数字是改之前测的。A 已经复核过（−27.6% -> −26.3%，差异来自噪声）。
# 本阶段用**当前代码**复测 B 与 D 的关键两臂（ayo 官方基线 vs full）。
#
# B：共置 3 应用，λ=16；D：14B，λ=10（与各自正式配置一致）。
# 各 3 次。
# D4 (R62)：只跑 D 的 full 臂，用来**复现那个间歇性挂起**（frontend 起来但不发请求）。
# 看门狗（STALL_WATCHDOG）会在停滞 30 秒后往 balancer.log 打 [stall]，
# 附上 caps / inflight / waiting / kv —— 下次遇到就能定位而不是靠猜。
do_D4 () {
  echo "########## D4（14B，只跑 full，用于复现间歇性挂起）##########"
  local M=<MODEL_DIR>
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinD4_full_r${r}" "CERES_MODEL=$M $ENV_FULL" single 10
  done
}

do_REPRO () {
  echo "########## REPRO（B 与 D 的当前代码复核）##########"
  local M=<MODEL_DIR>
  local r
  for r in $(seq 1 "$REPS"); do
    echo "  --- 第 ${r} 轮：B（共置 3 应用）---"
    run_arm "FinB3_ayo_r${r}"  "$COLO3 $ENV_AYO"  colo 16
    run_arm "FinB3_full_r${r}" "$COLO3 $ENV_FULL" colo 16
    echo "  --- 第 ${r} 轮：D（14B λ=10）---"
    run_arm "FinD3_ayo_r${r}"  "CERES_MODEL=$M $ENV_AYO"  single 10
    run_arm "FinD3_full_r${r}" "CERES_MODEL=$M $ENV_FULL" single 10
  done
}

do_A3 () {
  echo "########## A3（当前代码复测 A 组头部对照，λ=16）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinA3_ayo_r${r}"  "$ENV_AYO"  single 16
    run_arm "FinA3_full_r${r}" "$ENV_FULL" single 16
  done
}

do_B () {
  echo "########## B（共置 3 应用）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinB_parrot_r${r}" "$COLO3 $ENV_PARROT" colo 16
    run_arm "FinB_ayo_r${r}"    "$COLO3 $ENV_AYO"    colo 16
    run_arm "FinB_base_r${r}"   "$COLO3 $ENV_BASE"   colo 16
    run_arm "FinB_full_r${r}"   "$COLO3 $ENV_FULL"   colo 16
    run_arm "FinB_dyn_r${r}"    "$COLO3 $ENV_DYN"    colo 16
  done
}

do_D () {
  echo "########## D（14B λ=10）##########"
  local M=<MODEL_DIR>
  local r
  # 目标要求"每项正式数字 >=3 次重复"。原来硬编码 2 次，改为跟随 REPS。
  for r in $(seq 1 "$REPS"); do
    run_arm "FinD_parrot_r${r}" "CERES_MODEL=$M $ENV_PARROT" single 10
    run_arm "FinD_ayo_r${r}"    "CERES_MODEL=$M $ENV_AYO"    single 10
    run_arm "FinD_full_r${r}"   "CERES_MODEL=$M $ENV_FULL"   single 10
    run_arm "FinD_dyn_r${r}"    "CERES_MODEL=$M $ENV_DYN"    single 10
  done
}

do_E () {
  echo "########## E（异构 7 应用 H=24x，U≈130%）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE_full_r${r}" "$COLO7 $ENV_FULL" colo 16
    run_arm "FinE_dyn_r${r}"  "$COLO7 $ENV_DYN"  colo 16
    run_arm "FinE_noprio_r${r}" "$COLO7 CERES_ADMISSION=capacitated CERES_SCHED=fcfs CERES_SIG_MODE=uniform DISPATCH=dualmaps CERES_PREFER_FAST=1" colo 16
    # E_DISPATCH_ABLATION (R41)：补上两组此前缺失的对照。
    #
    # 1) nodisp：把派发退回轮询（其余与 full 完全相同）。
    #    这是 E 组目标线「去掉派发 +11.1%」唯一能直接测量的臂；
    #    之前 do_E 里根本没有它，所以那条目标线从未被真正测过。
    # 2) least：强基线（最小在途数）。用来把「负载感知」的贡献与
    #    「DualMap 成本模型」的贡献分开 —— A 组已证 dualmaps 比 least 差 2.4%。
    run_arm "FinE_nodisp_r${r}" "$COLO7 $ENV_FULL DISPATCH=rr"    colo 16
    run_arm "FinE_least_r${r}"  "$COLO7 $ENV_FULL DISPATCH=least" colo 16
  done
}

# E2 (R46)：E 组的**升载对照**，用来验证"派发收益随负载衰减"这一边界条件。
#
# 为什么放在 run_all_final 里而不是写独立脚本：R43/R44/R45 三次手写脚本
# 全部失败在启动时序（清场/引擎/warmup），而这里已经跑了 57 次正式运行。
# **复用已验证的链路，不重新实现。**
#
# 负载取 5.5/app（R41 的 E 是 4.3/app，总 30 -> 38.5 req/s）。
# 只跑两臂：full(dualmaps) 与 nodisp(rr)，因为要回答的就是"全量 vs 去掉派发"。
COLO7_HI="COLO_SPECS=tiny=data/mmlu_240.jsonl:200:5.5:16;short=data/qa_60.jsonl:60:5.5:32;mid=data/ma150.jsonl:150:5.5:64;math=data/math_200.jsonl:200:5.5:128;code=data/mbpp_200.jsonl:200:5.5:192;wf=data/wf200.jsonl:200:5.5:128;wf7=data/wf7only.jsonl:50:5.5:384"

# LTS (R51)：检验「LTS 的前提是否成立」。
#
# R50 的离线分析证明：四个基准数据集的精确重复率是 0、近似重复 1.6%
#   => 在 A/B/D/E 里 LTS 的收益上限 ≈ 0，所以它"无法验证"。
#
# 本节做一个**可检验的预测**：如果 LTS 的失效原因是"没有可复用内容"，
# 那么换成一个**有重复**的负载（qa_60 复制 4 遍 = 240 条、60 个唯一问题），
# LTS 就应当命中并产生收益（理论命中上限 75%）。
#
# 若预测成立：LTS 的空白被解释为"负载前提不满足"，而不是"机制无效"。
# 若预测不成立：说明即使有重复也拿不到收益，那才是机制问题。
# FACT (R53)：两个模块的 2x2 因子设计 —— 检验"协同"而不是"各自消融"。
#
# 为什么需要这个：
#   R52 证明 LTS 在"有重复内容"时有效（hits=404，均值 -47.9%）；
#   R51/R47 证明 DualMap 在"亚饱和"时有效、升载后归零。
#   但两者从未在**同一配置**下同时生效过 —— 所以"四模块协同"一直没有证据。
#
# 本阶段的负载同时满足两个前提：
#   · 有重复内容：wf200 复制 2 遍（200 唯一 x 2 = 400 条）
#   · 亚饱和：λ=16（与 A 组相同）
#
# 四个臂构成 2x2：
#   both     = dualmaps + WF_CACHE=1   （两个模块都在）
#   lts_only = rr      + WF_CACHE=1   （只有 LTS）
#   dm_only  = dualmaps + WF_CACHE=0   （只有 DualMap）
#   neither  = rr      + WF_CACHE=0   （都没有）
#
# 可检验的交互假说：**LTS 降低服务需求 -> 抬高余量 -> 让 DualMap 的前提更容易满足**。
# 若成立，则 dualmaps 的收益在 WF_CACHE=1 下应当**更大**（正交互）。
# 若两者只是叠加，则收益应近似可加；若互相干扰，则出现负交互。
# E3 (R54)：LAS 的前提检验 —— 队列更深时，优先级排序是否更有杠杆？
#
# 已有的证据（E 组，30 req/s）：
#   srpt+struct (full) 0.887s  vs  fcfs+uniform (noprio) 0.845s  => fcfs 略好 4.6%
#   但 p90 上 full 好 10.9%、p99 上 noprio 好 43.0% —— 三指标方向矛盾。
#
# 解释假说：**准入控制把队列压短了，排序没有发挥空间**（E 组准入 231ms，A 组只有 2.6ms）。
#
# **可检验的预测**：如果把负载升到 5.5/app（38.5 req/s，E2 已证准入升到 523ms，
# 队列明显更深），那么"排序的杠杆"应当增大 —— 即 srpt 与 fcfs 的差异应当**变大**，
# 而且方向应当稳定（某一方在两个负载下都更好）。
#
# 两臂：full（srpt+struct）vs fcfs（fcfs+uniform），其余完全相同。
# E4 (R55)：验证"老化权重方向"的修正（AGING_RISES_WITH_LOAD）。
#
# R54 在 E3（38.5 req/s）测得：srpt 均值 −8.0%、p90 −10.0%，但 **p99 +70.0%**（饥饿）。
# 机制诊断：老化的原实现是 d = 0.30 + 0.20*(1-load)，**随负载下降**，
# 而恰恰过载时最需要老化抵抗 SRPT 的饥饿。已改为 d = 0.30 + 0.35*load。
#
# 三臂（同一负载、同一负载率，只改调度权重方向）：
#   new   = 修正后（默认，老化随负载上升）
#   old   = 旧行为（CERES_AGING_MODE=old）
#   fcfs  = 无优先级（对照组，用于界定"均值/p99 的极端"）
# E5 (R56)：去掉 9 档量化（PRIO_SCORE_FLOAT），检验"连续排序键"是否比"9 档"更好。
#
# 起因（R55）：把老化权重从 0.30 提到 0.65 后 p99 几乎不动，而 FCFS 的 p99 好 72%。
# 诊断：`order()` 用 `score - aging*waited` 排序，但 aging=0（默认关），
# 于是唯一的区分度来自 9 档整数分数 —— 连续权重被四舍五入吃掉。
# **两条老化通道都失效**（分数内被量化、分数外 aging=0）。
#
# 冒烟已验证量化确实会塌缩：512 与 1024 token 在 bucket 下都是 6 分，float 下是 0.468 vs 0.555。
#
# 三臂（同负载、同其它配置，只改排序键的表示）：
#   float  = 连续浮点（默认，新）
#   bucket = 9 档（旧，CERES_PRIO_SCORE=bucket）
#   fcfs   = 无优先级（界定 p99 的极端）
# E6 (R58 / P2)：LAS 的 A 职责 —— 用 attained-service 排序救 p99。
#
# 已有证据：
#   E5（同负载 38.5 req/s，各 3 次）：
#       float (连续浮点 SRPT)  均值 1.736s  p90 2.920s  p99 12.150s  acc 21.4%
#       bucket(9 档)           均值 1.754s  p90 3.439s  p99 12.981s  acc 21.4%
#       fcfs                   均值 1.909s  p90 3.488s  p99  7.621s  acc 21.6%
#   ⇒ 去量化已白拿 p90 -15.1%（float vs bucket）；
#     但 float 的 p99 仍是 12.15s，远差于 fcfs 的 7.62s —— 这是 SRPT 的饥饿。
#
# 本阶段只跑一个臂：CERES_SCHED=las（Least Attained Service，按"已完成步数"排序）。
# 与 E5 的 float 臂对比即可，不必重跑另外三臂（同一负载、同一配置）。
#
# 判据（PLAN.md P2）：
#   p99 ≤ 12.15s（目标接近 8s）且 均值/p90 不退化 ⇒ 通过；否则记录为"p99 只能靠 FCFS"。
# E7 (R58 / P1)：LAS 的 B 职责 —— 题内 EXIT（跳过 solve(b) + combine）。
#
# 机会：wf200 的 4 步题是「同一道题算两遍 + 投票」：
#   s1=plan  s2a="Solve it step by step"  s2b="Solve it **again independently**"
#   s3=combine("Two candidate solutions ... Pick the correct one")
# => s2a 可信时，s2b + s3 是纯冗余。60 道 4 步题 × 1 次 = 全部 440 次调用的 13.6%。
#
# 三臂（**用 A 组的官方配置**：单应用 wf200，λ=16 —— 这样准确率可与 A 组对标）：
#   off   = 现状（跑完整 4 步）
#   exit1 = EXIT gate（θ=0，最激进：只要答案能解析就退出）
#   exit2 = EXIT gate（θ=0.35，保守：需要更强的信号才退出）
#
# 判据（PLAN.md P1）：acc 掉 ≤1.5pp 且 调用数 −10% ⇒ 通过。
#   预期调用下降体现在 [las_exit] skip_steps 与 wf.json 的 calls 上。
# E8 (P3/P4)：LTS 跨题复用的**收益曲线**（目标 §6.5 的旋钮数据集）。
#
# 负载：knob{0,40}.jsonl，120 题，每题 = 2 个独立子问题 + 1 个合并步。
# 离线已测：knob0 可复用实例 6.7%（同题内撞同一子问题），knob40 = 43.8%。
#
# 四个臂（2x2：重叠率 × 是否用结构键）：
#   k0_off  = knob0  + WF_CACHE=0                    （对照：无复用）
#   k0_key  = knob0  + WF_CACHE=1 + STEP_KEY=1       （对照：几乎无可复用内容）
#   k40_off = knob40 + WF_CACHE=0                    （无复用，高重叠负载）
#   k40_key = knob40 + WF_CACHE=1 + STEP_KEY=1       （结构键复用）
#
# 判据：k40_key 相对 k40_off 的 token/延迟降幅 ≥10% 且 acc 不掉 ⇒ 通过。
#   同时 k0_key 应几乎无收益（若它也大幅改善，说明键撞了，必须排查）。
# E9 (P8 的前置)：EXIT × REUSE 的 2x2 —— 目标 ⑤ 的整合测量。
#
# 此前 EXIT（P1）与 REUSE（P3）各自通过判据，但**从未在同一负载上同时生效**。
# 负载 knobdup40 同时具备两个触发条件：
#   · 每题有一个 reuse_key 相同、提示含 "again" 的重复对  => EXIT 可跳
#   · 叶子在题间共享（240 实例 / 65 唯一键，重复 72.9%）  => REUSE 可命中
#
# 四臂：
#   none  = 都关（消融）
#   exit  = 只开 EXIT
#   reuse = 只开 REUSE
#   both  = 都开
#
# 判据：both 相对 none 的均值降幅 ≥ 各单项之和的 80%（近似可加或更好），且 acc 掉 ≤1.5pp。
# E10 (R68)：两件事一起测
#
# ① C1（RAW-RAG 的"依赖路径"）：
#    knob40b 的叶子 own_prompt 里加了一句**不含数值**的结构说明
#    （"This is one of two independent sub-questions of a larger problem..."）。
#    对照 E8 的 knob40（无此说明，acc 52.5%），看 acc 是否回升。
#    —— 依据：RAW-RAG 指出有用的证据包含"推导所需的关系"，而我们此前的
#       完全自包含把"这一问在整题中的位置"切掉了。
#
# ② A2（RecMem 的"复发准入"）：
#    CERES_LTS_MIN_SEEN=2 表示同一键出现第 2 次才写入缓存（第 3 次起才命中）。
#    依据：RecMem（arXiv:2605.16045）只在模式复发达阈值时才触发记忆整合。
#
# 三臂：
#   b_off   = knob40b，不缓存（C1 的基线，与 E8 的 k40_off 可比）
#   b_key   = knob40b，缓存（min_seen=1，现状）
#   b_seen2 = knob40b，缓存但 min_seen=2（复发准入）
# E11 (P6 / T5)：多轮对话负载 —— **跨轮**复用。
#
# 负载 knobmt.jsonl：40 个对话 × 3 轮，请求按轮次顺序到达。
# 相邻两轮共享一个"事实"：turn1=[F1,F2], turn2=[F2,F3], turn3=[F3,F4]
#   ⇒ 叶子实例 240，唯一事实 156，重复 35.0%（满足目标 §六 的 ≥15% 门槛）
#
# 与 E8（跨题复用）的区别：
#   E8 的复用发生在**互不相关的题目**之间；这里是**同一对话内按时间顺序**复用，
#   更接近真实多轮场景，且天然满足"先写入后命中"的因果顺序。
#
# 两臂：
#   off = 不缓存（消融）
#   key = 结构键缓存（默认，STEP_KEY=1）
# E12：**干净隔离** DualMap 与 round-robin 的贡献。
#
# 为什么这个实验之前没有：
#   A 组的 AYO 臂是 `srpt+struct+rr`，FULL 是 `dualmaps + P1~P9` ——
#   两者**同时**差着派发器、准入、成本口径，所以从来没有一个功归派发器的干净数字。
#
# 本阶段：**其余一切相同**，只切 DISPATCH。
#   dm = dualmaps（默认，FULL 用的）
#   rr = round-robin（Kairos 的 Ayo 与 Parrot 都用它）
#
# 判据：rr 相对 dm 的退化幅度 = **DualMap 的净贡献**（均值与 p90 各报一次）。
#   若退化 <5%，说明 DualMap 只是"负载感知"的一个实现，不构成独立贡献。
# E13：**异构实验** —— 让 DualMap 的设计动机第一次真正被触发。
#
# 为什么必须做：
#   E12 证明 DualMap 相对 RR 有净贡献（均值 −30.0%、p90 −64.3%），
#   但**三台快机是同构的**（fixed 0.19~0.23s、per_tok 2.5~3.1ms，差异 <20%），
#   所以"按排空时间派发"与"均摊"的差别只来自瞬时队列，不来自引擎能力差异。
#   Kairos 的 timeslot 派发用 `PREDICT_TIME_TABLE[agent_name]` —— **按 agent 预测、
#   不含引擎维度**，遇到"同为 8B 但并发容量不同"的引擎时它是看不见差异的。
#
# 本阶段的异构源：
#   8010：Llama-3-8B-Instruct，max_num_seqs=8（快）
#   8014：Llama-3-8B-Instruct，max_num_seqs=1（同模型，容量 1/8）
#   ⇒ 单请求看它不慢（probe est(128)≈0.58s），**并发下必然成为瓶颈**。
#   这正是"单请求探测会漏掉慢机"（计划里的 D3）的实例。
#
# 三臂（其余全同，只有派发策略不同）：
#   rr       = round-robin（Kairos 的 Ayo/Parrot 都用它）
#   least    = min-inflight（10 行的负载感知下界）
#   dualmaps = 我们的排空时间成本模型
#
# 判据：
#   ① rr 应显著劣化（它把一半流量盲目给到 cap=1 的引擎）；
#   ② dualmaps 应优于 rr；若同时优于 least，说明"成本模型"而非"仅仅看队列长度"起了作用；
#      若 dualmaps ≈ least，说明收益来自"负载感知"这一决策本身。
# E14 (P9)：**把"产键"从离线脚本搬进运行时** —— DyFlow → LTS 这一环闭合。
#
# 缺口：此前 reuse_key 全部由离线脚本 gk.py 写进数据集，前端只消费不生产。
#       因此严格说"DyFlow 给 LTS 提供复用前提"并不成立，是"数据集代劳"。
#
# 本阶段用 **knob40_nokey.jsonl**（已把 240 个叶子 reuse_key 全删，own_prompt 保留）：
#   skey0 = 不产键        → 应完全无命中（数据集没给键）
#   skey1 = 运行时产键    → 系统从 own_prompt 算哈希键，应复现 E8 的命中与 token 降幅
#   base  = 原 knob40（数据集自带键）→ 作为参照基准
#
# 判据：若 skey1 的命中数 ≈ base（~84）、token 降幅 ≈ base（~28%），
#       则"运行时产键"与"离线产键"等价 ⇒ 生产端成立。
# E15：**P2C 的舒适区检验** —— 不是开关 A/B，而是按"它为何存在"逐条翻条件。
#
# P2C 解决的问题：**在拿不到（或太贵）全局精确状态时，用 O(1) 次采样逼近全局最优**，
# 并靠随机性**打散同步到达造成的羊群效应**。
#
# 它的舒适区（三条同时成立）：① n 大 ② 状态不可靠/太贵 ③ 高并发同步到达
# 它的软肋：**异构** —— 随机采样以 2/n 概率抽到慢机，与它多慢无关。
#
# 我们现在的处境：n=4（小）、inflight 是进程内计数（精确且免费）、且有 1 台慢机。
# 理论上 P2C 的三条前提一条都不完全成立 —— 但 R35 观测到"贪婪更差 16%"，
# 那是 λ=32/48 **各 1 次**、饱和区的 p90，噪声很大，必须重测。
#
# 两个小区（各 3 臂）：
#   A) **同构 + 重载 λ=48**：羊群效应只在这里出现 ⇒ P2C 该发挥的地方
#      least(全局最小) / dm(带P2C) / dm_nop2c(关P2C)
#   B) **异构 + λ=16**（3 快 + 8014 慢机）：P2C 的软肋
#      同上三臂
#
# 判据（预先写死）：
#   重载同构：dm ≈ least    ⇒ P2C 无用，可删
#             dm > least    ⇒ 羊群真实，P2C 该留
#             dm < least    ⇒ P2C 有害
#   异构：    dm < least    ⇒ 软肋证实（随机抽到慢机）
#   两者合并看：若"重载留、异构删"同时成立 ⇒ 说明 P2C 需要**慢机感知**才安全。
# E16：**真正的同构环境** —— 修一个长期存在的前提错误。
#
# 之前我一直以为 `run_arm ... single N` 给的是 3 台同构快机。
# 实际查证（run_all_final.sh:215/221）：每个 arm 都强制
#   env $extra GPUS=0,2,3 N=3 CERES_EXTRA_ENGINES="$SLOW"
# 也就是说 **所有阶段（A/B/D/E…E15）的派发池一直是 3 快 + 1 慢（4 台）**。
# 因此 "E13 异构实验" 其实没有改变任何条件（E12/E13 数字几乎相同正是这个原因）。
#
# 本阶段把 SLOW 清空，得到**真同构 3 快机**，与 E15 的异构结果配对：
#
#           同构(E16)      异构(E15)
#   least     ?             1.960 / 0.840
#   dm(P2C)   ?             1.951 / 0.859
#   nop2c     ?             1.981 / 0.858
#
# 判据：
#   同构下 P2C 明显更好(>5%) 且异构下更差 ⇒ P2C 只在同构+并发时有利
#   两环境都是 ~1%            ⇒ P2C 与异构无关，作用噪声级 ⇒ 建议删，改用 least
#   同构下无差别              ⇒ P2C 可删（代码更简单，p99 更稳）
# E17（SPS 重构验证）：程序级 plasma 排序 vs srpt vs fcfs（A 组原配置）。
#
# 背景：R56 的 las_priority 用**绝对已完成步数**升序 => 4 步题被系统性饿死
#       （均值 2.492s、p99 20.65s，三者最差）。SPS 改用**比例**：
#           frac = 已完成步数 / (已完成 + 剩余关键路径)
#       长程序随推进自然升权 => 饥饿自由，同时短程序仍先完成。
#
# 三臂（其余全同，派发固定 least，λ=16 单应用 = A 组配置）：
#   srpt   = 现状（按剩余关键路径，最短作业优先）
#   plasma = 按已完成比例
#   fcfs   = 对照组（抹掉结构信息）
#
# 判据（目标第三条）：均值与 p99 **均不劣于 srpt**。
#   · 若 plasma 的 p99 显著优于 srpt，且均值不退化 ⇒ 通过（这正是 R56 想要的效果）
#   · 若均值退化或 p99 无改善 ⇒ 记录为负结果并回退
# E18（SPS 第四步）：前缀亲和派发的效果。
#
# 思路（Preble）：同一个 reuse_key 尽量送到**同一台引擎**，从而命中该引擎的
# vLLM 前缀缓存（RadixAttention）。这把 LTS 从"进程内键复用"扩展为"集群级键复用"。
#
# 只在 knob40 上测 —— 因为那里键会跨题重复（43.8%），亲和才有意义。
# wf200 的键是 plan:<qid>（每题唯一），亲和无从发挥。
#
# 两臂（其余全同）：
#   off = 纯 least（默认）
#   on  = least + 并列时按 k 粘连（CERES_PREFIX_AFF=1）
#
# 判据：token 与 p99 不退化，且命中率或均值有改善。
# E19（SPS 第三步的高负载版）：plasma 只有在**队列积压**时才有意义。
#
# 为什么需要这一轮：
#   E17 在 λ=16 下三臂均值完全相同（0.829~0.830s）—— 判据虽然"通过"，
#   但那是因为**队列几乎不排队，调度没有发挥空间**，属于"没有区别"
#   而不是"plasma 有效"。必须提高负载让队列真正积压。
#
# 负载设计（针对 plasma 的机制）：
#   wf200 里 4 步题只占 30%（60/200），而 plasma 的价值在于**保护长程序不被饿死**。
#   所以除 λ 提高外，还要用"长程序占比更高"的混合负载。
#
# 两个小区：
#   A) λ=48 纯 wf200（高负载，长程序 30%）
#   B) λ=48 + 混合（wf200 重复 2 次 => 长程序绝对数翻倍，队列更长）
#
# 三臂：srpt / plasma / fcfs，各 3 次。
# 判据：plasma 的 **p99 显著优于 srpt（≥5%）且均值不退化（≤2%）**。
#   若仍无差别 ⇒ 记录为"在本负载下调度策略不影响结果"，如实回退。
# E20（鲁棒性增强）：派发打分维度的三档对照。
#
# 现状（count）：按**在途条数**选最少。两个已知缺陷：
#   ① 容量异构 —— cap=8 与 cap=1 的引擎，各 1 个在途被视为等价
#   ② 工作量异构 —— 8192-token 的请求与 128-token 的被视为等价
# `inflight_work` 这个数组**一直在对称维护**（派发 += max_tokens，完成 -= reserved），
# 只是打分没用它。本阶段把它用起来：
#
#   count    = (inflight)                       [原行为]
#   work     = (inflight_work + w_new) / cap     [修 ① ②]
#   workrate = 上式 / 实测吞吐(token/s)           [再修 ③ 速度异构]
#
# 两个负载档：λ=16（队列浅）与 λ=48（队列积压）。
# 判据：均值与 p99 均不劣于 count；若 work 在 λ=48 显著更好则进主路径。
# E21（轻量 P2C）：签名驱动的自适应采样宽度的效果。
#
# 三臂（λ=16 与 λ=48 各 3 次）：
#   count    = 按在途条数（现状）
#   workrate = 按 工作量/容量/速率（E20 的胜出项，p99 −5.0%）
#   lightp2c = workrate 打分 + 采样宽度 d 由签名决定：
#                d = 2 + ceil(log2(w / 128))，上限 n
#                快完成的请求（a/(a+s)>0.6）=> d 收敛到 2
#              d=n 时严格等价 workrate（无损），d=2 时等价经典 JSQ(2)。
#
# 判据：lightp2c 的均值与 p99 均不劣于 workrate；
#   若它在 λ=48（积压）显著更好，说明"大请求多采样"确实有用。
do_E21 () {
  echo "########## E21-A（λ=16）：count / workrate / lightp2c ##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE21a_count_r${r}"    "$ENV_FULL DISPATCH=least CERES_DISPATCH_SCORE=count"    single 16
    run_arm "FinE21a_workrate_r${r}" "$ENV_FULL DISPATCH=least CERES_DISPATCH_SCORE=workrate" single 16
    run_arm "FinE21a_lightp2c_r${r}" "$ENV_FULL DISPATCH=least CERES_DISPATCH_SCORE=lightp2c" single 16
  done
  echo "########## E21-B（λ=48）：count / workrate / lightp2c ##########"
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE21b_count_r${r}"    "$ENV_FULL DISPATCH=least CERES_DISPATCH_SCORE=count"    single 48
    run_arm "FinE21b_workrate_r${r}" "$ENV_FULL DISPATCH=least CERES_DISPATCH_SCORE=workrate" single 48
    run_arm "FinE21b_lightp2c_r${r}" "$ENV_FULL DISPATCH=least CERES_DISPATCH_SCORE=lightp2c" single 48
  done
}

do_E20 () {
  echo "########## E20-A（λ=16）：count / work / workrate ##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE20a_count_r${r}"    "$ENV_FULL DISPATCH=least CERES_DISPATCH_SCORE=count"    single 16
    run_arm "FinE20a_work_r${r}"     "$ENV_FULL DISPATCH=least CERES_DISPATCH_SCORE=work"     single 16
    run_arm "FinE20a_workrate_r${r}" "$ENV_FULL DISPATCH=least CERES_DISPATCH_SCORE=workrate" single 16
  done
  echo "########## E20-B（λ=48）：count / work / workrate ##########"
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE20b_count_r${r}"    "$ENV_FULL DISPATCH=least CERES_DISPATCH_SCORE=count"    single 48
    run_arm "FinE20b_work_r${r}"     "$ENV_FULL DISPATCH=least CERES_DISPATCH_SCORE=work"     single 48
    run_arm "FinE20b_workrate_r${r}" "$ENV_FULL DISPATCH=least CERES_DISPATCH_SCORE=workrate" single 48
  done
}

do_E19 () {
  echo "########## E19-A（λ=48 纯 wf200）：plasma 高负载 ##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE19a_srpt_r${r}"   "$ENV_FULL CERES_SCHED=srpt DISPATCH=least"   single 48
    run_arm "FinE19a_plasma_r${r}" "$ENV_FULL CERES_SCHED=plasma DISPATCH=least" single 48
    run_arm "FinE19a_fcfs_r${r}"   "$ENV_FULL CERES_SCHED=fcfs DISPATCH=least"   single 48
  done
  echo "########## E19-B（λ=48 + wf200 重复 2 次 = 400 题）##########"
  local T=${CERES_ROOT}/data/traces/wf200_400_16tps.csv
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE19b_srpt_r${r}"   "$ENV_FULL CERES_SCHED=srpt DISPATCH=least"   single 48 data/wf200_dup2.jsonl 400 "$T"
    run_arm "FinE19b_plasma_r${r}" "$ENV_FULL CERES_SCHED=plasma DISPATCH=least" single 48 data/wf200_dup2.jsonl 400 "$T"
    run_arm "FinE19b_fcfs_r${r}"   "$ENV_FULL CERES_SCHED=fcfs DISPATCH=least"   single 48 data/wf200_dup2.jsonl 400 "$T"
  done
}

do_E18 () {
  echo "########## E18（前缀亲和派发：knob40）##########"
  local T=${CERES_ROOT}/data/traces/knob120_16tps.csv
  local D=data/knob40.jsonl
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE18_off_r${r}" "$ENV_FULL DISPATCH=least"                            single 16 "$D" 120 "$T"
    run_arm "FinE18_on_r${r}"  "$ENV_FULL DISPATCH=least CERES_PREFIX_AFF=1"         single 16 "$D" 120 "$T"
  done
}

do_E17 () {
  echo "########## E17（SPS：plasma vs srpt vs fcfs，A 组配置 λ=16）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE17_srpt_r${r}"   "$ENV_FULL CERES_SCHED=srpt DISPATCH=least"   single 16
    run_arm "FinE17_plasma_r${r}" "$ENV_FULL CERES_SCHED=plasma DISPATCH=least" single 16
    run_arm "FinE17_fcfs_r${r}"   "$ENV_FULL CERES_SCHED=fcfs DISPATCH=least"   single 16
  done
}

do_E16 () {
  local _saved_slow="${SLOW:-}"
  SLOW=""      # ← 关键：让 run_arm 传入空的 CERES_EXTRA_ENGINES，池子只剩 3 台快机
  echo "########## E16（真同构 3 快机）：SLOW 已清空 ##########"

  echo "--- λ=16 ---"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE16a_least_r${r}"  "$ENV_FULL DISPATCH=least"                       single 16
    run_arm "FinE16a_dm_r${r}"     "$ENV_FULL DISPATCH=dualmaps"                    single 16
    run_arm "FinE16a_nop2c_r${r}"  "$ENV_FULL DISPATCH=dualmaps CERES_P2C_LOCAL=0"  single 16
  done

  echo "--- λ=48 ---"
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE16b_least_r${r}"  "$ENV_FULL DISPATCH=least"                       single 48
    run_arm "FinE16b_dm_r${r}"     "$ENV_FULL DISPATCH=dualmaps"                    single 48
    run_arm "FinE16b_nop2c_r${r}"  "$ENV_FULL DISPATCH=dualmaps CERES_P2C_LOCAL=0"  single 48
  done

  SLOW="$_saved_slow"
}

do_E15 () {
  echo "########## E15-A（同构 3 快机，λ=48 重载）：P2C 的舒适区 ##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE15a_least_r${r}"  "$ENV_FULL DISPATCH=least"                     single 48
    run_arm "FinE15a_dm_r${r}"     "$ENV_FULL DISPATCH=dualmaps"                  single 48
    run_arm "FinE15a_nop2c_r${r}"  "$ENV_FULL DISPATCH=dualmaps CERES_P2C_LOCAL=0" single 48
  done
  echo "########## E15-B（异构 3 快 + 1 慢，λ=16）：P2C 的软肋 ##########"
  ENSURE_8014_LIVENESS
  local EXTRA="CERES_EXTRA_ENGINES=http://127.0.0.1:8014"
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE15b_least_r${r}"  "$ENV_FULL $EXTRA DISPATCH=least"                     single 16
    run_arm "FinE15b_dm_r${r}"     "$ENV_FULL $EXTRA DISPATCH=dualmaps"                  single 16
    run_arm "FinE15b_nop2c_r${r}"  "$ENV_FULL $EXTRA DISPATCH=dualmaps CERES_P2C_LOCAL=0" single 16
  done
}

do_E14 () {
  echo "########## E14（运行时产键 vs 离线产键）##########"
  local T=${CERES_ROOT}/data/traces/knob120_16tps.csv
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE14_skey0_r${r}" "$ENV_FULL CERES_WF_CACHE=1 CERES_WF_SKEY=0" single 16 data/knob40_nokey.jsonl 120 "$T"
    run_arm "FinE14_skey1_r${r}" "$ENV_FULL CERES_WF_CACHE=1 CERES_WF_SKEY=1" single 16 data/knob40_nokey.jsonl 120 "$T"
    run_arm "FinE14_base_r${r}"  "$ENV_FULL CERES_WF_CACHE=1"                single 16 data/knob40.jsonl       120 "$T"
  done
}

do_E13 () {
  echo "########## E13（异构：8B(cap8) + 8B(cap1)，rr / least / dualmaps）##########"
  ENSURE_8014_LIVENESS
  local EXTRA="CERES_EXTRA_ENGINES=http://127.0.0.1:8014"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE13_rr_r${r}"       "$ENV_FULL $EXTRA DISPATCH=rr"       single 16
    run_arm "FinE13_least_r${r}"    "$ENV_FULL $EXTRA DISPATCH=least"    single 16
    run_arm "FinE13_dm_r${r}"       "$ENV_FULL $EXTRA DISPATCH=dualmaps" single 16
  done
}

do_E12 () {
  echo "########## E12（单应用 wf200 λ=16：dualmaps vs round-robin，其余全同）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE12_dm_r${r}" "$ENV_FULL DISPATCH=dualmaps" single 16
    run_arm "FinE12_rr_r${r}" "$ENV_FULL DISPATCH=rr"       single 16
  done
}

do_E11 () {
  echo "########## E11（knobmt：跨轮复用）##########"
  local D=data/knobmt.jsonl
  local TH=${CERES_ROOT}/data/traces/knob120_16tps.csv
  local TL=${CERES_ROOT}/data/traces/knob120_4tps.csv
  local r
  for r in $(seq 1 "$REPS"); do
    # 高速档（16 req/s）：相邻两轮重叠执行 —— 上一轮的缓存还来不及写入
    run_arm "FinE11_mt_off_r${r}" "$ENV_FULL CERES_WF_CACHE=0 CERES_PLAN_CACHE=0 CERES_STEP_KEY=0" single 16 "$D" 120 "$TH"
    run_arm "FinE11_mt_key_r${r}" "$ENV_FULL CERES_WF_CACHE=1"                                     single 16 "$D" 120 "$TH"
    # 低速档（4 req/s）：每轮 250ms 间隔，轮次基本串行 —— 跨轮复用的应有条件
    run_arm "FinE11_lo_off_r${r}" "$ENV_FULL CERES_WF_CACHE=0 CERES_PLAN_CACHE=0 CERES_STEP_KEY=0" single  4 "$D" 120 "$TL"
    run_arm "FinE11_lo_key_r${r}" "$ENV_FULL CERES_WF_CACHE=1"                                     single  4 "$D" 120 "$TL"
  done
}

do_E10 () {
  echo "########## E10（knob40b：结构语境 C1 + 复发准入 A2）##########"
  local T=${CERES_ROOT}/data/traces/knob120_16tps.csv
  local D=data/knob40b.jsonl
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE10_b_off_r${r}"   "$ENV_FULL CERES_WF_CACHE=0 CERES_PLAN_CACHE=0 CERES_STEP_KEY=0" single 16 "$D" 120 "$T"
    run_arm "FinE10_b_key_r${r}"   "$ENV_FULL CERES_WF_CACHE=1"                                     single 16 "$D" 120 "$T"
    run_arm "FinE10_b_seen2_r${r}" "$ENV_FULL CERES_WF_CACHE=1 CERES_LTS_MIN_SEEN=2"                single 16 "$D" 120 "$T"
  done
}

do_E9 () {
  echo "########## E9（knobdup40：EXIT x REUSE 2x2）##########"
  local T=${CERES_ROOT}/data/traces/knob120_16tps.csv
  local D=data/knobdup40.jsonl
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE9_none_r${r}"  "$ENV_FULL CERES_LAS_EXIT=0 CERES_WF_CACHE=0 CERES_PLAN_CACHE=0 CERES_STEP_KEY=0" single 16 "$D" 120 "$T"
    run_arm "FinE9_exit_r${r}"  "$ENV_FULL CERES_LAS_EXIT=1 CERES_WF_CACHE=0 CERES_PLAN_CACHE=0 CERES_STEP_KEY=0" single 16 "$D" 120 "$T"
    run_arm "FinE9_reuse_r${r}" "$ENV_FULL CERES_LAS_EXIT=0 CERES_WF_CACHE=1 CERES_STEP_KEY=1"                    single 16 "$D" 120 "$T"
    run_arm "FinE9_both_r${r}"  "$ENV_FULL CERES_LAS_EXIT=1 CERES_WF_CACHE=1 CERES_STEP_KEY=1"                    single 16 "$D" 120 "$T"
  done
}

do_E8 () {
  echo "########## E8（旋钮数据集：LTS 跨题复用）##########"
  local T=${CERES_ROOT}/data/traces/knob120_16tps.csv
  local r
  for r in $(seq 1 "$REPS"); do
    # STEP_KEY 已进主路径（默认 1）；下面的 *_off 臂是明确命名的消融（无复用）。
    run_arm "FinE8_k0_off_r${r}"  "$ENV_FULL CERES_WF_CACHE=0 CERES_PLAN_CACHE=0 CERES_STEP_KEY=0" single 16 data/knob0.jsonl  120 "$T"
    run_arm "FinE8_k0_key_r${r}"  "$ENV_FULL CERES_WF_CACHE=1"                                     single 16 data/knob0.jsonl  120 "$T"
    run_arm "FinE8_k20_off_r${r}" "$ENV_FULL CERES_WF_CACHE=0 CERES_PLAN_CACHE=0 CERES_STEP_KEY=0" single 16 data/knob20.jsonl 120 "$T"
    run_arm "FinE8_k20_key_r${r}" "$ENV_FULL CERES_WF_CACHE=1"                                     single 16 data/knob20.jsonl 120 "$T"
    run_arm "FinE8_k40_off_r${r}" "$ENV_FULL CERES_WF_CACHE=0 CERES_PLAN_CACHE=0 CERES_STEP_KEY=0" single 16 data/knob40.jsonl 120 "$T"
    run_arm "FinE8_k40_key_r${r}" "$ENV_FULL CERES_WF_CACHE=1"                                     single 16 data/knob40.jsonl 120 "$T"
    run_arm "FinE8_k60_off_r${r}" "$ENV_FULL CERES_WF_CACHE=0 CERES_PLAN_CACHE=0 CERES_STEP_KEY=0" single 16 data/knob60.jsonl 120 "$T"
    run_arm "FinE8_k60_key_r${r}" "$ENV_FULL CERES_WF_CACHE=1"                                     single 16 data/knob60.jsonl 120 "$T"
  done
}

do_E7 () {
  echo "########## E7（单应用 wf200 λ=16，题内 EXIT 检验）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    # E7_FORMAL：exit2（θ=0.35）在实现上等价于"永不退出"（gate 无质量信号，θ>0 即关闭），
    # 已用冒烟证实（exit=0/380，指标与 off 相同只因它跑的还是完整 4 步）。
    # 正式重复只保留 off 与 exit1 两臂，避免浪费机时。
    # P1 通过后 LAS_EXIT 已进主路径（代码默认 1）；下面第一臂是明确命名的消融。
    run_arm "FinE7_off_r${r}"    "$ENV_FULL CERES_LAS_EXIT=0"     single 16
    run_arm "FinE7_exit1_r${r}"  "$ENV_FULL"                       single 16
    run_arm "FinE7_probe_r${r}"  "$ENV_FULL CERES_LAS_EXIT=probe"  single 16
  done
}

do_E6 () {
  echo "########## E6（38.5 req/s，LAS=attained-service 排序，救 p99）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE6_las_r${r}" "$COLO7_HI $ENV_FULL CERES_SCHED=las" colo 16
  done
}

do_E5 () {
  echo "########## E5（38.5 req/s，float vs bucket vs fcfs）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE5_float_r${r}"  "$COLO7_HI $ENV_FULL" colo 16
    run_arm "FinE5_bucket_r${r}" "$COLO7_HI $ENV_FULL CERES_PRIO_SCORE=bucket" colo 16
    run_arm "FinE5_fcfs_r${r}"   "$COLO7_HI CERES_ADMISSION=capacitated CERES_SCHED=fcfs CERES_SIG_MODE=uniform DISPATCH=dualmaps CERES_PREFER_FAST=1" colo 16
  done
}

do_E4 () {
  echo "########## E4（7 应用 @5.5/app，验证老化方向修正）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE4_new_r${r}"  "$COLO7_HI $ENV_FULL" colo 16
    run_arm "FinE4_old_r${r}"  "$COLO7_HI $ENV_FULL CERES_AGING_MODE=old" colo 16
    run_arm "FinE4_fcfs_r${r}" "$COLO7_HI CERES_ADMISSION=capacitated CERES_SCHED=fcfs CERES_SIG_MODE=uniform DISPATCH=dualmaps CERES_PREFER_FAST=1" colo 16
  done
}

do_E3 () {
  echo "########## E3（7 应用 @5.5/app = 38.5 req/s，检验 LAS 的队列深度前提）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE3_srpt_r${r}" "$COLO7_HI $ENV_FULL" colo 16
    run_arm "FinE3_fcfs_r${r}" "$COLO7_HI CERES_ADMISSION=capacitated CERES_SCHED=fcfs CERES_SIG_MODE=uniform DISPATCH=dualmaps CERES_PREFER_FAST=1" colo 16
  done
}

do_FACT () {
  echo "########## FACT（wf200_dup2，λ=16，2x2：DualMap x LTS）##########"
  local D=data/wf200_dup2.jsonl
  local T=${CERES_ROOT}/data/traces/wf200_400_16tps.csv
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinFACT_both_r${r}"     "$ENV_FULL CERES_WF_CACHE=1 CERES_PLAN_CACHE=1" single 16 "$D" 400 "$T"
    run_arm "FinFACT_lts_r${r}"      "$ENV_FULL DISPATCH=rr CERES_WF_CACHE=1 CERES_PLAN_CACHE=1" single 16 "$D" 400 "$T"
    run_arm "FinFACT_dm_r${r}"       "$ENV_FULL DISPATCH=dualmaps CERES_WF_CACHE=0 CERES_PLAN_CACHE=0" single 16 "$D" 400 "$T"
    run_arm "FinFACT_neither_r${r}"  "$ENV_FULL DISPATCH=rr CERES_WF_CACHE=0 CERES_PLAN_CACHE=0" single 16 "$D" 400 "$T"
  done
}

do_LTS () {
  echo "########## LTS（wf200 复制 2 遍 = 400 条 + 400 行 trace）##########"
  # R51 修正（第二次）：run_trace.sh:118 用 trace 行数覆盖 REQS，
  # 所以请求数必须靠 trace 控制 —— 必须同时换数据集与 trace，否则只会跑前 200 条（全唯一）。
  local D=data/wf200_dup2.jsonl
  local T=${CERES_ROOT}/data/traces/wf200_400_16tps.csv
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinLTS_off_r${r}" "$ENV_FULL CERES_PLAN_CACHE=0 CERES_WF_CACHE=0" single 16 "$D" 400 "$T"
    run_arm "FinLTS_on_r${r}"  "$ENV_FULL CERES_PLAN_CACHE=1 CERES_WF_CACHE=1" single 16 "$D" 400 "$T"
  done
}



do_E2 () {
  echo "########## E2（异构 7 应用，升载到 5.5/app ≈ 38.5 req/s）##########"
  local r
  for r in $(seq 1 "$REPS"); do
    run_arm "FinE2_full_r${r}"   "$COLO7_HI $ENV_FULL"            colo 16
    run_arm "FinE2_nodisp_r${r}" "$COLO7_HI $ENV_FULL DISPATCH=rr" colo 16
  done
}


# ---------------- 主流程 ----------------
if [ "${CERES_DRYRUN:-0}" != "1" ]; then
  # PREFLIGHT_GPU：先检查 GPU，不够就别启动
  # 原因：run_trace.sh 的 wait_quiet 默认等 5400 秒（90 分钟）才放弃，
  #       误启动会浪费一个半小时。这里先快速失败。
  _need=${CERES_NEED_FREE_MIB:-83203}
  # 排除 CERES_EXCLUDE_GPUS 指定的卡（默认 1：那台专门跑 8014 慢机，
  # 它的显存被占用是预期的，不该让 PREFLIGHT 误判"GPU 不足"）
  _excl=${CERES_EXCLUDE_GPUS:-1}
  _minfree=$(nvidia-smi --query-gpu=index,memory.free --format=csv,noheader,nounits 2>/dev/null \
             | awk -F', *' -v e="$_excl" '
                 BEGIN { n = split(e, bad, ","); for (i = 1; i <= n; i++) skip[bad[i]] = 1 }
                 !($1 in skip) { print $2 }' \
             | sort -n | head -1)
  _minfree=${_minfree:-0}
  echo "=== 准备 ==="
  echo "  GPU 最小剩余: ${_minfree} MiB（需要 ${_need}）"
  if [ "$_minfree" -lt "$_need" ]; then
    echo "  [PREFLIGHT] GPU 不足（差 $((_need - _minfree)) MiB），不启动实验。"
    echo "             若确认要等，设 CERES_FORCE_WAIT=1 后重跑。"
    if [ "${CERES_FORCE_WAIT:-0}" != "1" ]; then
      exit 4
    fi
    echo "  [PREFLIGHT] CERES_FORCE_WAIT=1，继续（会等 run_trace 的 wait_quiet）"
  fi
  cleanup
  # ENSURE_8014 (R32)：cleanup 之后自己把慢机拉起来。
  # CERES_EXTRA_ENGINES 里列了它，就必须保证它真的活着 —— 否则数据全废。
  if [ -n "${SLOW:-}" ] && [ "${CERES_ALLOW_NO_8014:-0}" != "1" ]; then
    # ENSURE_8014_LIVENESS：按当前 PHASE 选对模型（D 组是 14B），
    # 避免先用默认 8B 起一遍、臂级才发现模型不符再重启（浪费 40s+ 且易出错）。
    _prep_model="$DEFAULT_MODEL"
    [ "$PHASE" = "D" ] && _prep_model=<MODEL_DIR>
    ensure_8014 "$_prep_model" || { echo "  8014 起不来，退出（可用 CERES_ALLOW_NO_8014=1 跳过）"; exit 5; }
  else
    echo "  [8014] 跳过（SLOW 为空或 CERES_ALLOW_NO_8014=1）"
  fi
  start_kafka || { echo "Kafka 起不来，退出"; exit 1; }
  nvidia-smi --query-gpu=index,memory.used --format=csv,noheader | sed 's/^/  /'
else
  echo "=== DRYRUN 跳过准备（不清理、不起 Kafka）==="
  nvidia-smi --query-gpu=index,memory.used --format=csv,noheader | sed 's/^/  /' || true
fi


# ======================================================================
# E30：Preble(custom) vs Preble(round_robin) vs 我们的 least
#      —— 在 Preble 自带负载（multi_turn_chat 形状）上做派发器对照
#
# 背景（CONTINUITY §0.5.11 / §0.6.1）：
#   · Preble 的调度算法可用，但它的 hit_rates 输入在 runtime_urls 路径被硬编码为 0；
#     原设计靠引擎的 /windowed_prefix_hit_ratio（SGLang 补丁才有），我们的 vLLM 没有。
#   · 我们已用「最长公共前缀」自造 hit_rates（preble_balancer.py）把它补上，
#     并在 2212/2213 上都验证过前缀粘滞 6/6。
#
# 本 phase 复用**已在运行的 4 个引擎**（8210-8213，同构：KV cache 都是 166,912 tokens），
# 只替换派发器，因此三者除派发策略外完全同条件。
#
# 环境标注：2213 / 2× H100 / 4 引擎（每卡 2 个，util 0.38）——
#   **不可与历史 4 卡 RTX PRO 6000（util 0.85）或 2212 的数字直接比较。**
# ======================================================================
# ENG_INFER_PROBE（R119）：**/health 200 不代表引擎能推理**。
#   runtime/vllm_api_server.py 是外层 FastAPI shim：它活着，但内层
#   `vllm.entrypoints.openai.api_server --port 9xxx` 可能已经 EngineDeadError。
#   实测（2026-12-02 16:31 之后）：8210/8211 外层一直 200，内层 9210/9211 = 000，
#   GPU0 显存掉到 0 MiB，但所有脚本都以为"引擎健康"，于是跑出：
#     least 臂 400 条全是 duration≈7ms、pred 全空、100% 打到 8210。
#   因此必须发**一个真实请求**并检查 completion_tokens>0 才算可用。
engine_infer_ok () {
  local p r ok=0
  for p in 8210 8211 8212 8213; do
    r=$(curl -s --max-time 60 -X POST "http://127.0.0.1:$p/generate" \
        -H 'Content-Type: application/json' \
        -d '{"prompt":"What is 2 + 2? Final answer:","max_tokens":8,"temperature":0.0}' 2>/dev/null)
    if echo "$r" | grep -qE '"completion_tokens": *[1-9]'; then
      ok=$((ok+1))
    else
      echo "      [probe] :$p 推理不可用 -> $(echo "$r" | head -c 120)"
    fi
  done
  echo "      推理可用引擎: $ok/4"
  [ "$ok" = "4" ]
}

do_E30 () {
  local REPS=${REPS:-3}
  local DS="${E30_DS:-$PWD/data/datasets/preble_mt_t10.jsonl}"
  local TRACE="${E30_TRACE:-$PWD/data/traces/preble_mt_t10_16tps.csv}"
  local REQS="${E30_REQS:-400}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  # ENG_FMT（R117）：两个 balancer 的 --engines 格式**不一样**，不能共用同一个串：
  #   · Preble 的 runtime_urls 要完整端点：http://ip:port/generate
  #   · 我们的 balancer 要 base URL：http://ip:port（它自己拼 /generate）
  # 实测踩坑：给我们的 balancer 传了带 /generate 的串 ⇒ 它拼成 /generate/generate
  #   ⇒ 全部 404 ⇒ least 臂 400 条全是 duration=0、calls=0。
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"
  local ENG_BASE="http://127.0.0.1:8210,http://127.0.0.1:8211,http://127.0.0.1:8212,http://127.0.0.1:8213"

  echo "########## E30：Preble vs 我们的 least（负载 $(basename "$DS")）##########"
  echo "  引擎: $ENG"
  echo "  trace: $TRACE（$REQS 条）"
  echo "  派发器端口: $BALPORT"
  # PROTECT_PORTS（R115）：**必须**设。remote_cleanup.sh 会 pkill 所有
  # `vllm_api_server.py`（原来只放过 8014），我们会复用的 8210-8213 会被杀掉。
  # 实测：不设时 custom 臂一结束，rr 臂就 [abort] engines not ready (0/4)。
  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"
  echo "  受保护引擎端口: $CERES_PROTECT_PORTS"

  local arm r tag
  for arm in preble_custom preble_rr least; do
    for r in $(seq 1 "$REPS"); do
      tag="FinE30_${arm}_r${r}"
      echo "    运行 $tag（第 $r 次）"

      # 每臂前验证：4 个引擎都必须能真正推理，否则本臂数据不可信
      if ! engine_infer_ok; then
        echo "      -> 引擎推理不可用，跳过本臂（数据不可信，不跑）"
        continue
      fi

      # ---- 起派发器 ----
      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2

      # 每臂后复查：若引擎在本臂中途死了，本臂数据必须作废并标记
      if ! engine_infer_ok; then
        echo "      !! 本臂结束后引擎推理不可用 —— 该臂数据可能已污染，标记 INVALID"
        echo "INVALID_ENGINE_DIED" > "$PWD/e2e/${tag}_$(date +%H%M)/INVALID.txt" 2>/dev/null || true
      fi
      case "$arm" in
        preble_custom)
          PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
          PREBLE_POLICY=custom PREBLE_FEED_HITS=1 PREBLE_RUNTIMES="$ENG" \
            nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
            > "/tmp/${tag}_disp.log" 2>&1 &
          ;;
        preble_rr)
          PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
          PREBLE_POLICY=round_robin PREBLE_RUNTIMES="$ENG" \
            nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
            > "/tmp/${tag}_disp.log" 2>&1 &
          ;;
        least)
          # SAME_TRANSPORT（R118）：**三臂必须共用同一套传输实现**，否则差异里会混进
          # "实现差异"而不是"策略差异"。
          #
          # 原来这一臂用我们自己的 ../dispatch/balancer.py，实测它在这个调用方式下
          # 会返回 `{"text": [], "latency": 0.0, "completion_tokens": null}`（空响应、
          # 不等引擎生成），导致 least 臂 400 条全部 duration≈7.6ms —— 数据不可用。
          #
          # 现在改用同一份 preble_balancer.py，只把 policy 换成 least：
          #   custom      = Preble 的前缀感知（E2）
          #   round_robin = Preble 的轮转
          #   least       = LEAST_OUTSTANDING_REQUESTS（**我们的 least-connections 机制**）
          # 于是三臂在传输/超时/回写/请求格式上完全一致，差异只来自调度策略。
          PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
          PREBLE_POLICY=least PREBLE_RUNTIMES="$ENG" \
            nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
            > "/tmp/${tag}_disp.log" 2>&1 &
          ;;
      esac
      # 等派发器健康
      local ok=0
      for i in $(seq 1 40); do
        sleep 2
        local c
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
        [ "$c" = "200" ] && { ok=1; break; }
      done
      if [ "$ok" != "1" ]; then
        echo "      -> 派发器未就绪，跳过本臂"
        continue
      fi

      # ---- 跑 trace（不启引擎、不启我们的 balancer）----
      BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
      TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
      CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
      CERES_TRANSPORT=direct \
      timeout 2000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
      echo "      -> exit=$?"

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      pkill -9 -f "../dispatch/balancer.py --port $BALPORT" 2>/dev/null
      pkill -9 -f "dispatch/balancer.py --port $BALPORT" 2>/dev/null
      sleep 2
    done
  done

  echo "########## E30 完成 ##########"
}


# ======================================================================
# E31：PREBLE_HIT_THRESHOLD 敏感性（第 2 批）
#
# 动机（§150.5）：E30 里 fed_hits 只有 2/4/3 次 —— 默认阈值 0.7，
#   而 preble_mt_t10 的前缀占比多在 0.6~0.88，只有少数轮次触发强粘滞。
#   大部分收益来自 hit_rates 的软性权重。
#
#   阈值太低 ⇒ 几乎每个请求都强粘滞 ⇒ 可能把负载压到少数引擎上（均衡变差）；
#   阈值太高 ⇒ 强粘滞几乎不触发 ⇒ 退化成软性权重（当前状态）。
#   所以要标定这条曲线。
#
# 设计：只用 custom 策略，扫 {0.5, 0.6, 0.7, 0.8}，各 REPS 次。
#   每臂前后都做真实推理探针（§150.4 的教训）。
# ======================================================================
do_E31 () {
  local REPS=${REPS:-3}
  local DS="${E30_DS:-$PWD/data/datasets/preble_mt_t10.jsonl}"
  local TRACE="${E30_TRACE:-$PWD/data/traces/preble_mt_t10_16tps.csv}"
  local REQS="${E30_REQS:-400}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"
  local THS="${E31_THRESHOLDS:-0.5 0.6 0.7 0.8}"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E31：PREBLE_HIT_THRESHOLD 敏感性 ##########"
  echo "  阈值: $THS"
  echo "  负载: $(basename "$DS")；引擎: $ENG；端口: $BALPORT"

  local th r tag
  for th in $THS; do
    for r in $(seq 1 "$REPS"); do
      tag="FinE31_th${th}_r${r}"
      echo "    运行 $tag"

      if ! engine_infer_ok; then
        echo "      -> 引擎推理不可用，跳过"
        continue
      fi

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
      PREBLE_POLICY=custom PREBLE_FEED_HITS=1 \
      PREBLE_HIT_THRESHOLD="$th" PREBLE_RUNTIMES="$ENG" \
        nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
        > "/tmp/${tag}_disp.log" 2>&1 &

      local ok=0 c
      for i in $(seq 1 40); do
        sleep 2
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
        [ "$c" = "200" ] && { ok=1; break; }
      done
      [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

      BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
      TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
      CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
      CERES_TRANSPORT=direct \
      timeout 2000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
      echo "      -> exit=$?"

      # 记录 fed_hits（机制指标）
      local fh
      fh=$(grep -a 'fed_hits=' "/tmp/${tag}_disp.log" 2>/dev/null | tail -1 | grep -oE 'fed_hits=[0-9]+' | head -1)
      echo "      -> ${fh:-fed_hits=?}"

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理，数据可能污染"
    done
  done
  echo "########## E31 完成 ##########"
}


# ======================================================================
# E32：L1（LTS）× L2（Preble）交互 —— 在 L1 主导负载上验证
#
# 背景：
#   · §150 已证明 L2（前缀感知）在 preble_mt_t10（L2 主导）上带来 −30.2%。
#   · 但 preble_mt_t10 没有重复子问题 ⇒ LTS 命中 0 ⇒ 测不到 L1。
#   · 所以这里换 **knob60**（L1 主导：token 加权共享率 70.3%、会话内占比仅 0.8%，
#     即"共享来自不同题目之间"）。
#
# 结构性的关键事实（必须记住）：
#   **LTS 命中 ⇒ 不发请求 ⇒ 该请求根本不经过 Preble。**
#   ⇒ L1 与 L2 省下的是**同一批请求的不相交子集**，重叠度恒为 0，
#     净节省 = L1 + L2，**不需要扣重叠**。
#
# 于是本实验要回答的是：
#   **在 L1 主导负载上，Preble 的"追前缀"会不会伤害 LTS 的收益？**
#   （即：custom 相对 least，在 LTS 开/关两种情况下，收益是否一致）
#
# 4 臂 × REPS：{least, custom} × {LTS on, off}
# ======================================================================
do_E32 () {
  local REPS=${REPS:-3}
  local DS="${E32_DS:-$PWD/data/datasets/knob60.jsonl}"
  local TRACE="${E32_TRACE:-$PWD/data/traces/knob60_16tps.csv}"
  local REQS="${E32_REQS:-240}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E32：L1（LTS）× L2（Preble），负载 $(basename "$DS") ##########"
  echo "  4 臂 = {least, custom} × {LTS on, off}，各 $REPS 次"

  local pol lts polv r tag envs
  for pol in least custom; do
    for lts in on off; do
      if [ "$lts" = "on" ]; then
        envs="CERES_WF_CACHE=1 CERES_PLAN_CACHE=1 CERES_STEP_KEY=1"
      else
        envs="CERES_WF_CACHE=0 CERES_PLAN_CACHE=0 CERES_STEP_KEY=0"
      fi
      for r in $(seq 1 "$REPS"); do
        tag="FinE32_${pol}_lts${lts}_r${r}"
        echo "    运行 $tag"

        if ! engine_infer_ok; then
          echo "      -> 引擎推理不可用，跳过"
          continue
        fi

        pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
        sleep 2
        PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
        PREBLE_POLICY="$pol" PREBLE_FEED_HITS=1 PREBLE_RUNTIMES="$ENG" \
          nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
          > "/tmp/${tag}_disp.log" 2>&1 &

        local ok=0 c
        for i in $(seq 1 40); do
          sleep 2
          c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
          [ "$c" = "200" ] && { ok=1; break; }
        done
        [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

        env $envs \
        BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
        TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
        CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
        CERES_TRANSPORT=direct \
        timeout 2000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
        echo "      -> exit=$?"

        pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
        sleep 2
        engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
      done
    done
  done
  echo "########## E32 完成 ##########"
}


# ======================================================================
# E33：把 E32 的 −20.9% 拆开 —— 计划缓存 vs 子问题缓存
#
# 动机（§152.5）：E32 里我把 CERES_PLAN_CACHE 与 CERES_WF_CACHE **一起**开关，
#   结果四臂 calls 完全相同（1050）⇒ −20.9% 不是来自减少 LLM 调用；
#   而 [wf_cache] hits=115 与 cache_hit=0(115/120) 并存
#   ⇒ 命中很可能是**计划缓存**（跳过规划），不是子问题答案复用。
#   **无法区分贡献 = 设计缺陷。本 phase 补上。**
#
# 4 臂（**同一批次**跑，只变 PLAN/WF 两个开关；STEP_KEY 固定 1）：
#   none : PLAN=0 WF=0
#   plan : PLAN=1 WF=0
#   wf   : PLAN=0 WF=1
#   both : PLAN=1 WF=1
#
# 为什么要同批次：§151.5 已证不同批次绝对值差 15%（环境漂移），
#   跨批次比"none vs both"会得到错误结论。
# ======================================================================
do_E33 () {
  local REPS=${REPS:-3}
  local DS="${E33_DS:-$PWD/data/datasets/knob60.jsonl}"
  local TRACE="${E33_TRACE:-$PWD/data/traces/knob60_16tps.csv}"
  local REQS="${E33_REQS:-120}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E33：计划缓存 vs 子问题缓存（同批次 4 臂）##########"

  local arm plan wf r tag envs
  for arm in none plan wf both; do
    case "$arm" in
      none) plan=0; wf=0 ;;
      plan) plan=1; wf=0 ;;
      wf)   plan=0; wf=1 ;;
      both) plan=1; wf=1 ;;
    esac
    for r in $(seq 1 "$REPS"); do
      tag="FinE33_${arm}_r${r}"
      echo "    运行 $tag (PLAN=$plan WF=$wf 第 $r 次)"

      if ! engine_infer_ok; then
        echo "      -> 引擎推理不可用，跳过"; continue
      fi

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
      PREBLE_POLICY=custom PREBLE_FEED_HITS=1 PREBLE_RUNTIMES="$ENG" \
        nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
        > "/tmp/${tag}_disp.log" 2>&1 &

      local ok=0 c
      for i in $(seq 1 40); do
        sleep 2
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
        [ "$c" = "200" ] && { ok=1; break; }
      done
      [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

      env CERES_PLAN_CACHE="$plan" CERES_WF_CACHE="$wf" CERES_STEP_KEY=1 \
          CERES_WF_SKEY=1 \
      BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
      TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
      CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
      CERES_TRANSPORT=direct \
      timeout 2000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
      echo "      -> exit=$?"

      # 立刻抓关键统计
      local fh ws
      fh=$(grep -a '\[wf_cache\]' "/tmp/${tag}.log" 2>/dev/null | tail -1)
      ws=$(grep -a '\[llm_stat\]' "/tmp/${tag}.log" 2>/dev/null | tail -1)
      echo "      -> ${fh:-（无 wf_cache 行）}"
      echo "      -> ${ws:-（无 llm_stat 行）}"

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
    done
  done
  echo "########## E33 完成 ##########"
}


# ======================================================================
# E34：C2 验证 —— EXIT gate 的第三信号（L2 前缀命中率）是否改变退出行为
#
# 设计：knob60（多步工作流，EXIT 才会触发；preble_mt_t10 只有 1 步，永远不触发）。
#   2 臂：CERES_LAS_PFXW = 0（默认，等价于原行为） vs 1（启用第三信号）
#   各 REPS 次；派发器统一 preble_balancer.py + custom（这样响应里才有 preble_hit_rates）。
#
# 观察量：
#   [las_pfx]  ema / n   —— 前缀命中率的指数滑动平均与观测次数
#   [las_exit] exit=...  —— 实际退出次数
# 预期（若 C2 生效）：pfxw=1 时 ema 明显 >0，且 exit 次数**下降**
#   （命中率高 ⇒ 继续算便宜 ⇒ 不该退出）。
# ======================================================================
do_E34 () {
  local REPS=${REPS:-3}
  local DS="${E34_DS:-$PWD/data/datasets/knob60.jsonl}"
  local TRACE="${E34_TRACE:-$PWD/data/traces/knob60_16tps.csv}"
  local REQS="${E34_REQS:-120}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E34：C2 第三信号（前缀命中率 → EXIT gate）##########"

  local w r tag
  for w in 0 1; do
    for r in $(seq 1 "$REPS"); do
      tag="FinE34_pfxw${w}_r${r}"
      echo "    运行 $tag (CERES_LAS_PFXW=$w 第 $r 次)"

      if ! engine_infer_ok; then
        echo "      -> 引擎推理不可用，跳过"; continue
      fi

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
      PREBLE_POLICY=custom PREBLE_FEED_HITS=1 PREBLE_RUNTIMES="$ENG" \
        nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
        > "/tmp/${tag}_disp.log" 2>&1 &

      local ok=0 c
      for i in $(seq 1 40); do
        sleep 2
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
        [ "$c" = "200" ] && { ok=1; break; }
      done
      [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

      env CERES_PLAN_CACHE=0 CERES_WF_CACHE=1 CERES_STEP_KEY=1 CERES_WF_SKEY=1 \
          CERES_LAS_EXIT=1 CERES_LAS_PFXW="$w" CERES_LAS_PFX_ALPHA=0.3 \
      BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
      TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
      CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
      CERES_TRANSPORT=direct \
      timeout 2000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
      echo "      -> exit=$?"
      grep -a '\[las_pfx\]\|\[las_exit\]' "/tmp/${tag}.log" 2>/dev/null | tail -2 | sed 's/^/      /'

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
    done
  done
  echo "########## E34 完成 ##########"
}


# ======================================================================
# E35：第 3 批（第 2 部分）—— L2 主导负载上的**阴性对照**
#
# 预测（§152.1 / §152.4）：preble_mt_t10 的每个请求只有 1 个子问题，
#   且 40 个对话的上下文是互不相同的随机串 ⇒ **没有重复子问题** ⇒
#   LTS（子问题答案复用）应当**完全不命中**、开与关无差别。
#
# 若实测 LTS on ≈ LTS off（差异 < 3%），则：
#   · 支持"两层各管各的负载类型"（§152.4）
#   · 也说明 E30 的 −30.2% 不是 LTS 带来的（E30 里 LTS 默认开，需排除混淆）
#
# 2 臂：WF_CACHE=0 / 1，各 REPS 次；派发器统一 custom。
# ======================================================================
do_E35 () {
  local REPS=${REPS:-3}
  local DS="${E35_DS:-$PWD/data/datasets/preble_mt_t10.jsonl}"
  local TRACE="${E35_TRACE:-$PWD/data/traces/preble_mt_t10_16tps.csv}"
  local REQS="${E35_REQS:-400}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E35：L2 主导负载的 LTS 阴性对照 ##########"

  local w r tag
  for w in 0 1; do
    for r in $(seq 1 "$REPS"); do
      tag="FinE35_wf${w}_r${r}"
      echo "    运行 $tag (WF_CACHE=$w 第 $r 次)"

      if ! engine_infer_ok; then
        echo "      -> 引擎推理不可用，跳过"; continue
      fi

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
      PREBLE_POLICY=custom PREBLE_FEED_HITS=1 PREBLE_RUNTIMES="$ENG" \
        nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
        > "/tmp/${tag}_disp.log" 2>&1 &

      local ok=0 c
      for i in $(seq 1 40); do
        sleep 2
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
        [ "$c" = "200" ] && { ok=1; break; }
      done
      [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

      env CERES_PLAN_CACHE=0 CERES_WF_CACHE="$w" CERES_STEP_KEY=1 CERES_WF_SKEY=1 \
      BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
      TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
      CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
      CERES_TRANSPORT=direct \
      timeout 2000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
      echo "      -> exit=$?"
      grep -a '\[wf_cache\]\|\[llm_stat\]' "/tmp/${tag}.log" 2>/dev/null | tail -2 | sed 's/^/      /'

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
    done
  done
  echo "########## E35 完成 ##########"
}


# ======================================================================
# E36：第三个负载 —— wf200 的 2x2（**双重阴性对照**）
#
# 为什么选 wf200 而不是 tip_suggestion：
#   · wf200 是目标【二】负载矩阵里明确指定的**阴性对照**（token 加权共享率 1.1%）；
#   · 它已有 trace，不用再造数据；
#   · tip_suggestion 需要 build_dataset + 适配任务格式，成本更高且收益不明。
#
# 预测（可证伪）：
#   wf200 的题目互不相同 ⇒ 没有重复子问题 ⇒ LTS 的 wf_hits 应为 0；
#   前缀共享仅 1.1% ⇒ Preble 也无可利用 ⇒ **四个臂的延迟应完全相同**。
#
# 若实测确实相同，则三点矩阵完整：
#   wf200（0% 共享）      ：L1 0%、L2 0%
#   knob60（跨请求 70%）  ：L1 −21%、L2 −4.4%
#   preble_mt_t10（轮内） ：L1 0%、L2 −30.2%
#   ⇒ "两层各管各的共享类型"得到三点确认。
# ======================================================================
do_E36 () {
  local REPS=${REPS:-3}
  local DS="${E36_DS:-$PWD/data/datasets/wf200.jsonl}"
  local TRACE="${E36_TRACE:-$PWD/data/traces/wf200_16tps.csv}"
  local REQS="${E36_REQS:-200}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E36：wf200 的 2x2（双重阴性对照）##########"

  local pol w r tag
  for w in 0 1; do
    for pol in least custom; do
      for r in $(seq 1 "$REPS"); do
        tag="FinE36_wf${w}_${pol}_r${r}"
        echo "    运行 $tag (WF=$w policy=$pol 第 $r 次)"

        if ! engine_infer_ok; then
          echo "      -> 引擎推理不可用，跳过"; continue
        fi

        pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
        sleep 2
        PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
        PREBLE_POLICY="$pol" PREBLE_FEED_HITS=1 PREBLE_RUNTIMES="$ENG" \
          nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
          > "/tmp/${tag}_disp.log" 2>&1 &

        local ok=0 c
        for i in $(seq 1 40); do
          sleep 2
          c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
          [ "$c" = "200" ] && { ok=1; break; }
        done
        [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

        env CERES_PLAN_CACHE=0 CERES_WF_CACHE="$w" CERES_STEP_KEY=1 CERES_WF_SKEY=1 \
        BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
        TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
        CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
        CERES_TRANSPORT=direct \
        timeout 2000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
        echo "      -> exit=$?"
        grep -a '\[wf_cache\]\|\[llm_stat\]' "/tmp/${tag}.log" 2>/dev/null | tail -2 | sed 's/^/      /'

        pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
        sleep 2
        engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
      done
    done
  done
  echo "########## E36 完成 ##########"
}


# ======================================================================
# E37：A1（统一共享前缀）的效果 —— 并让 C2 变得可测
#
# 背景：
#   · §156 标定出噪声底 5~7%，而 knob60 上 C2 的 ema 只有 0.17（前缀命中率低）；
#   · 目标 A1 要求给所有子问题加统一 preamble，把跨请求前缀共享率拉起来
#     （Preble 论文的真实负载是 85%~97%，我们 wf200 只有 1.1%）；
#   · A2 要求 preamble 不进 LTS 键 —— 已由"加在 ask_direct 内部、键计算之后"保证。
#
# 本 phase 测两件事：
#   1) preamble 是否真的把 `[las_pfx] ema` 抬高（机制指标，**先看这个**）
#   2) 延迟是否随之改善（只在机制指标确实变化时才解读）
#
# 2 臂：CERES_SHARED_PREAMBLE 空 / 非空，各 REPS 次；负载 knob60（多步，EXIT 会触发）。
# ======================================================================
do_E37 () {
  local REPS=${REPS:-3}
  local DS="${E37_DS:-$PWD/data/datasets/knob60.jsonl}"
  local TRACE="${E37_TRACE:-$PWD/data/traces/knob60_16tps.csv}"
  local REQS="${E37_REQS:-120}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"
  local PRE="You are solving one sub-question of a larger problem. Answer only this sub-question. End with 'Final answer: <number>'.\n\n"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E37：A1 统一共享前缀 ##########"

  local mode pre r tag
  for mode in off on; do
    if [ "$mode" = "on" ]; then pre="$PRE"; else pre=""; fi
    for r in $(seq 1 "$REPS"); do
      tag="FinE37_pre${mode}_r${r}"
      echo "    运行 $tag (preamble=$mode 第 $r 次)"

      if ! engine_infer_ok; then
        echo "      -> 引擎推理不可用，跳过"; continue
      fi

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
      PREBLE_POLICY=custom PREBLE_FEED_HITS=1 PREBLE_RUNTIMES="$ENG" \
        nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
        > "/tmp/${tag}_disp.log" 2>&1 &

      local ok=0 c
      for i in $(seq 1 40); do
        sleep 2
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
        [ "$c" = "200" ] && { ok=1; break; }
      done
      [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

      env CERES_PLAN_CACHE=0 CERES_WF_CACHE=1 CERES_STEP_KEY=1 CERES_WF_SKEY=1 \
          CERES_LAS_EXIT=1 CERES_LAS_PFXW=1 \
          CERES_SHARED_PREAMBLE="$pre" \
      BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
      TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
      CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
      CERES_TRANSPORT=direct \
      timeout 2000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
      echo "      -> exit=$?"
      grep -a '\[las_pfx\]\|\[llm_stat\]\|\[wf_cache\]' "/tmp/${tag}.log" 2>/dev/null | tail -3 | sed 's/^/      /'

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
    done
  done
  echo "########## E37 完成 ##########"
}


# ======================================================================
# E38：A1 在 wf200 上验证（**有真实准确率语义**）
#
# 为什么必须做这一步：
#   · E37 在 knob60 上测到 A1：延迟 −16.4%、acc +1.4pp；
#   · 但 knob60 的 acc 是"答案字符串匹配"，语义弱；
#   · **wf200 是 GSM8K（200 题），历史基线 acc ≈ 67.5%** —— 这是本项目最可信的准确率指标。
#
# 若 A1 在 wf200 上也是"延迟降、acc 不降"，则 A1 可以进主路径；
# 若 acc 掉了，则 A1 只能在"准确率不敏感"的场景开启，必须如实记录。
#
# 2 臂：CERES_SHARED_PREAMBLE 空 / 非空，各 REPS 次；负载 wf200 @16/s。
# ======================================================================
do_E38 () {
  local REPS=${REPS:-3}
  local DS="${E38_DS:-$PWD/data/datasets/wf200.jsonl}"
  local TRACE="${E38_TRACE:-$PWD/data/traces/wf200_16tps.csv}"
  local REQS="${E38_REQS:-200}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"
  local PRE="You are solving one sub-question of a larger problem. Answer only this sub-question. End with 'Final answer: <number>'.\n\n"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E38：A1 在 wf200（GSM8K，有真实 acc）##########"

  local mode pre r tag
  for mode in off on; do
    if [ "$mode" = "on" ]; then pre="$PRE"; else pre=""; fi
    for r in $(seq 1 "$REPS"); do
      tag="FinE38_pre${mode}_r${r}"
      echo "    运行 $tag (preamble=$mode 第 $r 次)"

      if ! engine_infer_ok; then
        echo "      -> 引擎推理不可用，跳过"; continue
      fi

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
      PREBLE_POLICY=custom PREBLE_FEED_HITS=1 PREBLE_RUNTIMES="$ENG" \
        nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
        > "/tmp/${tag}_disp.log" 2>&1 &

      local ok=0 c
      for i in $(seq 1 40); do
        sleep 2
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
        [ "$c" = "200" ] && { ok=1; break; }
      done
      [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

      env CERES_PLAN_CACHE=0 CERES_WF_CACHE=1 CERES_STEP_KEY=1 CERES_WF_SKEY=1 \
          CERES_LAS_EXIT=1 CERES_LAS_PFXW=0 \
          CERES_SHARED_PREAMBLE="$pre" \
      BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
      TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
      CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
      CERES_TRANSPORT=direct \
      timeout 2000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
      echo "      -> exit=$?"
      grep -a '\[las_pfx\]\|\[llm_stat\]' "/tmp/${tag}.log" 2>/dev/null | tail -2 | sed 's/^/      /'

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
    done
  done
  echo "########## E38 完成 ##########"
}


# ======================================================================
# E39：**Preble 自带负载 tip_suggestion** 上的 L1×L2 2x2
#
# 为什么必须做（补 D3 的缺口）：
#   · 目标 D3 要求"复用有效性的结论必须有 Preble 自带负载的证据"；
#   · 但 L1（LTS）的结论此前只来自 knob60（**自造负载**）—— **不满足 D3**；
#   · tip_suggestion 是 Preble 自带的、且同时具备两层活性：
#       - 所有 expand 步共享 1486 字符的 few-shot 前缀 ⇒ L2 有东西可复用；
#       - 25 topic × 2 次 ⇒ 同 topic 的 6 个步骤 prompt 完全相同 ⇒ L1 会命中。
#
# 预期（可证伪）：
#   · WF_CACHE=0 时 calls ≈ 300（50 请求 × 6 步）；
#   · WF_CACHE=1 时 calls ≈ 150（第二轮全部命中）⇒ **L1 砍掉一半调用**；
#   · custom 相对 least 应有收益（L2 有共享前缀）。
#
# 4 臂：{WF 0/1} × {least, custom}，各 REPS 次。
# ======================================================================
do_E39 () {
  local REPS=${REPS:-3}
  local DS="${E39_DS:-$PWD/data/datasets/preble_tip.jsonl}"
  local TRACE="${E39_TRACE:-$PWD/data/traces/preble_tip_4tps.csv}"
  local REQS="${E39_REQS:-50}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E39：Preble 自带负载 tip_suggestion 的 L1×L2 2x2 ##########"

  local w pol r tag
  for w in 0 1; do
    for pol in least custom; do
      for r in $(seq 1 "$REPS"); do
        tag="FinE39_wf${w}_${pol}_r${r}"
        echo "    运行 $tag (WF=$w policy=$pol 第 $r 次)"

        if ! engine_infer_ok; then
          echo "      -> 引擎推理不可用，跳过"; continue
        fi

        pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
        sleep 2
        PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
        PREBLE_POLICY="$pol" PREBLE_FEED_HITS=1 PREBLE_RUNTIMES="$ENG" \
          nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
          > "/tmp/${tag}_disp.log" 2>&1 &

        local ok=0 c
        for i in $(seq 1 40); do
          sleep 2
          c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
          [ "$c" = "200" ] && { ok=1; break; }
        done
        [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

        env CERES_PLAN_CACHE=0 CERES_WF_CACHE="$w" CERES_STEP_KEY=1 CERES_WF_SKEY=1 \
        CERES_LAS_EXIT=0 \
        BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
        TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
        CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
        CERES_TRANSPORT=direct \
        timeout 2000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
        echo "      -> exit=$?"
        grep -a '\[wf_cache\]\|\[llm_stat\]\|\[las_pfx\]' "/tmp/${tag}.log" 2>/dev/null | tail -3 | sed 's/^/      /'

        pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
        sleep 2
        engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
      done
    done
  done
  echo "########## E39 完成 ##########"
}


# ======================================================================
# E40：派发策略四臂（least / rr / e2_soft / e2_hard）
#
# 动机（审计发现）：我们的适配层一直传 `runtime_id_with_highest_hit_rate`，
#   而 Preble 的 runtime_selector 在 highest 非空时**直接采用、跳过负载项**；
#   且 stealing 需要 50*num_gpus 并发才触发（4 卡 = 200），我们远达不到。
#   ⇒ 之前测到的"custom 慢"是**绕过负载保护**的结果，不是 Preble 的 E2。
#
# 四臂：
#   least    : LEAST_OUTSTANDING_REQUESTS（基线）
#   rr       : ROUND_ROBIN
#   e2_soft  : CUSTOM + hit_rates，**highest=None**（论文的 E2 计分路径）
#   e2_hard  : CUSTOM + hit_rates + highest（我们之前的实现）
#
# 隔离 L1：CERES_WF_CACHE=0，所有调用都经过派发器。
# ======================================================================
do_E40 () {
  local REPS=${REPS:-3}
  local DS="${E40_DS:-$PWD/data/datasets/preble_tip.jsonl}"
  local TRACE="${E40_TRACE:-$PWD/data/traces/preble_tip_4tps.csv}"
  local REQS="${E40_REQS:-50}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E40：派发策略四臂（6 步负载，L1 关闭）##########"

  local arm pol soft r tag
  for arm in least rr e2_soft e2_hard; do
    case "$arm" in
      least)   pol=least;  soft=0 ;;
      rr)      pol=round_robin; soft=0 ;;
      e2_soft) pol=custom; soft=1 ;;
      e2_hard) pol=custom; soft=0 ;;
    esac
    for r in $(seq 1 "$REPS"); do
      tag="FinE40_${arm}_r${r}"
      echo "    运行 $tag (policy=$pol soft=$soft 第 $r 次)"

      if ! engine_infer_ok; then
        echo "      -> 引擎推理不可用，跳过"; continue
      fi

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
      PREBLE_POLICY="$pol" PREBLE_FEED_HITS=1 PREBLE_FORCE_SOFT="$soft" \
      PREBLE_RUNTIMES="$ENG" \
        nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
        > "/tmp/${tag}_disp.log" 2>&1 &

      local ok=0 c
      for i in $(seq 1 40); do
        sleep 2
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
        [ "$c" = "200" ] && { ok=1; break; }
      done
      [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

      env CERES_PLAN_CACHE=0 CERES_WF_CACHE=0 CERES_STEP_KEY=1 CERES_WF_SKEY=1 \
          CERES_LAS_EXIT=0 \
      BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
      TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
      CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
      CERES_TRANSPORT=direct \
      timeout 3000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
      echo "      -> exit=$?"
      grep -a '\[llm_stat\]\|\[preble\]' "/tmp/${tag}.log" 2>/dev/null | tail -2 | sed 's/^/      /'

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
    done
  done
  echo "########## E40 完成 ##########"
}


# ======================================================================
# E41：Preble 阈值扫描（区分"粘滞规则" vs "状态喂法"）
#
# 背景（审计）：
#   · global_scheduler_with_time.py 的 runtime_selector 只用"已分配显存"选机器，
#     `hit_rates` 参数**根本没被使用**；
#   · 前缀亲和唯一入口是 runtime_id_with_highest_hit_rate（外部按阈值给）；
#   · 原实现 model_runtime_manager.py:419-424 也是"阈值 0.7 + 硬指定"。
#   ⇒ 阈值就是 Preble 唯一的"前缀开关"。
#
# 三档：
#   0.7  Preble 默认
#   0.9  很少粘滞
#   2.0  从不粘滞 = 纯 min(allocated memory) 回退
#
# 判读：若 2.0 ≈ least ⇒ 回退路径正常，粘滞是代价；若 2.0 仍慢 ⇒ 状态喂法有问题。
# ======================================================================
do_E41 () {
  local REPS=${REPS:-3}
  local DS="${E41_DS:-$PWD/data/datasets/preble_tip.jsonl}"
  local TRACE="${E41_TRACE:-$PWD/data/traces/preble_tip_4tps.csv}"
  local REQS="${E41_REQS:-50}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E41：Preble 阈值扫描（阈值=前缀开关）##########"

  local th r tag
  # least 作为同批次基线；th2.0 是"从不粘滞"的回退路径
  for th in least 0.7 0.9 2.0; do
    for r in $(seq 1 "$REPS"); do
      tag="FinE41_th${th}_r${r}"
      echo "    运行 $tag (阈值 $th 第 $r 次)"

      if ! engine_infer_ok; then
        echo "      -> 引擎推理不可用，跳过"; continue
      fi

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      local _pol=custom _th="$th"
      if [ "$th" = "least" ]; then _pol=least; _th=0.7; fi
      PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
      PREBLE_POLICY="$_pol" PREBLE_FEED_HITS=1 PREBLE_HIT_THRESHOLD="$_th" \
      PREBLE_RUNTIMES="$ENG" \
        nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
        > "/tmp/${tag}_disp.log" 2>&1 &

      local ok=0 c
      for i in $(seq 1 40); do
        sleep 2
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
        [ "$c" = "200" ] && { ok=1; break; }
      done
      [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

      env CERES_PLAN_CACHE=0 CERES_WF_CACHE=0 CERES_STEP_KEY=1 CERES_WF_SKEY=1 \
          CERES_LAS_EXIT=0 \
      BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
      TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
      CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
      CERES_TRANSPORT=direct \
      timeout 3000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
      echo "      -> exit=$?"
      grep -a '\[llm_stat\]' "/tmp/${tag}.log" 2>/dev/null | tail -1 | sed 's/^/      /'

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
    done
  done
  echo "########## E41 完成 ##########"
}


# ======================================================================
# E42：低负载均衡兜底能否救回 Preble
#
# 已实测的病：Preble 的 stealing 需 Σper_gpu_load ≥ 50×num_gpus（4 卡=200），
#   小规模下永不触发 ⇒ 前缀粘滞把 4 台收缩成 1~2 台（实测 {0:3,1:3,2:0,3:0}）⇒ 慢 43%。
#
# 三臂（同批次）：
#   least        基线
#   preble_pure  Preble 原样（GUARD=0）
#   preble_guard Preble + 边界层低负载兜底（GUARD=1）
# ======================================================================
do_E42 () {
  local REPS=${REPS:-3}
  local DS="${E42_DS:-$PWD/data/datasets/preble_tip.jsonl}"
  local TRACE="${E42_TRACE:-$PWD/data/traces/preble_tip_4tps.csv}"
  local REQS="${E42_REQS:-50}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E42：低负载兜底能否救回 Preble ##########"

  local arm pol guard r tag
  for arm in least preble_pure preble_guard; do
    case "$arm" in
      least)        pol=least;  guard=0 ;;
      preble_pure)  pol=custom; guard=0 ;;
      preble_guard) pol=custom; guard=1 ;;
    esac
    for r in $(seq 1 "$REPS"); do
      tag="FinE42_${arm}_r${r}"
      echo "    运行 $tag (policy=$pol guard=$guard 第 $r 次)"

      if ! engine_infer_ok; then
        echo "      -> 引擎推理不可用，跳过"; continue
      fi

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
      PREBLE_POLICY="$pol" PREBLE_FEED_HITS=1 PREBLE_GUARD="$guard" \
      PREBLE_RUNTIMES="$ENG" \
        nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
        > "/tmp/${tag}_disp.log" 2>&1 &

      local ok=0 c
      for i in $(seq 1 40); do
        sleep 2
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
        [ "$c" = "200" ] && { ok=1; break; }
      done
      [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

      env CERES_PLAN_CACHE=0 CERES_WF_CACHE=0 CERES_STEP_KEY=1 CERES_WF_SKEY=1 \
          CERES_LAS_EXIT=0 \
      BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
      TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
      CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
      CERES_TRANSPORT=direct \
      timeout 3000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
      echo "      -> exit=$?"
      grep -a '\[llm_stat\]\|guard=' "/tmp/${tag}.log" 2>/dev/null | tail -2 | sed 's/^/      /'

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
    done
  done
  echo "########## E42 完成 ##########"
}


# ======================================================================
# E44：共置（co-located）场景 2×2
#
# 负载：colo_tip25_wf25.jsonl（25 条 6 步 tip + 25 条 1~4 步 wf200，4 req/s 交错）
#       —— 一半是高共享的 6 步工作流，一半是几乎无共享的短工作流，
#          对应 Kairos 论文里收益最大的 co-located 场景。
# 四臂：L1(WF_CACHE) 开×关  ×  派发 least / Preble(+guard)
# ======================================================================
do_E44 () {
  local REPS=${REPS:-3}
  local DS="${E44_DS:-$PWD/data/datasets/colo_tip25_wf25.jsonl}"
  local TRACE="${E44_TRACE:-$PWD/data/traces/colo_tip25_wf25_4tps.csv}"
  local REQS="${E44_REQS:-50}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate,http://127.0.0.1:8212/generate,http://127.0.0.1:8213/generate"

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E44：共置场景 2×2（L1 × 派发）##########"

  local arm w pol r tag
  for arm in wf0_least wf0_custom wf1_least wf1_custom; do
    case "$arm" in
      wf0_least)  w=0; pol=least ;;
      wf0_custom) w=0; pol=custom ;;
      wf1_least)  w=1; pol=least ;;
      wf1_custom) w=1; pol=custom ;;
    esac
    for r in $(seq 1 "$REPS"); do
      tag="FinE44${E44_PREFIX:+_$E44_PREFIX}_${arm}_r${r}"
      echo "    运行 $tag (WF=$w policy=$pol 第 $r 次)"

      if ! engine_infer_ok; then
        echo "      -> 引擎推理不可用，跳过"; continue
      fi

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
      PREBLE_POLICY="$pol" PREBLE_FEED_HITS=1 \
      PREBLE_RUNTIMES="$ENG" \
        nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
        > "/tmp/${tag}_disp.log" 2>&1 &

      local ok=0 c
      for i in $(seq 1 40); do
        sleep 2
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
        [ "$c" = "200" ] && { ok=1; break; }
      done
      [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

      env CERES_PLAN_CACHE=0 CERES_WF_CACHE="$w" CERES_STEP_KEY=1 CERES_WF_SKEY=1 \
          CERES_LAS_EXIT=0 \
      BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
      TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
      CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
      CERES_TRANSPORT=direct \
      timeout 3000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
      echo "      -> exit=$?"
      grep -a '\[llm_stat\]' "/tmp/${tag}.log" 2>/dev/null | tail -1 | sed 's/^/      /'

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
    done
  done
  echo "########## E44 完成 ##########"
}


# ======================================================================
# E45：2 引擎配置（N=2）—— P0-3 的替代实验
#
# 为什么替代：13B/14B 模型本地没有（HF 缓存目录仅 12K、无权重），且不能联网下载；
# 两张 GPU 各已用 61GB，剩余 20GB 装不下 14B 权重（~28GB）。
#
# 替代逻辑：Preble 的 stealing 门槛是 50×num_gpus，我们的 GUARD_CAP 是每引擎容量，
# 二者都随 N 变化 ⇒ 把集群从 4 引擎缩到 2 引擎（只使用 8210/8211，
# 不停止 8212/8213，零风险），即可检验结论对引擎数的敏感性。
# ======================================================================
do_E45 () {
  local REPS=${REPS:-3}
  local DS="${E45_DS:-$PWD/data/datasets/colo_colo_sep.jsonl}"
  local TRACE="${E45_TRACE:-$PWD/data/traces/colo_colo_sep_4tps.csv}"
  local REQS="${E45_REQS:-48}"
  local BALPORT="${E30_BAL_PORT:-8280}"
  local ENG="http://127.0.0.1:8210/generate,http://127.0.0.1:8211/generate"
  local NENG=2

  export CERES_PROTECT_PORTS="${CERES_PROTECT_PORTS:-8210,8211,8212,8213}"

  echo "########## E45：2 引擎配置（N=$NENG）##########"

  local arm w pol r tag
  for arm in wf0_least wf0_custom wf1_least wf1_custom; do
    case "$arm" in
      wf0_least)  w=0; pol=least ;;
      wf0_custom) w=0; pol=custom ;;
      wf1_least)  w=1; pol=least ;;
      wf1_custom) w=1; pol=custom ;;
    esac
    for r in $(seq 1 "$REPS"); do
      tag="FinE45_${arm}_r${r}"
      echo "    运行 $tag (WF=$w policy=$pol N=$NENG 第 $r 次)"

      if ! engine_infer_ok; then
        echo "      -> 引擎推理不可用，跳过"; continue
      fi

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
      PREBLE_POLICY="$pol" PREBLE_FEED_HITS=1 \
      PREBLE_RUNTIMES="$ENG" \
        nohup "$PY" dispatch/preble_balancer.py --port "$BALPORT" \
        > "/tmp/${tag}_disp.log" 2>&1 &

      local ok=0 c
      for i in $(seq 1 40); do
        sleep 2
        c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${BALPORT}/health" 2>/dev/null)
        [ "$c" = "200" ] && { ok=1; break; }
      done
      [ "$ok" != "1" ] && { echo "      -> 派发器未就绪，跳过"; continue; }

      env CERES_PLAN_CACHE=0 CERES_WF_CACHE="$w" CERES_STEP_KEY=1 CERES_WF_SKEY=1 \
          CERES_LAS_EXIT=0 \
      BASE=8210 N=$NENG SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT="$BALPORT" \
      TAG="$tag" MODE=wf DATASET="$DS" TRACE="$TRACE" REQS="$REQS" \
      CONC="${CONC:-64}" MAX_TOKENS="${E30_MAX_TOKENS:-128}" \
      CERES_TRANSPORT=direct \
      timeout 3000 bash Kairos/serving/run_trace.sh > "/tmp/${tag}.log" 2>&1
      echo "      -> exit=$?"
      grep -a '\[llm_stat\]' "/tmp/${tag}.log" 2>/dev/null | tail -1 | sed 's/^/      /'

      pkill -9 -f 'dispatch/preble_balancer.py' 2>/dev/null
      sleep 2
      engine_infer_ok > /dev/null 2>&1 || echo "      !! 本臂后引擎不可推理"
    done
  done
  echo "########## E45 完成 ##########"
}

case "$PHASE" in
  A) do_A ;;
  A2) do_A2 ;;
  A3) do_A3 ;;
  REPRO) do_REPRO ;;
  D4) do_D4 ;;
  B) do_B ;;
  D) do_D ;;
  E) do_E ;;
  E2) do_E2 ;;
  LTS) do_LTS ;;
  FACT) do_FACT ;;
  E3) do_E3 ;;
  E4) do_E4 ;;
  E5) do_E5 ;;
  E6) do_E6 ;;
  E7) do_E7 ;;
  E8) do_E8 ;;
  E9) do_E9 ;;
  E10) do_E10 ;;
  E11) do_E11 ;;
  E12) do_E12 ;;
  E13) do_E13 ;;
  E14) do_E14 ;;
  E15) do_E15 ;;
  E16) do_E16 ;;
  E17) do_E17 ;;
  E18) do_E18 ;;
  E19) do_E19 ;;
  E20) do_E20 ;;
  E21) do_E21 ;;
  E30) do_E30 ;;
  E31) do_E31 ;;
  E32) do_E32 ;;
  E33) do_E33 ;;
  E34) do_E34 ;;
  E35) do_E35 ;;
  E36) do_E36 ;;
  E37) do_E37 ;;
  E38) do_E38 ;;
  E39) do_E39 ;;
  E40) do_E40 ;;
  E41) do_E41 ;;
  E42) do_E42 ;;
  E43) do_E44 ;;
  E44) do_E44 ;;
  E45) do_E45 ;;
  ALL) do_A; do_B; do_E; do_D ;;
  *) echo "未知阶段: $PHASE"; exit 1 ;;
esac

echo
echo "=== 汇总 ==="
$PY - <<'PY'
import glob, io, os, re, statistics
rows = {}
for d in sorted(glob.glob("${CERES_ROOT}/e2e/Fin*")):
    sp = os.path.join(d, "summary.txt")
    if not os.path.exists(sp):
        continue
    txt = io.open(sp, encoding="utf-8", errors="replace").read()
    m = re.search(r"\[ALL \] n=\d+ wmean=([\d.]+)s", txt)
    if not m:
        m2 = re.search(r"mean=([\d.]+)s p50=([\d.]+)s p90=([\d.]+)s p99=([\d.]+)s", txt)
        if m2:
            key = re.sub(r"_r\d+.*", "", os.path.basename(d))
            rows.setdefault(key, []).append(float(m2.group(1)))
        continue
    key = re.sub(r"_r\d+.*", "", os.path.basename(d))
    rows.setdefault(key, []).append(float(m.group(1)))
for k in sorted(rows):
    v = rows[k]
    print(f"  {k:<22} n={len(v)} 中位={statistics.median(v):.3f}s "
          f"范围=[{min(v):.3f}, {max(v):.3f}]")
PY

pkill -9 -f "kafka.Kafka" 2>/dev/null
echo "=== 完成 ==="
