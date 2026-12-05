# Kafka 传输（可选层）

> **状态：未在本交付中验证。**
> 本交付里所有已报告的数字（E30–E39）**全部使用 `direct`（HTTP 直连）**，
> Kafka 不在任何一条结论的关键路径上。
> 保留它只是为了能够复现"原始 Ceres 基线"的通信方式。

---

## 1. 什么时候才需要它

只有一种情况：**你要跑原始 Ceres 基线的对照实验**，而它要求 Kafka 通路。

本系统默认 `CERES_TRANSPORT=direct`，**不需要 Kafka、不需要 Java**。

---

## 2. 依赖

| 项 | 要求 | 备注 |
|---|---|---|
| **Java** | **JDK 21** | `run_all_final.sh` 默认 `/usr/lib/jvm/java-21-openjdk-amd64`，可用 `JAVA_HOME` 覆盖 |
| **Kafka** | 3.x（ZooKeeper 模式即可） | 路径放 `CERES_KAFKA`（默认 `$CERES_ROOT/kafka`） |
| **Python 包** | `kafka-python==3.0.13` | `requirements.txt` 里被注释掉了，需手动装 |
| **端口** | 9092 | 见 `transport/kafka/transport.py` 的 `BROKER` 常量 |

```bash
pip install kafka-python==3.0.13
export CERES_KAFKA=/path/to/kafka
```

---

## 3. 启动顺序

```bash
# ① 起 broker（后台）
$CERES_KAFKA/bin/kafka-server-start.sh -daemon \
    $CERES_KAFKA/config/kraft/server.properties   # 或 config/server.properties

# ② **握手确认**（不要用 pgrep 判断，见陷阱 2）
$CERES_KAFKA/bin/kafka-topics.sh --bootstrap-server 127.0.0.1:9092 --list

# ③ 建 topic（幂等）
$CERES_KAFKA/bin/kafka-topics.sh --bootstrap-server 127.0.0.1:9092 \
    --create --if-not-exists --topic ours_req  --partitions 1 --replication-factor 1
$CERES_KAFKA/bin/kafka-topics.sh --bootstrap-server 127.0.0.1:9092 \
    --create --if-not-exists --topic ours_resp --partitions 1 --replication-factor 1

# ④ 起 worker（把 Kafka 请求转给我们的派发器）
python transport/kafka/worker.py --balancer http://127.0.0.1:8280

# ⑤ 前端改用 Kafka
CERES_TRANSPORT=kafka ./run.sh e39
```

---

## 4. 三个已知陷阱（都踩过）

### 陷阱 1：`timeout` 会把"传输失败"伪装成"请求很慢"

原实现 `KafkaRequester.call(timeout=300)`：broker 不可达时不会报错，
而是**一直阻塞到 300 秒**。我们因此空等过 **33 分钟**，日志里只看到"请求很慢"。

**修法**：把超时降到 **15 秒**，并让连接错误**直接抛出**而不是重试到超时。

### 陷阱 2：就绪判据必须是握手，不能是"进程存在"

`pgrep -f kafka-server` 在 JVM 启动过程中就会返回真，但此时 broker 还不能收发。
**正确判据**：`kafka-topics.sh --list` 能成功返回。

### 陷阱 3：topic 残留会污染结果

上一轮没清干净的 `ours_req` 里可能还有旧消息，
前端一启动就消费到"别人的历史请求"，导致 rid 对不上、`err` 计数虚高。

**修法**：每轮实验前 `--delete --if-exists` 重建 topic，或用独立的 topic 后缀。

---

## 5. 关闭 Kafka 回到默认

```bash
unset CERES_TRANSPORT      # 或显式 export CERES_TRANSPORT=direct
```

`transport/client.py` 只在 `CERES_TRANSPORT=kafka` 时才会 import 本目录，
所以**不装 kafka-python 也不影响默认路径**。
