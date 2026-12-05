#!/usr/bin/env bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 派发对照（饱和负载）：memory（预测显存） / dualmaps+struct / dualmaps+struct+rid
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
PY="${VENV_PY:-${CERES_PY:-${CERES_ROOT}/venv/bin/python}}"
N=4; DATASET="${DATASET:-data/mixed_200_eval.jsonl}"; COUNT=200; RATE="${RATE:-24}"; CONC="${CONC:-32}"; BASE=8010
OUT="runs/disp_$(date +%m%d_%H%M)"; mkdir -p "$OUT"
export CERES_MODEL="${CERES_MODEL:-<MODEL_DIR>"
INC=${CERES_ROOT}/runtime/pyinclude
export CPATH="$INC:$INC/python3.12:$INC/x86_64-linux-gnu/python3.12:${CERES_ROOT}/venv/lib/python3.12/site-packages/triton/backends/nvidia/include"

wait_http() { for _ in $(seq 1 "${2:-30}"); do c=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 "$1" || true); [ "$c" = "200" ] && return 0; sleep 1; done; return 1; }

PIDS=()
for i in $(seq 0 $((N-1))); do
  CUDA_VISIBLE_DEVICES=$i nohup "$PY" runtime/engine.py --port $((BASE+i)) --backend vllm --max-num-seqs 4 > "$OUT/engine_$((BASE+i)).log" 2>&1 &
  PIDS+=($!)
done
ENGINES=$(for j in $(seq 0 $((N-1))); do printf "http://127.0.0.1:%d," $((BASE+j)); done | sed 's/,$//')
for j in $(seq 0 $((N-1))); do
  for a in 1 2 3; do
    o=$(curl -s --max-time 240 -X POST "http://127.0.0.1:$((BASE+j))/generate" -H "Content-Type: application/json" -d '{"prompt":"hi","max_tokens":8}' || true)
    case "$o" in *'"text"'*) break;; *) sleep 10;; esac
  done
done
echo "engines ready"

run_arm () {  # $1=名字 $2=dispatch $3=key $4=port
  echo "=== arm $1 (dispatch=$2 key=$3)"
  nohup "$PY" dispatch/balancer.py --port "$4" --engines "$ENGINES" --seq-cap 4 \
      --dispatch "$2" --dispatch-key "$3" > "$OUT/bal_$1.log" 2>&1 &
  local bp=$!
  wait_http "http://127.0.0.1:$4/stats" 30
  "$PY" serving/frontend.py --dataset "$DATASET" --count "$COUNT" --rate "$RATE" \
      --warmup 4 --concurrency "$CONC" --mode direct \
      --balancer "http://127.0.0.1:$4" --out "$OUT/$1.json"
  curl -s "http://127.0.0.1:$4/stats" > "$OUT/stats_$1.json"; echo
  kill $bp 2>/dev/null || true
  sleep 2
}

run_arm memory    memory   struct     8080
run_arm dualmap_s dualmaps struct     8081
run_arm dualmap_r dualmaps struct+rid 8082

for p in "${PIDS[@]}"; do kill $p 2>/dev/null || true; done
sleep 3; for p in "${PIDS[@]}"; do kill -9 $p 2>/dev/null || true; done
echo "[done] $OUT"