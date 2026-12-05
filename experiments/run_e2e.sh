#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# Ceres baseline端到端：4 引擎预热 + trace 回放 + 结果/指标落盘 + 自动清理
# usage: TRACE=... TAG=... CERES_DISPATCH=memory|rr CERES_PRIO=fcfs|topo|kairos bash run_e2e.sh
BASE=${CERES_ROOT}
TRACE=${TRACE:-$BASE/trace_5.csv}
TAG=${TAG:-run}
ROOT=${ROOT:-$BASE/e2e}
REQS=$(($(wc -l < "$TRACE") - 1))
D=$ROOT/${TAG}_$(date +%H%M); mkdir -p "$D"

export PATH=$BASE/bin:$PATH
export PYTHONPATH=$BASE/baseline:$BASE/Ceres/Ceres-main
export CERES_MODEL=<MODEL_DIR>
export CERES_MAX_TOKENS=${CERES_MAX_TOKENS:-521216}
export CERES_PRED_T=${CERES_PRED_T:-2.0}
export CERES_DECODE_SLOP=${CERES_DECODE_SLOP:-75.0}
export CERES_TRACE=$TRACE
export CERES_DISPATCH=${CERES_DISPATCH:-memory}
export CERES_PRIO=${CERES_PRIO:-kairos}
export CERES_MAX_SEQS=${CERES_MAX_SEQS:-8}
export MAX_SEQS=${MAX_SEQS:-8}
export CERES_QUANT="${CERES_QUANT:-fp8}"
# ---- 冻结的共享配置（与我们的系统一致，任何对比都必须用这一组）----
# 依据：vLLM 的配置开关对所有系统一视同仁，不能只给自己开。
export CERES_SPEC="${CERES_SPEC:-ngram}"
export CERES_SPEC_TOKENS="${CERES_SPEC_TOKENS:-4}"
export CERES_CHUNKED_PREFILL="${CERES_CHUNKED_PREFILL:-1}"
export CERES_GPU_UTIL="${CERES_GPU_UTIL:-0.85}"
export CERES_MAX_MODEL_LEN="${CERES_MAX_MODEL_LEN:-8192}"
# ------------------------------------------------------------------
# 固定第五引擎（本机 3080 经隧道）；设为空可关闭
export CERES_EXTRA_ENGINES="${CERES_EXTRA_ENGINES-http://127.0.0.1:18010}"
export CERES_APP=${CERES_APP:-qa}
export CERES_KV_BYTES=${CERES_KV_BYTES:-}
INC=$BASE/pyinclude
export CPATH="$INC:$INC/python3.12:$INC/x86_64-linux-gnu/python3.12:$BASE/venv/lib/python3.12/site-packages/triton/backends/nvidia/include"
PY=$BASE/venv/bin/python

cleanup () { bash $BASE/remote_cleanup.sh > /dev/null 2>&1; sleep 2; }

# 用哪几张卡（共享集群上经常只有部分卡空闲）
DEVICES=${CERES_DEVICES:-0,1,2,3}
INST=$(echo "$DEVICES" | awk -F, '{print NF}')
export CERES_DEVICES=$DEVICES
PORT_END=$((8000 + INST - 1))

# 只检查自己要用的那几张卡：显存 >1500MiB 或利用率 >10% 就算被占。
wait_quiet () {
  local limit=${CERES_WAIT_QUIET:-5400} waited=0
  while [ $waited -lt $limit ]; do
    local busy
    busy=$(nvidia-smi --id="$DEVICES" --query-gpu=memory.used,utilization.gpu \
           --format=csv,noheader,nounits | awk -F, '$1>1500 || $2>10 {c++} END {print c+0}')
    if [ "$busy" = "0" ]; then
      sleep 20
      busy=$(nvidia-smi --id="$DEVICES" --query-gpu=memory.used,utilization.gpu \
             --format=csv,noheader,nounits | awk -F, '$1>1500 || $2>10 {c++} END {print c+0}')
      [ "$busy" = "0" ] && return 0
    fi
    sleep 30; waited=$((waited+30))
  done
  return 1
}

if ! wait_quiet; then
  echo "[skip] GPU_BUSY after waiting; $D"
  mkdir -p "$D"; echo "GPU_BUSY" > "$D/summary.txt"
  exit 3
fi

cleanup
echo "[1/5] backend up  trace=$TRACE reqs=$REQS tag=$TAG dispatch=$CERES_DISPATCH prio=$CERES_PRIO devices=$DEVICES"
# balancer.log 是追加写的：每轮先清空，否则派发分布会被历史运行污染
rm -f $BASE/baseline/logs/balancer.log
cd $BASE/baseline
nohup setsid bash -c "tail -f /dev/null | $PY run_backend.py" > $D/backend.log 2>&1 < /dev/null &

for i in $(seq 1 300); do
  grep -q "engines ready ${INST}/${INST}" $D/backend.log && break
  sleep 2
