#!/usr/bin/env bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 集群一键：起 N 个引擎 → balancer → orchestrator → 跑两组对照（direct / orchestrator）。
#
# 用法：bash serving/run_cluster.sh [N_ENGINES] [DATASET] [COUNT] [RATE]
#   N_ENGINES  默认 4（每卡一个）
#   DATASET    默认 data/gsm8k_200_clean.jsonl
#   COUNT      默认 100
#   RATE       默认 4
set -uo pipefail

N="${1:-4}"
DATASET="${2:-data/gsm8k_200_clean.jsonl}"
COUNT="${3:-100}"
RATE="${4:-4}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

PY="${VENV_PY:-${CERES_PY:-${CERES_ROOT}/venv/bin/python}}"
BACKEND="${BACKEND:-vllm}"
export CERES_MODEL="${CERES_MODEL:-<MODEL_DIR>"
# triton 会在运行时用 gcc 编译 driver.c，需要 Python.h / cuda.h
INC="${CERES_INC:-${CERES_ROOT}/runtime/pyinclude}"
TRITON_INC="${CERES_TRITON_INC:-${CERES_ROOT}/venv/lib/python3.12/site-packages/triton/backends/nvidia/include}"
export CPATH="$INC:$INC/python3.12:$INC/x86_64-linux-gnu/python3.12:$TRITON_INC"
BASE=8010
OUT="runs/$(date +%m%d_%H%M)"
mkdir -p "$OUT"

echo "[1/5] 检查 GPU"
nvidia-smi --query-gpu=index,memory.used --format=csv,noheader | head -"$N"

echo "[2/5] 起 $N 个引擎（$PY backend=$BACKEND model=$CERES_MODEL）"
PIDS=()
for i in $(seq 0 $((N-1))); do
  port=$((BASE+i))
  CUDA_VISIBLE_DEVICES=$i nohup "$PY" runtime/engine.py --port "$port" \
      --backend "$BACKEND" --max-num-seqs 4 > "$OUT/engine_$port.log" 2>&1 &
  PIDS+=($!)
done
echo "  pids: ${PIDS[*]}"

echo "[3/5] 等引擎就绪（最多 8 分钟）"
for i in $(seq 1 96); do
  ok=0
  for j in $(seq 0 $((N-1))); do
    code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 "http://127.0.0.1:$((BASE+j))/health" || true)
    [ "$code" = "200" ] && ok=$((ok+1))
  done
  [ "$ok" -ge "$N" ] && { echo "  ready $ok/$N"; break; }
  sleep 5
done

ENGINES=$(for j in $(seq 0 $((N-1))); do printf "http://127.0.0.1:%d," $((BASE+j)); done | sed 's/,$//')
echo "[4/5] balancer + orchestrator（engines=$ENGINES）"
nohup "$PY" dispatch/balancer.py --port 8080 --engines "$ENGINES" --seq-cap 4 \
    --dispatch dualmaps > "$OUT/balancer.log" 2>&1 &
BPID=$!
nohup "$PY" dispatch/orchestrator.py --port 8081 --balancer http://127.0.0.1:8080 \
    --designer rule > "$OUT/orchestrator.log" 2>&1 &
OPID=$!
sleep 3

echo "[5/5] 跑对照"
WARM="${WARMUP:-6}"
"$PY" serving/frontend.py --dataset "$DATASET" --count "$COUNT" --rate "$RATE" \
    --warmup "$WARM" --mode direct --out "$OUT/direct.json"
"$PY" serving/frontend.py --dataset "$DATASET" --count "$COUNT" --rate "$RATE" \
    --warmup "$WARM" --mode orchestrator --orchestrator http://127.0.0.1:8081 --out "$OUT/orch.json"

curl -s http://127.0.0.1:8080/stats; echo
curl -s http://127.0.0.1:8081/stats; echo

echo "[cleanup]"
kill $BPID $OPID 2>/dev/null || true
for p in "${PIDS[@]}"; do kill $p 2>/dev/null || true; done
sleep 2
for p in "${PIDS[@]}"; do kill -9 $p 2>/dev/null || true; done
echo "[done] 结果在 $OUT"