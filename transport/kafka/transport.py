"""Kafka 通路：前端 ↔ 调度进程 ↔ balancer。

- 前端：publish 到 ours_req，等 ours_resp 自己 rid 的消息（与 Ceres 的消息传递同构）。
- 调度进程：consume ours_req → 调 balancer /generate → publish ours_resp。
"""
from __future__ import annotations

import json
import os
import threading
import time
import urllib.request

try:
    from kafka import KafkaConsumer, KafkaProducer
except ImportError:  # pragma: no cover - 可选依赖
    KafkaConsumer = KafkaProducer = None

def _need_kafka():
    if KafkaConsumer is None:
        raise RuntimeError(
            "Kafka 传输需要额外依赖：pip install kafka-python\n"
            "并且需要一个运行中的 broker（见 transport/kafka/SETUP.md）。\n"
            "默认传输是 direct（HTTP 直连），不需要 Kafka。")

BROKER = "127.0.0.1:9092"
REQ_TOPIC = "ours_req"
RESP_TOPIC = "ours_resp"
# 与基线一致：消费者必须有 group_id（kafka-python 在 group_id=None 时 fetch 行为异常）
OURS_REQ_GROUP = f"ours-frontend-{os.getpid()}"


def _producer():
    return KafkaProducer(bootstrap_servers=BROKER,
                         value_serializer=lambda v: json.dumps(v).encode(),
                         linger_ms=0, acks=1)


class KafkaRequester:
    """前端侧的 Kafka 客户端：一个后台线程收响应，按 rid 唤醒等待者。"""

    def __init__(self, broker: str = BROKER):
        self.producer = _producer()
        self.pending = {}
        self.lock = threading.Lock()
        self.consumer = KafkaConsumer(
            bootstrap_servers=broker,
            group_id=None,
            auto_offset_reset="latest",
            value_deserializer=lambda b: json.loads(b.decode()),
            fetch_max_wait_ms=10, fetch_min_bytes=1, max_poll_records=500,
        )
        # 不用 consumer group：显式 assign 到 0 号分区并 seek 到末尾，避免 rebalance 延迟
        from kafka import TopicPartition
        _tp = TopicPartition(RESP_TOPIC, 0)
        t_wait = time.time()
        while self.consumer.partitions_for_topic(RESP_TOPIC) is None and time.time() - t_wait < 15:
            self.consumer.poll(timeout_ms=100)
        self.consumer.assign([_tp])
        self.consumer.seek_to_end(_tp)
        self._stop = False
        # 先等消费者完成组加入/分区分配，避免首批请求全部卡在 rebalance 上
        t_wait = time.time()
        while not self.consumer.assignment() and time.time() - t_wait < 15:
            self.consumer.poll(timeout_ms=100)
        self.thread = threading.Thread(target=self._loop, daemon=True)
        self.thread.start()

    def wait_ready(self):
        return bool(self.consumer.assignment())

    def _loop(self):
        while not self._stop:
            try:
                recs = self.consumer.poll(timeout_ms=20, max_records=500)
                for _tp, msgs in (recs or {}).items():
                    for msg in msgs:
                        v = msg.value
                        ev = self.pending.pop(v.get("rid"), None)
                        if ev:
                            ev[1] = v
                            ev[0].set()
            except Exception:  # noqa: BLE001
                time.sleep(0.01)

    def call(self, payload: dict, timeout: float = 15.0) -> dict:
        # KAFKA_FASTFAIL (R82)：默认超时 300s -> 15s。
        #
        # 300s 的设计是"容忍大请求"，但它把**传输层故障**伪装成**慢请求**：
        # broker 死掉时，每个请求都要阻塞 300s 才抛错，200 个请求要 16 小时，
        # 外层 timeout 2000 只能杀掉整个运行 —— 表面现象是"前端卡死、0 个 POST"。
        #
        # 正常请求在本地 Kafka 上的往返是 21~23ms（见 102 行的实测注释），
        # 15s 已是 500 倍的余量。**让故障在 15 秒内暴露，而不是 5 分钟。**
        rid = f"{time.time():.6f}-{threading.get_ident()}"
        payload = dict(payload, rid=rid)
        ev = [threading.Event(), None]
        self.pending[rid] = ev
        self.producer.send(REQ_TOPIC, payload)   # linger_ms=0，异步发送即可
        if not ev[0].wait(timeout):
            self.pending.pop(rid, None)
            raise TimeoutError("kafka request timeout")
        return ev[1]

    def close(self):
        self._stop = True
        try:
            self.consumer.close()
        except Exception:  # noqa: BLE001
            pass
        self.producer.close()


def serve_worker(balancer_url: str, broker: str = BROKER):
    """调度进程：消费请求、调 balancer、回结果。"""
    # NO_REBALANCE：不用 consumer group，改为显式 assign。
    #
    # 依据（2026-11-28 实测）：Kafka 传输层本身完全正常——
    #   producer + consumer 在同进程内发 20 条，53ms 全部收齐（单条 2.6ms）；
    #   三种 producer 配置（不 flush / flush / batch_size=1）都是 21~23ms。
    # 所以之前"60 并发卡 27s"的根因不是 kafka-python 的消费性能，而是
    # **subscribe 模式下的 consumer group rebalance**：
    #   反复启停 worker 会在 group 里留下残尸，每次 rebalance 要等
    #   session_timeout_ms=6000，多个残尸累积成 27s。
    # assign 模式完全不参与 group 协调，因此没有 rebalance。
    from kafka import TopicPartition as _TP
    consumer = KafkaConsumer(
        bootstrap_servers=broker,
        group_id=None,
        auto_offset_reset="latest",
        value_deserializer=lambda b: json.loads(b.decode()),
        fetch_max_wait_ms=10, fetch_min_bytes=1, max_poll_records=500,
    )
    # 等 topic 元数据就绪
    _t_wait = time.time()
    while consumer.partitions_for_topic(REQ_TOPIC) is None and time.time() - _t_wait < 15:
        consumer.poll(timeout_ms=100)
    _parts = consumer.partitions_for_topic(REQ_TOPIC) or {0}
    _tps = [_TP(REQ_TOPIC, p) for p in sorted(_parts)]
    consumer.assign(_tps)
    for _tp in _tps:
        consumer.seek_to_end(_tp)
    print(f"[kafka-worker] assigned partitions {sorted(_parts)} (no rebalance)", flush=True)
    producer = _producer()
    from concurrent.futures import ThreadPoolExecutor
    pool = ThreadPoolExecutor(max_workers=64)

    def handle(v):
        rid = v.pop("rid", None)
        try:
            body = json.dumps(v).encode()
            req = urllib.request.Request(balancer_url.rstrip("/") + "/generate", data=body,
                                         headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=300) as r:
                out = json.loads(r.read().decode())
        except Exception as e:  # noqa: BLE001
            out = {"error": str(e), "text": [""]}
        out["rid"] = rid
        producer.send(RESP_TOPIC, out)          # 不在热路径上 flush

    print(f"[kafka-worker] consuming {REQ_TOPIC} -> {balancer_url} (threaded)", flush=True)
    _n = [0]
    while True:
        recs = consumer.poll(timeout_ms=5, max_records=500)
        for _tp, msgs in (recs or {}).items():
            for msg in msgs:
                _n[0] += 1
                pool.submit(handle, msg.value)
