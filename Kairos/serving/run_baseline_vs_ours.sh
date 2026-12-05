#!/usr/bin/env bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 基线 Kairos vs 我们的系统（同一批数据、同一批引擎）
#   基线：单轮流水线（一次调用）+ 最少负载派发（轮询近似）+ 统一签名 → 实际等价 FCFS
#   我们：动态编排 + DualMap 派发 + 早退
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

PY="${VENV_PY:-${CERES_PY:-${CERES_ROOT}/venv/bin/python}}"
export CERES_MODEL="${CERES_MODEL:-<MODEL_DIR>"
INC="${CERES_INC:-${CERES_ROOT}/runtime/pyinclude}"
TRITON_INC="${CERES_TRITON_INC:-${CERES_ROOT}/venv/lib/python3.12/site-packages/triton/backends/nvidia/include}"
export CPATH="$INC:$INC/python3.12:$INC/x86_64-linux-gnu/python3.12:$TRITON_INC"
N="${N:-4}"
DATASET="${DATASET:-data/mixed_200_eval.jsonl}"
COUNT="${COUNT:-200}"
RATE="${RATE:-8}"
BASE=8010
OUT="runs/cmp_$(date +%m%d_%H%M)"
mkdir -p "$OUT"

echo "[1/4] 起 $N 个引擎"
PIDS=()
for i in $(seq 0 $((N-1))); do
  port=$((BASE+i))
  CUDA_VISIBLE_DEVICES=$i nohup "$PY" runtime/engine.py --port "$port" \
      --backend vllm --max-num-seqs 4 > "$OUT/engine_$port.log" 2>&1 &
  PIDS+=($!)
done
for i in $(seq 1 60); do
  ok=0
  for j in $(seq 0 $((N-1))); do
    code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 "http://127.0.0.1:$((BASE+j))/health" || true)
    [ "$code" = "200" ] && ok=$((ok+1))
  done
  [ "$ok" -ge "$N" ] && { echo "  ready $ok/$N"; break; }
  sleep 5
done
ENGINES=$(for j in $(seq 0 $((N-1))); do printf "http://127.0.0.1:%d," $((BASE+j)); done | sed 's/,$//')

wait_http() {  # $1=url  $2=最大秒数
  for _ in $(seq 1 "${2:-60}"); do
    code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 "$1" || true)
    [ "$code" = "200" ] && return 0
    sleep 1
  done
  return 1
}

echo "[1.5/4] 预热引擎（触发 vLLM 加载）"
for j in $(seq 0 $((N-1))); do
  for attempt in 1 2 3; do
    out=$(curl -s --max-time 240 -X POST "http://127.0.0.1:$((BASE+j))/generate" \
      -H "Content-Type: application/json" \
      -d '{"prompt":"hello","max_tokens":8}' || true)
    case "$out" in
      *'"text"'*) break ;;
      *) echo "  engine $((BASE+j)) warmup retry $attempt"; sleep 10 ;;
    esac
  done
done
echo "  预热完成"

echo "[2/4] 基线：单轮 + 最少负载派发"
nohup "$PY" dispatch/balancer.py --port 8080 --engines "$ENGINES" --seq-cap 4 \
    --dispatch least > "$OUT/balancer_base.log" 2>&1 &
BP=$!
wait_http http://127.0.0.1:8080/stats 30 || echo "  balancer not ready"
"$PY" serving/frontend.py --dataset "$DATASET" --count "$COUNT" --rate "$RATE" \
    --warmup 4 --mode direct --out "$OUT/baseline.json"
curl -s http://127.0.0.1:8080/stats > "$OUT/stats_base.json"; echo
kill $BP 2>/dev/null || true
sleep 3

echo "[3/4] 我们：动态编排 + DualMap"
nohup "$PY" dispatch/balancer.py --port 8090 --engines "$ENGINES" --seq-cap 4 \
    --dispatch dualmaps > "$OUT/balancer_ours.log" 2>&1 &
BP=$!
wait_http http://127.0.0.1:8090/stats 30 || { echo "  balancer(ours) not ready"; tail -5 "$OUT/balancer_ours.log"; }
nohup "$PY" dispatch/orchestrator.py --port 8091 --balancer http://127.0.0.1:8090 \
    --designer rule > "$OUT/orchestrator.log" 2>&1 &
OP=$!
wait_http http://127.0.0.1:8091/stats 30 || { echo "  orchestrator not ready"; tail -5 "$OUT/orchestrator.log"; }
"$PY" serving/frontend.py --dataset "$DATASET" --count "$COUNT" --rate "$RATE" \
    --warmup 4 --mode orchestrator --orchestrator http://127.0.0.1:8091 \
    --out "$OUT/ours.json"
curl -s http://127.0.0.1:8090/stats > "$OUT/stats_ours.json"; echo
curl -s http://127.0.0.1:8091/stats > "$OUT/stats_orch.json"; echo

echo "[4/4] 清理"
kill $BP $OP 2>/dev/null || true
for p in "${PIDS[@]}"; do kill $p 2>/dev/null || true; done
sleep 3
for p in "${PIDS[@]}"; do kill -9 $p 2>/dev/null || true; done
echo "[done] $OUT"