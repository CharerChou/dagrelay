# -*- coding: utf-8 -*-
"""引擎服务：把 vLLM（或假引擎）包成 `/generate` + `/metrics`。

只依赖标准库（http.server），这样本地没有 GPU 也能用 `--backend fake` 跑通整条链路。
集群上用 `--backend vllm`，与本文件同目录启动即可。
"""
from __future__ import annotations

import argparse
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class EngineState:
    def __init__(self, backend: str = "fake", max_num_seqs: int = 4):
        self.backend = backend
        self.max_num_seqs = max_num_seqs
        self.num_running = 0
        self.num_waiting = 0
        self.pending_tokens = 0
        self.done_tokens = 0
        self.lock = threading.Lock()
        self._llm = None

    # ---- 后端
    _init_lock = None

    def _ensure_vllm(self):
        if self._init_lock is None:
            self._init_lock = threading.Lock()
        with self._init_lock:
            return self._init_vllm_locked()

    def _init_vllm_locked(self):
        if self._llm is not None:
            return self._llm
        import os as _os
        from vllm import LLM  # 仅在集群上可用
        model = _os.environ.get("CERES_MODEL", "")
        kw = {"enforce_eager": _os.environ.get("CERES_VLLM_EAGER", "1") == "1",
              "trust_remote_code": True}
        util = _os.environ.get("CERES_VLLM_GPU_UTIL", "")
        if util:
            kw["gpu_memory_utilization"] = float(util)
        max_len = _os.environ.get("CERES_VLLM_MAX_LEN", "")
        if max_len:
            kw["max_model_len"] = int(max_len)
        self._llm = LLM(model=model, **kw)
        return self._llm

    def _ensure_hf(self):
        if self._llm is not None:
            return self._llm
        import os
        import torch
        from transformers import AutoModelForCausalLM, AutoTokenizer
        model_path = os.environ.get("CERES_MODEL", "")
        tok = AutoTokenizer.from_pretrained(model_path)
        model = AutoModelForCausalLM.from_pretrained(
            model_path, torch_dtype=torch.float16, device_map="cuda")
        model.eval()
        self._llm = (tok, model)
        return self._llm

    def _hf_generate(self, prompt: str, max_tokens: int, temperature: float = 0.0) -> str:
        import torch
        tok, model = self._ensure_hf()
        inputs = tok(prompt, return_tensors="pt").to("cuda")
        with torch.no_grad():
            out = model.generate(**inputs, max_new_tokens=max_tokens,
                                 do_sample=temperature > 0,
                                 temperature=max(1e-5, temperature),
                                 pad_token_id=tok.eos_token_id)
        text = tok.decode(out[0][inputs["input_ids"].shape[1]:], skip_special_tokens=True)
        return text

    def generate(self, prompt: str, max_tokens: int, temperature: float = 0.0) -> str:
        if self.backend == "hf":
            return self._hf_generate(prompt, max_tokens, temperature)
        if self.backend == "fake":
            time.sleep(0.05)
            return "Final answer: 18"
        if self.backend == "fake_hard":
            # 验证"多阶段"：前几类提示词不给答案，只有整理/终止阶段才给
            time.sleep(0.05)
            low = prompt.lower()
            if "consolidating" in low or "terminating" in low:
                return "Final answer: 18"
            if "reviewer" in low:
                return "Review Details: looks fine\nOverall Verdict: accept"
            return "I am not sure how to solve this."
        llm = self._ensure_vllm()
        from vllm import SamplingParams
        try:
            params = SamplingParams(max_tokens=max_tokens, temperature=temperature)
        except TypeError:
            params = SamplingParams(max_completion_tokens=max_tokens,
                                    temperature=temperature)
        out = llm.generate([prompt], params)
        return out[0].outputs[0].text

    # ---- 指标
    def metrics(self) -> dict:
        with self.lock:
            return {
                "num_running": self.num_running,
                "num_waiting": self.num_waiting,
                "pending_tokens": self.pending_tokens,
                "completed_tokens": self.done_tokens,
                "max_num_seqs": self.max_num_seqs,
            }


def make_handler(state: EngineState):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            pass

        def _send(self, code: int, payload: dict):
            body = json.dumps(payload).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path.startswith("/metrics"):
                self._send(200, state.metrics())
            elif self.path.startswith("/health"):
                self._send(200, {"status": "ok"})
            else:
                self._send(404, {"error": "not found"})

        def do_POST(self):
            if not self.path.startswith("/generate"):
                self._send(404, {"error": "not found"})
                return
            n = int(self.headers.get("Content-Length") or 0)
            req = json.loads(self.rfile.read(n) or b"{}")
            prompt = req.get("prompt", "")
            max_tokens = int(req.get("max_tokens", 128))
            with state.lock:
                state.num_running += 1
                state.pending_tokens += max_tokens
            t0 = time.time()
            try:
                text = state.generate(prompt, max_tokens, float(req.get("temperature", 0)))
                self._send(200, {"text": [text], "latency": time.time() - t0})
            except Exception as e:
                self._send(500, {"error": str(e)})
            finally:
                with state.lock:
                    state.num_running -= 1
                    state.pending_tokens = max(0, state.pending_tokens - max_tokens)
                    state.done_tokens += max_tokens

    return Handler


def serve(port: int, backend: str = "fake", max_num_seqs: int = 4) -> ThreadingHTTPServer:
    state = EngineState(backend=backend, max_num_seqs=max_num_seqs)
    srv = ThreadingHTTPServer(("127.0.0.1", port), make_handler(state))
    srv.state = state
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8000)
    ap.add_argument("--backend", default="fake", choices=["fake", "fake_hard", "vllm", "hf"])
    ap.add_argument("--max-num-seqs", type=int, default=4)
    a = ap.parse_args()
    srv = serve(a.port, a.backend, a.max_num_seqs)
    print(f"engine on :{a.port} backend={a.backend} max_num_seqs={a.max_num_seqs}")
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        srv.shutdown()


if __name__ == "__main__":
    main()