done
echo "      backend ready-marker: $(grep -c "engines ready ${INST}/${INST}" $D/backend.log)"
sleep 5

echo "[2/5] warmup $INST engines"
for port in $(seq 8000 $PORT_END); do
  t0=$(date +%s)
  curl -s -m 300 -X POST http://127.0.0.1:$port/generate \
    -H 'Content-Type: application/json' \
    -d '{"prompt":"hi","max_tokens":2,"temperature":0.0}' > $D/warm_$port.json
  echo "      $port $(($(date +%s)-t0))s $(head -c 60 $D/warm_$port.json)"
done
nvidia-smi --query-gpu=index,memory.used --format=csv,noheader | tee $D/gpu_after_warmup.txt
sleep 5

echo "[3/5] frontend replay"
cd $BASE/fe_root; rm -f data/msg_data_.json

# 运行期间每 2s 采一次引擎指标（跑完再抓只能看到终值，看不到峰值）
SAMPLER_PID=""
if [ "${CERES_SAMPLE_METRICS:-1}" = "1" ]; then
  (
    echo "ts,running,waiting,kv_usage,preemptions"
    while true; do
      line=""
      for port in $(seq 8000 $PORT_END); do
        m=$(curl -s -m 2 http://127.0.0.1:$port/metrics | tr -d '\r')
        r=$(echo "$m" | grep -m1 '^vllm:num_requests_running' | awk '{print $2}')
        w=$(echo "$m" | grep -m1 '^vllm:num_requests_waiting{' | awk '{print $2}')
        k=$(echo "$m" | grep -m1 '^vllm:kv_cache_usage_perc' | awk '{print $2}')
        p=$(echo "$m" | grep -m1 '^vllm:num_preemptions_total' | awk '{print $2}')
        line="$line${r:-0}/${w:-0}/${k:-0}/${p:-0} "
      done
      echo "$(date +%s),$line"
      sleep 2
    done
  ) > $D/metrics_trace.csv 2>/dev/null &
  SAMPLER_PID=$!
fi

nohup setsid bash -c "tail -f /dev/null | $PY $BASE/baseline/run_frontend.py" > $D/frontend.log 2>&1 < /dev/null &

echo "[4/5] wait for $REQS records"
LAST=0; STABLE=0
for i in $(seq 1 900); do
  sleep 3
  if [ -f data/msg_data_.json ]; then
    N=$(grep -c msg_id data/msg_data_.json || true)
  else
    N=0
  fi
  if [ "$N" = "$LAST" ]; then STABLE=$((STABLE+1)); else STABLE=0; fi
  LAST=$N
  if [ "$N" -ge "$REQS" ]; then break; fi
  if [ "$STABLE" -ge 30 ]; then echo "      stalled at $N"; break; fi
done
echo "      records=$LAST"

# 采样器在 [3/5] 启动，这里停掉；再补一次终值快照
[ -n "$SAMPLER_PID" ] && kill $SAMPLER_PID 2>/dev/null
SAMPLER_PID=""

# 引擎侧真实指标（vLLM 官方 /metrics，经适配层转发）
for port in $(seq 8000 $PORT_END); do
  curl -s -m 10 http://127.0.0.1:$port/metrics > $D/metrics_$port.txt
done
grep -hE 'vllm:(num_preemptions_total|num_requests_waiting|kv_cache_usage_perc|num_requests_running)' \
  $D/metrics_*.txt | sed 's/{[^}]*}//' | awk '{a[$1]+=$2} END {for (k in a) printf "%s %.1f\n", k, a[k]}' \
  | sort | tee $D/engine_metrics.txt

cp data/msg_data_.json $D/msg_data.json 2>/dev/null
cp $BASE/baseline/logs/balancer.log $D/balancer.log 2>/dev/null

echo "[5/5] summarize + cleanup"
$PY - "$D/msg_data.json" "$REQS" <<'EOF' | tee $D/summary.txt
import json, sys, collections, re
p, reqs = sys.argv[1], sys.argv[2]
try:
    d = json.load(open(p))
except Exception as e:
    print("no records:", e); raise SystemExit
durs = [r["duration"] for r in d if r.get("duration") is not None]
acts = collections.Counter()
for r in d:
    for a in (r.get("action_timing") or []):
        m = re.search(r"send to (\w+)", str(a))
        if m: acts[m.group(1)] += 1
s = sorted(durs)
def pct(q):
    if not s: return float('nan')
    return s[min(len(s)-1, int(q*len(s)))]
print("records=%d expected=%s done_ids=%d" % (len(d), reqs, len(set(r["msg_id"] for r in d))))
if durs:
    print("mean=%.3fs p50=%.3fs p90=%.3fs p99=%.3fs max=%.3fs" % (
        sum(durs)/len(durs), pct(0.5), pct(0.9), pct(0.99), max(durs)))
print("stages:", dict(acts))
EOF

echo "sel_crash=$(grep -c 'sel. CRASH' $D/backend.log || true)"
cleanup
echo "[done] $D"
