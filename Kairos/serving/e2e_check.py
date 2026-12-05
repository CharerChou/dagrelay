# -*- coding: utf-8 -*-
"""端到端自检：本地起 2 个假引擎 + balancer，跑几条请求，验证整条链路。

    python serving/e2e_check.py

它会打印每条请求的答案、时延、被派发到哪台实例，以及 balancer 统计。
"""
from __future__ import annotations

import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from serving.balancer import serve as balancer_serve      # noqa: E402
from serving.engine import serve as engine_serve          # noqa: E402
from serving.frontend import ask, extract_answer          # noqa: E402

PORT_E1, PORT_E2, PORT_B = 18000, 18001, 18080


def main():
    e1 = engine_serve(PORT_E1, backend="fake", max_num_seqs=2)
    e2 = engine_serve(PORT_E2, backend="fake", max_num_seqs=2)
    b = balancer_serve(PORT_B, [f"http://127.0.0.1:{PORT_E1}",
                                f"http://127.0.0.1:{PORT_E2}"],
                       aging=0.0, seq_cap=2)
    time.sleep(0.3)
    print("engines + balancer up")

    urls = []
    for i in range(6):
        text, dt, url = ask(f"http://127.0.0.1:{PORT_B}",
                            f"Question {i}: 1+1?", 32, "s=2|b=1|m=0")
        urls.append(url)
        print(json.dumps({"i": i, "answer": extract_answer(text),
                          "latency": round(dt, 3), "url": url}))

    import urllib.request
    with urllib.request.urlopen(f"http://127.0.0.1:{PORT_B}/stats") as r:
        print("stats:", r.read().decode())
    print("distinct engines used:", len(set(urls)))

    for s in (e1, e2, b):
        s.shutdown()


if __name__ == "__main__":
    main()
