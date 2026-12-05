#!/usr/bin/env bash
# ============================================================================
#  scripts/start_engines.sh —— 顺序启动 NENG 个 vLLM 引擎
#
#  为什么必须"顺序"：并发启动时多个引擎同时探测显存 ⇒ OOM。
#  为什么等 "serving <port>"：/health 200 不代表能推理（外层 shim 活着、内层已死）。
# ============================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$HERE/../env.sh"
cd "$CERES_ROOT" || exit 1

LOG="$CERES_ROOT/e2e/_engines"
mkdir -p "$LOG"

for i in $(seq 0 $((NENG-1))); do
  port=$((CERES_ENG_BASE+i))
  gpu=$((i / 2))                       # 每张卡 2 个引擎
  if [ "$gpu" -ge "$NGPU" ]; then gpu=$((NGPU-1)); fi
  lf="$LOG/engine_$port.log"

  if curl -s -o /dev/null -w '%{http_code}' --max-time 1 "http://127.0.0.1:$port/health" 2>/dev/null | grep -q 200; then
    echo "  [skip] :$port 已有服务"
    continue
  fi

  echo "  [start] :$port  GPU=$gpu  util=$GPU_UTIL  quant=$CERES_QUANT"
  CERES_QUANT="$CERES_QUANT" CUDA_VISIBLE_DEVICES=$gpu \
  nohup "$CERES_PY" "$CERES_ROOT/runtime/vllm_api_server.py" \
      --port "$port" --model "$CERES_MODEL" --dtype float16 \
      --max_num_seqs "$MAX_SEQS" --enable-chunked-prefill \
      --max-model-len "$MAX_MODEL_LEN" --tensor-parallel-size 1 \
      --gpu-memory-utilization "$GPU_UTIL" > "$lf" 2>&1 &

  # 等自己的日志出现 "serving <port>"（首次含 triton 冷编译，最多 900s）
  ok=0
  for _ in $(seq 1 180); do
    sleep 5
    if grep -q "serving $port" "$lf" 2>/dev/null; then ok=1; break; fi
    if ! kill -0 $! 2>/dev/null; then echo "     !! 进程退出，见 $lf"; break; fi
  done
  [ "$ok" = "1" ] && echo "     ready (: $port)" || echo "     !! 超时，见 $lf"
done

echo
echo "==== 引擎探针（真实推理，不只看 /health）===="
good=0
for i in $(seq 0 $((NENG-1))); do
  port=$((CERES_ENG_BASE+i))
  r=$(curl -s --max-time 90 -X POST "http://127.0.0.1:$port/generate" \
        -H 'Content-Type: application/json' \
        -d '{"prompt":"What is 2 + 2? Final answer:","max_tokens":8,"temperature":0.0}' 2>/dev/null)
  if echo "$r" | grep -qE '"completion_tokens": *[1-9]'; then
    echo "  ✅ :$port 可推理"
    good=$((good+1))
  else
    echo "  ❌ :$port 不可推理"
  fi
done
echo "  ⇒ $good/$NENG 可用"
[ "$good" = "$NENG" ] || exit 1
