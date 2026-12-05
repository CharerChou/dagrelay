#!/usr/bin/env bash
# ============================================================================
#  ceres_portable / env.sh
#  —— **这是你唯一需要修改的文件**
#
#  用法：先改这里，再 `source env.sh`（或直接用 ./run.sh，它会自动 source）
# ============================================================================

# ---- 项目根（一般不用改，自动取本文件所在目录）----
export CERES_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---- Python 解释器：指向装了 requirements.txt 的 venv ----
#   默认 <包根>/venv/bin/python；若你用 conda 或系统 python，改这一行
export CERES_PY="${CERES_PY:-$CERES_ROOT/venv/bin/python}"

# ---- 模型路径（**必改**）----
#   需与引擎实际加载的模型一致；preble_boot.py 也用它做 tokenizer
export CERES_MODEL="${CERES_MODEL:-/path/to/Llama-3-8B-Instruct}"

# ---- 跳过后端"慢机 8014"（E30~E39 全部不需要它）----
export CERES_DRYRUN=1

# ---- 端口（默认值；若被占用请改）----
export CERES_ENG_BASE="${CERES_ENG_BASE:-8210}"   # 引擎占 CERES_ENG_BASE .. +3
export CERES_BAL_PORT="${CERES_BAL_PORT:-8280}"   # 我们的派发器

# ---- 引擎资源（按你的 GPU 调整）----
export NGPU="${NGPU:-2}"            # 用几张卡
export NENG="${NENG:-4}"            # 起几个引擎（一般 = NGPU × 2）
export GPU_UTIL="${GPU_UTIL:-0.38}" # 每引擎显存占比
export MAX_MODEL_LEN="${MAX_MODEL_LEN:-8192}"
export MAX_SEQS="${MAX_SEQS:-8}"
export CERES_QUANT="${CERES_QUANT:-fp8}"

# ---- 可选：triton 编译需要的 Python.h（一般装 python3.12-dev 即可）----
# export CERES_TRITON_INC=/path/to/site-packages/triton/backends/nvidia/include

# ---- 可选：Kafka（只有 CERES_TRANSPORT=kafka 才需要）----
# export CERES_KAFKA=/path/to/kafka
