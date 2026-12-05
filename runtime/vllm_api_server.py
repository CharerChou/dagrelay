# -*- coding: utf-8 -*-
"""Ceres 的 LLM 引擎端点（薄适配层，不碰 Ceres 源码）。

Ceres 要求每个引擎实例提供：
  POST /generate  {"prompt","stream","temperature","top_p","top_k","max_tokens","metadata"}
                  -> {"text": ["<completion>"]}
  GET  /metrics   Prometheus 文本，里面要能被 framework/balancer/metrics.py 解析到：
                  vllm:gpu_cache_usage_perc / vllm:num_requests_running /
                  vllm:num_requests_waiting / vllm:num_requests_swapped /
                  vllm:time_in_queue_requests_sum

vLLM 0.34 官方 OpenAI 服务（continuous batching、异步引擎、真实 Prometheus 指标）
只提供 /v1/completions 与 /metrics，且指标名已改为 vllm:kv_cache_usage_perc。
所以这里：子进程跑官方服务（port+1000），本进程做 1:1 转发并把旧指标名补回去。
这样既不丢失 continuous batching，也保证 Ceres 的内存感知调度拿到真实 KV 占用。
"""
import argparse
import hashlib
import json
import os
import signal
import subprocess
import sys
import time

import requests
import uvicorn
from fastapi import FastAPI
from starlette.concurrency import run_in_threadpool
from starlette.requests import Request
from fastapi.responses import JSONResponse, PlainTextResponse

app = FastAPI()
CHILD_PORT = 0          # 由 main() 填入
PORT = 0                # 本进程对外的端口（留痕用）
CHILD = None
MODEL_NAME = "m"

# FAIL_PROP（①）：逐端口统计。失败必须能被数出来，不能只看 /health。
STATS = {"ok": 0, "backend": 0, "timeout": 0, "other": 0}

# 旧指标名 -> 新指标名（vLLM 0.34）
ALIASES = {
    "vllm:gpu_cache_usage_perc": "vllm:kv_cache_usage_perc",
}


def _first_prompt(prompt):
    if isinstance(prompt, (list, tuple)):
        return prompt[0]
    return prompt


@app.post("/generate")
async def generate(request: Request):
    data = await request.json()
    body = {
        "model": MODEL_NAME,
        "prompt": _first_prompt(data.get("prompt", "")),
        "max_tokens": int(data.get("max_tokens") or 1024),
        "temperature": float(data.get("temperature") or 0.0),
        "top_p": float(data.get("top_p") or 1.0),
    }
    top_k = int(data.get("top_k") or -1)
    if top_k > 0:
        body["top_k"] = top_k
    if data.get("stop"):
        body["stop"] = data["stop"]
    # 请求/响应留痕：用于比较两套系统实际发给引擎的东西是否一致
    if os.environ.get("CERES_LOG_BODY", "1") == "1":
        print(f"[req] ts={time.time():.6f} port={PORT} max_tokens={body['max_tokens']} "
              f"top_p={body['top_p']} top_k={body.get('top_k', -1)} stop={bool(body.get('stop'))} "
              f"prompt_chars={len(str(body['prompt']))} head={str(body['prompt'])[:50]!r}",
              flush=True)
    _t0 = time.time()
    try:
        # 关键：requests.post 是阻塞调用。原来直接写在 async 处理器里，
        # 会把 FastAPI 的事件循环堵住，导致同一引擎的并发请求被**串行**处理
        # （实测：并发 1→8，单请求时延从 0.28s 涨到 2.09s，吞吐却一直是 3.5 req/s）。
        # 挪到线程池后事件循环不再被占，vLLM 才能真正拿到并发请求并批处理。
        r = await run_in_threadpool(
            lambda: requests.post(f"http://127.0.0.1:{CHILD_PORT}/v1/completions",
                                  json=body, timeout=1200))
        if r.status_code != 200:
            # FAIL_PROP（①）：原来这里 return status_code=200，
            # 前端把 {"error": ...} 当成"空回答的成功"，于是失败请求被算成
            # 0 秒完成、还抬高 SLO 达成率。现在显式 502，链路才能传播失败。
            STATS["backend"] += 1
            print(f"[fail] port={PORT} kind=backend status={r.status_code}", flush=True)
            return JSONResponse({"ok": False, "err_kind": "backend",
                                 "error": r.text[:400]}, status_code=502)
        j = r.json()
        text = j["choices"][0]["text"]
        if os.environ.get("CERES_LOG_BODY", "1") == "1":
            usage = j.get("usage") or {}
            _fp = hashlib.md5(str(body["prompt"]).encode()).hexdigest()[:10]
            print(f"[resp] ts={time.time():.6f} port={PORT} dur={time.time() - _t0:.3f} "
                  f"fp={_fp} chars={len(text)} "
                  f"completion_tokens={usage.get('completion_tokens')} "
                  f"finish={j['choices'][0].get('finish_reason')}", flush=True)
    except Exception as e:  # noqa: BLE001
        _is_to = isinstance(e, requests.exceptions.Timeout) or isinstance(e, TimeoutError)
        _kind = "timeout" if _is_to else "other"
        STATS[_kind] += 1
        print(f"[fail] port={PORT} kind={_kind} err={type(e).__name__}:{e}", flush=True)
        return JSONResponse({"ok": False, "err_kind": _kind,
                             "error": f"{type(e).__name__}: {e}"},
                            status_code=(504 if _is_to else 502))
    STATS["ok"] += 1
    return JSONResponse({"ok": True, "text": [text],
                         "finish_reason": j["choices"][0].get("finish_reason"),
                         "completion_tokens": (j.get("usage") or {}).get("completion_tokens")})


