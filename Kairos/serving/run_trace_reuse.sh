#!/usr/bin/env bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 说明见文档
#   TRACE=${CERES_ROOT}/trace_8rps_60.csv \
#   DATASET=data/qa_60.jsonl MODE=orchestrator TAG=ours_orch \
#   GPUS=0,1,2,3 bash serving/run_trace.sh
#
# 说明见文档

TRACE="${TRACE:?闇瑕?TRACE=/path/to/trace.csv}"
DATASET="${DATASET:?闇瑕?DATASET=data/xxx.jsonl}"
MODE="${MODE:-direct}"
# 量化精度：fp8 能让解码快 40% 左右（200 题质量复核 127/200 vs 125/200）
export CERES_QUANT="${CERES_QUANT:-fp8}"
# ---- 冻结的共享配置（与基线 run_e2e.sh 完全一致）----
export CERES_SPEC="${CERES_SPEC:-ngram}"
export CERES_SPEC_TOKENS="${CERES_SPEC_TOKENS:-4}"
export MAX_MODEL_LEN="${MAX_MODEL_LEN:-8192}"
export MAX_SEQS="${MAX_SEQS:-8}"
export GPU_UTIL="${GPU_UTIL:-0.85}"
# ------------------------------------------------------
TAG="${TAG:-ours_$(date +%H%M)}"
GPUS="${GPUS:-0,1,2,3}"
N="${N:-$(echo "$GPUS" | awk -F, '{print NF}')}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

PY="${VENV_PY:-${CERES_PY:-${CERES_ROOT}/venv/bin/python}}"
INC="${CERES_INC:-${CERES_ROOT}/runtime/pyinclude}"
TRITON_INC="${CERES_TRITON_INC:-${CERES_ROOT}/venv/lib/python3.12/site-packages/triton/backends/nvidia/include}"
export CPATH="$INC:$INC/python3.12:$INC/x86_64-linux-gnu/python3.12:$TRITON_INC"
export CERES_MODEL="${CERES_MODEL:-<MODEL_DIR>"

BASE=8010
OUT="${OUT_ROOT:-${CERES_ROOT}/e2e}/${TAG}_$(date +%H%M)"
mkdir -p "$OUT"
REQS=$(($(wc -l < "$TRACE") - 1))

# 说明见文档
wait_quiet () {
  local limit=${CERES_WAIT_QUIET:-5400} waited=0 busy
  while [ $waited -lt $limit ]; do
    busy=$(nvidia-smi --id="$GPUS" --query-gpu=memory.used,utilization.gpu \
           --format=csv,noheader,nounits | awk -F, '$1>1500 || $2>10 {c++} END {print c+0}')
    if [ "$busy" = "0" ]; then
      sleep 20
      busy=$(nvidia-smi --id="$GPUS" --query-gpu=memory.used,utilization.gpu \
             --format=csv,noheader,nounits | awk -F, '$1>1500 || $2>10 {c++} END {print c+0}')
      [ "$busy" = "0" ] && return 0
    fi
    sleep 30; waited=$((waited+30))
  done
  return 1
}

if [ "${CERES_SKIP_GPU_CHECK:-0}" = "1" ]; then
  echo "[skip] GPU check (CERES_SKIP_GPU_CHECK=1)  N=$N"
else
if ! wait_quiet; then
  echo "GPU_BUSY" > "$OUT/summary.txt"; echo "[skip] GPU_BUSY $OUT"; exit 3
fi
fi

