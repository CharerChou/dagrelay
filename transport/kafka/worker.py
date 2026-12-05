"""Kafka 调度进程入口（可选层，默认不用）。

启动：python transport/kafka/worker.py --balancer http://127.0.0.1:8280
前置条件见同目录 SETUP.md。
"""
import argparse
import os
import sys

_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if _ROOT not in sys.path:
    sys.path.insert(0, _ROOT)

from transport.kafka.transport import serve_worker  # noqa: E402

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--balancer", default="http://127.0.0.1:8080")
    ap.add_argument("--broker", default="127.0.0.1:9092")
    a = ap.parse_args()
    serve_worker(a.balancer, a.broker)
