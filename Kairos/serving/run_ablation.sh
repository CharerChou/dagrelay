#!/usr/bin/env bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 消融：只跑两个缺的配置（派发与编排的交叉）
#   B = direct + dualmaps（只换派发）
#   C = orchestrator + least（只换派发，保留编排）
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
PY="${VENV_PY:-${CERES_PY:-${CERES_ROOT}/venv/bin/python}}"
N=4; DATASET="${DATASET:-data/mixed_200_eval.jsonl}"; COUNT=200; RATE=8; BASE=8010
OUT="runs/abl_$(date +%m%d_%H%M)"; mkdir -p "$OUT"
export CERES_MODEL="${CERES_MODEL:-<MODEL_DIR>"
INC=${CERES_ROOT}/runtime/pyinclude
export CPATH="$INC:$INC/python3.12:$INC/x86_64-linux-gnu/python3.12:${CERES_ROOT}/venv/lib/python3.12/site-packages/triton/backends/nvidia/include"

wait_http() { for _ in $(seq 1 "${2:-30}"); do c=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 "$1" || true); [ "$c" = "200" ] && return 0; sleep 1; done; return 1; }

echo "[1/4] engines"
PIDS=()
for i in $(seq 0 $((N-1))); do
  CUDA_VISIBLE_DEVICES=$i nohup "$PY" runtime/engine.py --port $((BASE+i)) --backend vllm --max-num-seqs 4 > "$OUT/engine_$((BASE+i)).log" 2>&1 &
  PIDS+=($!)
done
ENGINES=$(for j in $(seq 0 $((N-1))); do printf "http://127.0.0.1:%d," $((BASE+j)); done | sed 's/,$//')
for j in $(seq 0 $((N-1))); do for a in 1 2 3; do o=$(curl -s --max-time 240 -X POST "http://127.0.0.1:$((BASE+j))/generate" -H "Content-Type: application/json" -d '{"prompt":"hi","max_tokens":8}' || true); case "$o" in *'"text"'*) break;; *) sleep 10;; esac; done; done
echo "  warm done"

echo "[2/4] B: direct + dualmaps"
nohup "$PY" dispatch/balancer.py --port 8080 --engines "$ENGINES" --seq-cap 4 --dispatch dualmaps > "$OUT/b_b.log" 2>&1 & BP=$!
wait_http http://127.0.0.1:8080/stats 30
"$PY" serving/frontend.py --dataset "$DATASET" --count "$COUNT" --rate "$RATE" --warmup 4 --mode direct --out "$OUT/B.json"
kill $BP 2>/dev/null; sleep 3

echo "[3/4] C: orchestrator + least"
nohup "$PY" dispatch/balancer.py --port 8090 --engines "$ENGINES" --seq-cap 4 --dispatch least > "$OUT/c_b.log" 2>&1 & BP=$!
wait_http http://127.0.0.1:8090/stats 30
nohup "$PY" dispatch/orchestrator.py --port 8091 --balancer http://127.0.0.1:8090 --designer rule > "$OUT/c_o.log" 2>&1 & OP=$!
wait_http http://127.0.0.1:8091/stats 30
"$PY" serving/frontend.py --dataset "$DATASET" --count "$COUNT" --rate "$RATE" --warmup 4 --mode orchestrator --orchestrator http://127.0.0.1:8091 --out "$OUT/C.json"

echo "[4/4] cleanup"
kill $BP $OP 2>/dev/null || true
for p in "${PIDS[@]}"; do kill $p 2>/dev/null || true; done
sleep 3; for p in "${PIDS[@]}"; do kill -9 $p 2>/dev/null || true; done
echo "[done] $OUT"