# 等端口真正空出来：上一轮进程可能还没退干净，固定 sleep 不可靠
wait_ports_free () {
  local deadline=$(( $(date +%s) + ${CERES_WAIT_PORT:-180} ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    local busy=0
    for p in $(seq $BASE $((BASE+N-1))) 8080 8081; do
      ss -ltn 2>/dev/null | grep -q ":$p " && busy=1
    done
    [ "$busy" = "0" ] && return 0
    sleep 2
  done
  return 1
}

# ==== 引擎复用（CERES_REUSE_INFRA=1 时）====
_start_engines () {
    bash ${CERES_ROOT}/remote_cleanup.sh > /dev/null 2>&1
    pkill -9 -f "runtime/engine.py" 2>/dev/null
    pkill -9 -f "dispatch/balancer.py" 2>/dev/null
    pkill -9 -f "dispatch/orchestrator.py" 2>/dev/null
    if ! wait_ports_free; then
      echo "PORT_BUSY" > "$OUT/summary.txt"; echo "[skip] PORT_BUSY $OUT"; exit 4
    fi

    echo "[1/4] starting $N engines (GPU=$GPUS trace=$TRACE reqs=$REQS mode=$MODE)"
    GPU_ARR=(${GPUS//,/ })
    # 说明见文档
    IFS=, read -ra SEQ_ARR <<< "${MAX_SEQS:-8}"
    # 逐引擎 KV 预算（异构显存实验用），例如 CERES_KV_LIST="3000000000,3000000000,1200000000,1200000000"
    IFS=, read -ra KV_ARR <<< "${CERES_KV_LIST:-}"
    # 逐引擎精度（吞吐异构实验用）：CERES_QUANT_LIST="fp8,fp8,float16,float16"
    IFS=, read -ra QUANT_ARR <<< "${CERES_QUANT_LIST:-}"
    PIDS=()
    for i in $(seq 0 $((N-1))); do
      g=${GPU_ARR[$i]}
      port=$((BASE+i))
      if [ "${#SEQ_ARR[@]}" -gt 1 ]; then
        seq_i=${SEQ_ARR[$((i % ${#SEQ_ARR[@]}))]}
      else
        seq_i=${SEQ_ARR[0]}
      fi
      kv_i=""
      if [ "${#KV_ARR[@]}" -gt 0 ]; then
        kv_i=${KV_ARR[$((i % ${#KV_ARR[@]}))]}
      fi
      # 把逐引擎并发容量也传给 balancer（异构时按容量分配，而不是平分）
      if [ -z "${SEQ_CAPS_ACCUM:-}" ]; then SEQ_CAPS_ACCUM="$seq_i"; else SEQ_CAPS_ACCUM="$SEQ_CAPS_ACCUM,$seq_i"; fi
      quant_i="${CERES_QUANT:-}"
      if [ "${#QUANT_ARR[@]}" -gt 0 ] && [ -n "${QUANT_ARR[0]}" ]; then
        quant_i=${QUANT_ARR[$((i % ${#QUANT_ARR[@]}))]}
      fi
      # "none" 表示这个引擎不做量化（fp16）；空字符串在 bash 数组里会被丢掉
      if [ "$quant_i" = "none" ]; then quant_i=""; fi
      if [ "${BACKEND:-vllm}" = "vllm" ]; then
        CERES_QUANT="$quant_i" CERES_KV_BYTES="${kv_i:-${CERES_KV_BYTES:-}}" CUDA_VISIBLE_DEVICES=$g nohup "$PY" "${ENGINE_SHIM:-${CERES_ROOT}/runtime/vllm_api_server.py}" \
            --port "$port" --model "$CERES_MODEL" --dtype float16 \
            --max_num_seqs "$seq_i" --enable-chunked-prefill "" \
            --max-model-len "${MAX_MODEL_LEN:-8192}" --tensor-parallel-size 1 \
            --gpu-memory-utilization "${GPU_UTIL:-0.85}" > "$OUT/engine_$port.log" 2>&1 &
      else
        CUDA_VISIBLE_DEVICES=$g nohup "$PY" runtime/engine.py --port "$port" \
            --backend "${BACKEND}" --max-num-seqs "${MAX_SEQS:-8}" > "$OUT/engine_$port.log" 2>&1 &
      fi
      PIDS+=($!)
    done

    READY=0
    for i in $(seq 1 120); do
      ok=0
      for j in $(seq 0 $((N-1))); do
        code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 "http://127.0.0.1:$((BASE+j))/health" || true)
        [ "$code" = "200" ] && ok=$((ok+1))
      done
      if [ "$ok" -ge "$N" ]; then READY=1; echo "      ready $ok/$N"; break; fi
      sleep 5
    done

    # 引擎没全部起来就中止：否则前端会拿到一屏 500 而 summary 显示 mean=0.000
    if [ "$READY" != "1" ]; then
      echo "ENGINE_FAIL" > "$OUT/summary.txt"
      echo "[abort] engines not ready ($ok/$N) $OUT"
      bash ${CERES_ROOT}/remote_cleanup.sh > /dev/null 2>&1
      exit 5
    fi
}

_reuse_ok=0
if [ "${CERES_REUSE_INFRA:-0}" = "1" ]; then
  _ok=0
  for j in $(seq 0 $((N-1))); do
    code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 2 "http://127.0.0.1:$((BASE+j))/health" || true)
    [ "$code" = "200" ] && _ok=$((_ok+1))
  done
  if [ "$_ok" -ge "$N" ]; then
    _reuse_ok=1
    echo "[reuse] $N engines already healthy -> skip startup & warmup"
  fi
fi
if [ "$_reuse_ok" = "1" ]; then
  ENGINES=$(for j in $(seq 0 $((N-1))); do printf "http://127.0.0.1:%d," $((BASE+j)); done | sed 's/,$//')
  if [ -n "${CERES_EXTRA_ENGINES:-}" ]; then ENGINES="$ENGINES,$CERES_EXTRA_ENGINES"; fi
else
  _start_engines
fi

# 运行期 GPU 采样：共租户可能在预热之后才进来，只看预热前的显存不够
GPU_SAMPLER_PID=""
if [ "${CERES_GPU_SAMPLE:-1}" = "1" ]; then
  (
    echo "ts,gpu0,gpu1,gpu2,gpu3"
    while true; do
      ts=$(date +%s)
      vals=$(nvidia-smi --query-gpu=index,memory.used --format=csv,noheader,nounits \
             | awk -F, '{printf "%s\t", $2}' | tr -d ' ')
      echo "$ts,$vals"
      sleep 2
    done
  ) > "$OUT/gpu_trace.csv" 2>/dev/null &
  GPU_SAMPLER_PID=$!
fi

echo "[2/4] warmup"
if [ "${_reuse_ok:-0}" != "1" ]; then
for j in $(seq 0 $((N-1))); do
  curl -s -m 300 -X POST "http://127.0.0.1:$((BASE+j))/generate" \
    -H 'Content-Type: application/json' \
    -d '{"prompt":"hi","max_tokens":2,"temperature":0}' > "$OUT/warm_$((BASE+j)).json"
done
else
  echo "      [reuse] skip warmup"
fi
nvidia-smi --query-gpu=index,memory.used --format=csv,noheader | tee "$OUT/gpu_after_warmup.txt"

ENGINES=$(for j in $(seq 0 $((N-1))); do printf "http://127.0.0.1:%d," $((BASE+j)); done | sed 's/,$//')
# 额外引擎（远程/本机异构实验用，不由本脚本启动）：CERES_EXTRA_ENGINES="http://127.0.0.1:18010"
if [ -n "${CERES_EXTRA_ENGINES:-}" ]; then
  if [ -n "$ENGINES" ]; then
    ENGINES="$ENGINES,$CERES_EXTRA_ENGINES"
  else
    ENGINES="$CERES_EXTRA_ENGINES"
  fi
fi
echo "[3/4] balancer + orchestrator"
# 兜底：如果 8080/8081 仍被占用（上一轮异常退出留下），按端口杀掉再启动
free_port_8080() {
  for p in 8080 8081; do
    local pid
    pid=$(ss -ltnp 2>/dev/null | grep ":$p " | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2)
    if [ -n "$pid" ]; then
      echo "[warn] port $p held by pid $pid, killing"
      kill -9 "$pid" 2>/dev/null || true
    fi
  done
  sleep 1
}
free_port_8080

CERES_SEQ_CAPS="${SEQ_CAPS_ACCUM:-}" nohup "$PY" dispatch/balancer.py --port 8080 --engines "$ENGINES" --seq-cap "${SEQ_CAP:-4}" \
    --aging "${AGING:-0}" \
    --dispatch "${DISPATCH:-dualmaps}" > "$OUT/balancer.log" 2>&1 &
BPID=$!
# Kafka 通路（与基线同构的消息传递）：CERES_TRANSPORT=kafka 时启调度进程
if [ "${CERES_TRANSPORT:-direct}" = "kafka" ]; then
  pkill -9 -f "transport/kafka/worker.py" 2>/dev/null
  nohup "$PY" "${CERES_ROOT}/transport/kafka/worker.py" --balancer http://127.0.0.1:8080 \
    --broker 127.0.0.1:9092 > "$OUT/kafka_worker.log" 2>&1 &
  echo "[kafka] dispatch worker started"
  sleep 3
fi
nohup "$PY" dispatch/orchestrator.py --port 8081 --balancer http://127.0.0.1:8080 \
    --designer "${DESIGNER:-rule}" --max-stages "${ORCH_STAGES:-4}" \
    --budget "${ORCH_BUDGET:-8}" > "$OUT/orchestrator.log" 2>&1 &
OPID=$!
sleep 3

echo "[4/4] 鍥炴斁 trace"
# 说明见文档
for j in $(seq 0 $((N-1))); do
  curl -s -m 10 "http://127.0.0.1:$((BASE+j))/metrics" > "$OUT/metrics_before_$((BASE+j)).txt"
done
T_RUN_START=$(date +%s.%N)
EXTRA=""
[ "$MODE" = "orchestrator" ] && EXTRA="--orchestrator http://127.0.0.1:8081"
# ---- co-location mode (Kairos experiment B) ----
# COLO_SPECS="qa=data/qa_60.jsonl:60:8;ma=data/ma150.jsonl:150:8"
if [ -n "${COLO_SPECS:-}" ]; then
  echo "[colo] multi-app co-location: $COLO_SPECS"
  _pids=""
  IFS=';' read -ra _apps <<< "$COLO_SPECS"
  for _app in "${_apps[@]}"; do
    _name="${_app%%=*}"
    _rest="${_app#*=}"
    _ds="${_rest%%:*}"
    _rest2="${_rest#*:}"
    _cnt="${_rest2%%:*}"
    _rate="${_rest2#*:}"
    echo "[colo]   $_name <- $_ds (n=$_cnt, ${_rate}/s)"
    "$PY" serving/frontend.py --dataset "$_ds" --count "$_cnt" --rate "$_rate" \
        --mode "$MODE" --balancer http://127.0.0.1:8080 \
        --max-tokens "${MAX_TOKENS:-256}" --concurrency "${CONC:-64}" \
        --out "$OUT/colo_${_name}.json" > "$OUT/colo_${_name}.log" 2>&1 &
    _pids="$_pids $!"
  done
  wait $_pids
  echo "[colo] all apps finished"
  "$PY" - "$OUT" <<'PYEOF' | tee "$OUT/summary.txt"
import glob, json, os, sys
out = sys.argv[1]
rows = []
for p in sorted(glob.glob(os.path.join(out, "colo_*.json"))):
    try:
        d = json.load(open(p, encoding="utf-8"))
    except Exception:
        continue
    name = os.path.basename(p)[5:-5]
    durs = sorted(x["duration"] for x in d if x.get("duration") is not None)
    if not durs:
        continue
    n = len(durs)
    pct = lambda q: durs[min(n - 1, int(q * n))]
    rows.append((name, n, sum(durs) / n, pct(0.9), pct(0.99),
                 100.0 * sum(1 for x in d if x.get("correct")) / n))
allp = sum(r[1] for r in rows)
for name, n, mean, p90, p99, acc in rows:
    print(f"[{name}] n={n} mean={mean:.3f}s p90={p90:.3f}s p99={p99:.3f}s acc={acc:.1f}%")
if rows:
    wmean = sum(r[2] * r[1] for r in rows) / max(1, allp)
    print(f"[ALL ] n={allp} wmean={wmean:.3f}s apps={len(rows)}")
PYEOF
  exit 0
fi
# ---- end co-location ----

"$PY" serving/frontend.py --dataset "$DATASET" --count "$REQS" --trace "$TRACE" \
    --mode "$MODE" --balancer http://127.0.0.1:8080 $EXTRA \
    --max-tokens "${MAX_TOKENS:-256}" --concurrency "${CONC:-64}" \
    --out "$OUT/$MODE.json" > "$OUT/frontend.log" 2>&1

T_RUN_END=$(date +%s.%N)
for j in $(seq 0 $((N-1))); do
  curl -s -m 10 "http://127.0.0.1:$((BASE+j))/metrics" > "$OUT/metrics_after_$((BASE+j)).txt"
done
echo "$T_RUN_START $T_RUN_END" > "$OUT/run_seconds.txt"

"$PY" - "$OUT/$MODE.json" "$REQS" <<'PYEOF' | tee "$OUT/summary.txt"
import json, sys
p, reqs = sys.argv[1], sys.argv[2]
try:
    d = json.load(open(p))
except Exception as e:
    print("no records:", e); raise SystemExit
durs = sorted(x["duration"] for x in d if x.get("duration") is not None)
n = len(durs)
def pct(q):
    return durs[min(n - 1, int(q * n))] if n else float("nan")
acc = 100.0 * sum(1 for x in d if x.get("correct")) / max(1, n)
print("records=%d expected=%s done_ids=%d" % (n, reqs, n))
print("mean=%.3fs p50=%.3fs p90=%.3fs p99=%.3fs max=%.3fs" % (
    sum(durs) / max(1, n), pct(0.5), pct(0.9), pct(0.99), durs[-1] if n else 0))
print("acc=%.1f%%" % acc)
PYEOF

# 记录 balancer 的派发统计（主选/退让/RR/偏离）
curl -s -m 5 "http://127.0.0.1:8080/stats" > "$OUT/bal_stats.json" 2>/dev/null || true

echo "[cleanup]"
kill $BPID $OPID 2>/dev/null || true
for p in "${PIDS[@]}"; do kill -9 $p 2>/dev/null || true; done
sleep 1
# 说明见文档
bash ${CERES_ROOT}/remote_cleanup.sh > "$OUT/cleanup.log" 2>&1 || true
[ -n "$GPU_SAMPLER_PID" ] && kill $GPU_SAMPLER_PID 2>/dev/null
echo "[done] $OUT"