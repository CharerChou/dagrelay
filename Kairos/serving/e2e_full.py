# -*- coding: utf-8 -*-
"""全链路自检（两段）：

A. fake 引擎：验证调度/派发/早停；
B. fake_hard 引擎：验证多阶段（首轮无答案 → 复核 → 整理出答案）。
"""
from __future__ import annotations

import json
import os
import sys
import time
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from serving.balancer import serve as balancer_serve       # noqa: E402
from serving.engine import serve as engine_serve           # noqa: E402
from serving.frontend import ask_direct, ask_orchestrator  # noqa: E402
from serving.orchestrator import serve as orch_serve       # noqa: E402


def _stats(url):
    with urllib.request.urlopen(url + "/stats") as r:
        return json.loads(r.read().decode())


def run_round(backend, base_port, label, n=3):
    e1 = engine_serve(base_port, backend=backend, max_num_seqs=2)
    e2 = engine_serve(base_port + 1, backend=backend, max_num_seqs=2)
    b = balancer_serve(base_port + 80, [f"http://127.0.0.1:{base_port}",
                                        f"http://127.0.0.1:{base_port + 1}"],
                       seq_cap=2, dispatch="dualmaps")
    o = orch_serve(base_port + 81, f"http://127.0.0.1:{base_port + 80}",
                   designer="rule", max_stages=4, budget=8)
    time.sleep(0.3)
    bal = f"http://127.0.0.1:{base_port + 80}"
    orch = f"http://127.0.0.1:{base_port + 81}"
    print(f"== {label}（backend={backend}）")

    urls = set()
    for i in range(n):
        ans, dt, url = ask_direct(bal, f"q{i}: 1+1?", 32, "s=2|b=1|m=0")
        urls.add(url)
        print(json.dumps({"mode": "direct", "i": i, "ans": ans,
                          "lat": round(dt, 3), "url": url}))

    for i in range(n):
        ans, dt, meta = ask_orchestrator(orch, f"o{i}", f"What is {i}+1?", "gsm8k")
        print(json.dumps({"mode": "orch", "i": i, "ans": ans, "lat": round(dt, 3),
                          "calls": meta.get("calls"), "stages": meta.get("stages"),
                          "actions": meta.get("actions")}))

    print("balancer:", _stats(bal))
    print("orchestrator:", _stats(orch))
    print("distinct engines:", len(urls))
    for s in (e1, e2, b, o):
        s.shutdown()


def main():
    run_round("fake", 18300, "A：单阶段 + 早停", n=3)
    run_round("fake_hard", 18400, "B：多阶段（无答案→复核→整理）", n=2)


if __name__ == "__main__":
    main()