@app.get("/metrics")
async def metrics():
    try:
        r = requests.get(f"http://127.0.0.1:{CHILD_PORT}/metrics", timeout=10)
        text = r.text
    except Exception:
        text = ""
    out = [text] if text else []
    present = set()
    for line in text.splitlines():
        if line.startswith("vllm:"):
            present.add(line.split("{")[0].split(" ")[0])
    for old, new in ALIASES.items():
        if old in present:
            continue
        for line in text.splitlines():
            if line.startswith(new):
                rest = line[len(new):]
                out.append(old + rest)
    for name in ("vllm:num_requests_swapped", "vllm:time_in_queue_requests_sum"):
        if name not in present:
            out.append(f"{name} 0")
    return PlainTextResponse("\n".join(out))


@app.get("/stats")
async def stats():
    """逐端口成功/失败/超时计数（①）。"""
    return {"port": PORT, "child_port": CHILD_PORT, "stats": STATS}


@app.get("/health")
async def health():
    # 注意：/health 只表示 shim 进程活着，**不代表后端能推理**。
    # 真实能力必须看 /stats 的 ok 增长，或直接发一次 /generate。
    return {"status": "healthy", "port": PORT, "stats": STATS}


def _wait_child(url, timeout=900):
    t0 = time.time()
    while time.time() - t0 < timeout:
        if CHILD.poll() is not None:
            return False
        try:
            if requests.get(url, timeout=3).status_code == 200:
                return True
        except Exception:
            pass
        time.sleep(2)
    return False


def main():
    global CHILD_PORT, CHILD, MODEL_NAME, PORT
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, default=8000)
    p.add_argument("--model", required=True)
    p.add_argument("--dtype", default="")
    p.add_argument("--max_num_seqs", default="")
    p.add_argument("--enable-chunked-prefill", dest="chunked", default="", nargs="?")
    p.add_argument("--max-model-len", dest="max_model_len", default="8192")
    p.add_argument("--tensor-parallel-size", dest="tp", default="1")
    p.add_argument("--gpu-memory-utilization", dest="gpu_util", default="0.9")
    a = p.parse_args()

    CHILD_PORT = a.port + 1000
    PORT = a.port
    MODEL_NAME = a.model
    cmd = [sys.executable, "-m", "vllm.entrypoints.openai.api_server",
           "--port", str(CHILD_PORT),
           "--model", a.model,
           "--served-model-name", MODEL_NAME,
           "--max-model-len", str(a.max_model_len or 8192),
           "--tensor-parallel-size", str(a.tp or 1),
           "--gpu-memory-utilization", str(a.gpu_util or 0.9)]
    if a.dtype:
        cmd += ["--dtype", a.dtype]
    if a.max_num_seqs:
        cmd += ["--max-num-seqs", str(a.max_num_seqs)]
    if a.chunked:
        cmd += ["--enable-chunked-prefill"]
    # 投机解码（无损）：ngram/suffix 走 prompt-lookup，不需要草稿模型
    _spec = os.environ.get("CERES_SPEC", "ngram")
    if _spec:
        cmd += ["--spec-method", _spec]
        _spec_tokens = os.environ.get("CERES_SPEC_TOKENS", "4")
        if _spec_tokens:
            cmd += ["--spec-tokens", str(_spec_tokens)]
    # 量化：fp8 权重量化，理论上能显著提高 decode 速度（准确性需重新验证）
    _quant = os.environ.get("CERES_QUANT", "")
    if _quant:
        cmd += ["--quantization", _quant]
    # 前缀缓存：同一提示模板的公共前缀只 prefill 一次。
    # 我们的提示都以固定的 MathAgent 模板开头，前缀命中率高，理论上能省 prefill。
    if os.environ.get("CERES_PREFIX_CACHE", "0") == "1":
        cmd += ["--enable-prefix-caching"]
    kv = os.environ.get("CERES_KV_BYTES", "")
    if kv:
        # 复现论文的显存压力：把 KV cache 压到 A40 量级（48GB*0.9-16GB≈27GB）
        cmd += ["--kv-cache-memory", str(int(kv))]

    print(f"[engine:{a.port}] launch child: {' '.join(cmd)}", flush=True)
    CHILD = subprocess.Popen(cmd)

    def _bye(*_a):
        try:
            CHILD.kill()
        except Exception:
            pass
        os._exit(0)

    signal.signal(signal.SIGTERM, _bye)

    if not _wait_child(f"http://127.0.0.1:{CHILD_PORT}/health"):
        print(f"[engine:{a.port}] child failed to become healthy", flush=True)
        try:
            CHILD.kill()
        except Exception:
            pass
        sys.exit(1)
    print(f"[engine:{a.port}] child healthy on {CHILD_PORT}, serving {a.port}", flush=True)
    uvicorn.run(app, host="0.0.0.0", port=a.port, log_level="warning")


if __name__ == "__main__":
    main()
