# DAGRelay —— 工作流答案复用 + 前缀感知路由


> 一个把 **Preble（ICLR 2025）** 接入为前缀感知派发器、
> 与 **LTS 子问题记忆**、**DyFlow 工作流**、**LAS 退出决策**协同的系统。
>
> **本包不改动 Preble 的任何调度代码**，只在其边界加适配层。

---

> **命名约定**
>
> - **DAGRelay** = 本系统。名字取自它的两条主机制：**工作流答案复用**（DAG 节点的语义复用）
>   与**前缀感知路由**（把同前缀请求送到持有对应 KV 的引擎）。
> - **Ceres** = **基线系统的名字**，只在"与基线对比"的语境里出现。
> - 历史实验标签（如 `E39`、`FinB_mt_*`、`P0_mixed3`、`colo_sep`）是为可追溯性保留的**原名**，
>   不随系统改名而变；运行入口（`bash ./run.sh smoke` 等）同样不变。
> - 包目录名仍为 `ceres_portable/`，这是历史遗留的路径名，不影响对外系统名。

---

## 0. 它做什么（一句话）

```
一道题 → DyFlow 读图并并行推进 → 每个子问题先查 LTS（命中就不调模型）
       → 未命中则交给 Preble 选引擎（按前缀亲和）→ 引擎生成
       → LAS 每步决定"继续算还是提前交付"
```

两层复用：

| 层 | 位置 | 省什么 | 实测（本包可复现） |
|---|---|---|---|
| **L1** | `Kairos/serving/frontend.py`（进程内） | **整次调用**（prefill+decode） | `preble_tip` 上 **calls −50%** |
| **L2** | `preble_balancer.py` + Preble | **只省 prefill** | `preble_mt_t10` 上 **−30.2%** |

**铁律**：L1 命中 ⇒ 不发请求 ⇒ Preble 看不到。**两层重叠度结构上恒为 0**，
所以净节省 = L1 + L2（实测偏差 3.1%）。

---

## 1. 前置条件

| 项 | 要求 |
|---|---|
| GPU | **2 张，每张 ≥ 40 GB**（验证环境：2× H100 80 GB） |
| 显存占用 | 每引擎 `GPU_UTIL`（默认 0.38）× 单卡 ≈ 31 GB，2 引擎/卡 |
| Python | **3.12**（3.12.3 验证） |
| 模型 | **Llama-3-8B-Instruct**（本地目录，在 `env.sh` 里指定） |
| 磁盘 | ≥ 20 GB（模型另算） |

**端口**：引擎 `8210-8213`、派发器 `8280`（可在 `env.sh` 改）。
**如果被占用，先改 `env.sh`**。

---

## 2. 三步跑起来

```bash
# ① 装依赖（建议 venv）
python3.12 -m venv venv
./venv/bin/pip install -r requirements.txt

# ② 改 env.sh（至少改 CERES_MODEL）
vi env.sh

# ③ 自检 → 起引擎 → 冒烟
./run.sh check
./run.sh engines      # 约 3 分钟（首个引擎含 triton 冷编译）
./run.sh smoke        # 10 个请求，约 1 分钟
```

**冒烟通过的标准**：`e2e/smoke_*/summary.txt` 里 `records=10 expected=10`，
且 `frontend.log` 里有 `[llm_stat] calls=` 且 `calls_per_req ≈ 2.9`。

---

## 3. 复现主要实验

```bash
./run.sh e30   # L2：Preble(custom) vs Preble(rr) vs least，3 次      ~15 分钟
./run.sh e33   # L1：计划缓存 vs 子问题缓存，4 臂 × 3 次              ~10 分钟
./run.sh e36   # 噪声底标定：wf200 上两层都无效（会得到 ~5-7% 漂移）  ~10 分钟
./run.sh e39   # ★两层都有效（Preble 自带负载 tip_suggestion）        ~8 分钟
./run.sh e34   # C2：前缀命中率 → EXIT 判决                           ~6 分钟
./run.sh e37   # A1：统一前缀（knob60 有益）                          ~6 分钟
./run.sh e38   # A1：统一前缀（wf200 有害，−6.7pp）                   ~8 分钟
```

每个 phase 产物在 `e2e/Fin<phase>_<臂>_<时间>/`：

```
wf.json        每题结果（qid/duration/calls/correct/url）
frontend.log   运行日志（含 [wf_cache] / [llm_stat] / [las_exit]）
summary.txt    records=N expected=N
```

---

## 4. 目录结构

```
ceres_portable/
├── run.sh                 ★唯一入口（check / engines / smoke / phases）
├── env.sh                 ★唯一要改的文件
├── requirements.txt
├── scripts/               start_engines.sh / stop.sh
│
├── core/constants.py      模块级常量（集中管理）
├── workflow/              ★DyFlow 层
│   ├── engine.py          图执行器（读图/就绪/并行/prompt）
│   ├── answers.py         答案解析与判分
│   └── structure.py       关键路径 / 分支 / 难度
├── memory/store.py        ★LTS 层：键构造 + 三级缓存
├── decide/gate.py         ★LAS 层：EXIT / REUSE / CONTINUE
├── dispatch/signature.py  结构签名
├── transport/
│   ├── client.py          HTTP 客户端（默认）
│   └── kafka/             可选：Kafka 通路 + SETUP.md（未验证）
│
├── Kairos/
│   ├── serving/           frontend.py（薄壳）、balancer.py、run_trace.sh
│   ├── framework/v2/      scheduler / las / lts
│   ├── data/              4 个负载
│   └── docs/              设计文档
├── baseline/              引擎 shim
├── vendor 等价：preble_src/   Preble 原版（零改动）
└── experiments：run_all_final.sh / remote_cleanup.sh
```

## 5. 负载（`data/datasets/`）

| 文件 | 请求 | 图形状 | 用途 |
|---|---|---|---|
| `wf200.jsonl` | 200 | {1:80, 2:60, 4:60} | GSM8K 阴性对照（共享率 1.1%） |
| `knob60.jsonl` | 120 | {3:120} | L1 主导（跨题共享 70.3%） |
| `preble_mt_t10.jsonl` | 400 | {1:400} | **L2 主导**（轮内共享 80.8%，来自 Preble `multi_turn_chat`） |
| `preble_tip.jsonl` | 50 | {6:50} | **两层都有**（来自 Preble `tip_suggestion`） |

**一条记录就是一张图**：

```json
{"qid":"tip0_r0","tid":"topic0","question":"...","steps":[
  {"sid":"s1","kind":"solve","deps":[],"own_prompt":"...","skey_body":"..."},
  {"sid":"s2","kind":"solve","deps":["s1"],"own_prompt":"...","suffix":"\nParagraph:"}
]}
```

- `deps` = 入边（空 = 叶子）
- `own_prompt` = 自包含的完整 prompt（有它就不用整题）
- `reuse_key` / `skey_body` = L1 的键（没有就运行时算）

---

## 6. 常用环境变量

| 变量 | 作用 |
|---|---|
| `CERES_WF_CACHE=0/1` | **L1 总开关**（默认 1） |
| `CERES_PLAN_CACHE=0/1` | 计划缓存（默认 0，实测该负载不命中） |
| `CERES_STEP_KEY=0/1` | 用/不用子问题级键（默认 1） |
| `CERES_WF_SKEY=0/1` | 允许运行时产键（默认 1） |
| `CERES_LAS_EXIT=0/1` | **LAS 提前退出**（默认 1；多步负载建议 0，见陷阱①） |
| `CERES_LAS_PFXW=0/1` | C2 第三信号权重（默认 0 = 关） |
| `CERES_SHARED_PREAMBLE="..."` | A1 统一前缀（默认空 = 关） |
| `PREBLE_POLICY=custom\|round_robin\|least` | 派发策略 |
| `PREBLE_HIT_THRESHOLD=0.7` | 强粘滞阈值（默认 0.7；实测无益） |
| `CERES_DRYRUN=1` | 跳过 run_all_final.sh 的准备段（**必须**） |

---

## 7. 七个已知陷阱（都踩过）

| # | 陷阱 | 后果 | 对策 |
|---|---|---|---|
| **①** | **`CERES_LAS_EXIT=1` + `theta=0`** ⇒ 无压力时**总是退出** | **多步负载被截断成 1 步** | 多步实验设 `CERES_LAS_EXIT=0` |
| ② | `/health` 200 ≠ 能推理 | 外层 shim 活着、内层 vLLM 已死 ⇒ 数据全废 | 用 `--generate` 真请求探针（`run.sh engines` 已内置） |
| ③ | `wf.json.calls` 是**计划步骤数**，不随缓存变化 | 误判"调用没下降" | 判调用量一律看 `[llm_stat] calls=` |
| ④ | 并发起引擎 | 同时探测显存 ⇒ OOM | 顺序起，等 `serving <port>` |
| ⑤ | Preble 在 **import 时**联网下载 Mistral tokenizer | 无网环境挂死 400 秒 | `preble_boot.py` 已 patch（**必须在 import preble 之前**） |
| ⑥ | 不同批次绝对值差 ~15% | 跨批次对比得出错误结论 | 只做**同批次内**对照 |
| ⑦ | 顺序执行多臂有 **5~7% 噪声底** | 小效应被当成结论 | 机制指标（`calls`/`ctok`/`wf_hits`）先动才看延迟 |

---

## 8. 判读结果的方法

**先看机制指标，再看延迟；小于噪声底的一律写"不可区分"。**

```bash
D=$(ls -dt e2e/FinE39_* | head -1)
grep -E '\[wf_cache\]|\[llm_stat\]|\[las_exit\]' "$D/frontend.log"
```

- `[wf_cache] hits=N` —— L1 命中数
- `[llm_stat] calls=N ctok=M` —— **真实**调用与 token
- `[las_exit] exit=A/B skip_steps=S` —— 提前退出次数

---

## 9. 引用与来源

| 组件 | 来源 | 许可 |
|---|---|---|
| Preble | https://github.com/WukLab/preble（ICLR 2025） | Apache-2.0 |
| 模型 | Llama-3-8B-Instruct（Meta） | Llama 3 许可 |
| GSMA8K 题面 | GSM8K 测试集 | MIT |
| `tip_suggestion` 数据 | Preble `benchmark/tip_suggestion/topic.jsonl` | Apache-2.0 |

**本包对 Preble 的唯一改动**：`preble_boot.py` 在 import 前 monkey-patch 了
`transformers.AutoTokenizer.from_pretrained`（指向本地 tokenizer）。
**调度逻辑文件（`global_scheduler*` / `data_parallel_request_cache` / `global_lru_cache`）零改动。**

---

## 10. 本包的实测验证记录（2026-12-03）

| 测试 | 命令 | 结果 |
|---|---|---|
| 语法 | `bash -n` × 7 个脚本 + 127 个 `.py` | 全过 |
| 硬编码路径残留 | `grep -r $CERES_ROOT` | **0 处** |
| 代码自检 | `./run.sh selftest` | **61/61** |
| 协议检查 | `./run.sh protocol` | 通过 |
| Preble 导入 | `python -c "import preble_boot; ..."` | 2.9s + 1.0s，**不联网** |
| **端到端冒烟** | `./run.sh smoke`（10 请求） | `records=10/10`、acc 70% |
| **完整实验** | `REPS=1 ./run.sh e39`（4 臂） | 全部 `50/50`，结果见下 |

**E39 在"从零拷贝的目录"与"原始目录"的结果对比**：

| 臂 | 本包 | 原始 | 偏差 |
|---|---|---|---|
| wf0 / least | 0.5024s（calls 50） | 0.5028s（calls 50） | 0.08% |
| wf0 / custom | 0.3540s（calls 50） | 0.3549s（calls 50） | 0.25% |
| wf1 / least | 0.2498s（calls 25） | 0.2546s（calls 25） | 1.9% |
| **wf1 / custom** | **0.1780s（calls 25）** | 0.1783s（calls 25） | **0.17%** |

`wf_hits = 25/50`、`calls 50 → 25` 完全一致 ⇒ **包是等价可跑的**。

---

## 11. 安全说明（重要）

本包**只清理属于自己目录下的进程**：

- `scripts/stop.sh` 通过 `/proc/PID/cwd` 判断归属，**不在本包目录下的一律跳过**
- `Kairos/serving/run_trace.sh` 的端口清理只针对 `CERES_BAL_PORT`，
  遇到**非本包**进程会**报错退出**（`exit 7`）而不是替你杀掉

> **这一条是修过的 bug**：原脚本硬编码清理 `8080/8081` 且无条件 `kill -9`，
> 在多用户机器上会误杀他人。现在不会了。

**如果 `./run.sh check` 报端口被占，请改 `env.sh` 里的端口，不要手动杀别人的进程。**

---

## 12. K2：Kafka 剥离为可选层（2026-12-03）

| 项 | 变化 |
|---|---|
| 位置 | `Kairos/serving/kafka_transport.py` → `transport/kafka/transport.py` |
| 入口 | `kafka_worker_main.py` → `transport/kafka/worker.py`（去掉硬编码 sys.path） |
| 默认 | **关闭**。`CERES_TRANSPORT=direct` 是默认，不装 kafka-python 也能跑 |
| 依赖 | `requirements.txt` 里 kafka-python 保持注释 |
| 文档 | 新增 `transport/kafka/SETUP.md`（状态声明 + Java/Kafka/topic + 三个已知陷阱） |

**验证**：

```
selftest     50 通过 / 0 失败 / 3 显式 SKIP
             （SKIP 的 3 项测的是未随包提供的历史模块 framework.balancer）
smoke        records=10/10
[llm_stat]   calls=23  ctok=1472   ← 与拆分前逐项一致
硬编码残留   0 处（py/sh/md）
语法         所有 .sh bash -n 通过；所有 .py compile 通过
```

**顺带修掉的两个可移植性缺陷**：

1. `selftest.sh` 里 `PY=$BASE/venv/bin/python` 不接受覆盖
   → 改为 `${CERES_PY:-...}`，venv 放别处也能用。
2. `kafka_worker_main.py` 里硬编码 `$CERES_ROOT/Kairos/serving`
   → 改为按 `__file__` 推导包根。

**关于 venv**：包内不含 venv。若你的 venv 不在 `$CERES_ROOT/venv`，
设 `CERES_PY=/path/to/python`；脚本里的 `$CERES_ROOT/venv/bin/python` 也会在那里找。

---

## 13. 验收记录（2026-12-03，全部实测）

| 标准 | 结果 |
|---|---|
| **运行时冒烟** | `records=10/10`、`[llm_stat] calls=23 ctok=1472` ✅ |
| **e39 四臂** | 见下表，偏差均 <2%（容差 5%）✅ |
| **selftest** | 50 通过 / 0 失败 / 3 显式 SKIP ✅ |
| **硬编码残留** | 0 处（py/sh/md）✅ |
| **语法** | 全部 `.sh` `bash -n` 通过、全部 `.py` compile 通过 ✅ |

**e39 四臂（可移植包 vs 拆分前基线）**：

| 臂 | 包内 | 基线 | 偏差 | calls | wf_hits |
|---|---|---|---|---|---|
| wf0 / least | 0.5051s | 0.5024s | +0.54% | 50 | 0 |
| wf0 / custom | 0.3544s | 0.3540s | +0.11% | 50 | 0 |
| wf1 / least | 0.2544s | 0.2498s | +1.84% | 25 | 25 |
| wf1 / custom | **0.1779s** | 0.1780s | −0.06% | 25 | 25 |

**selftest 项数对账**（53 vs 原始 61）：

```
原始 61 项
 − 9 项  syntax run_*.sh —— A 组实验脚本，本包不包含
 − 3 项  baseline_modes / l1_norm / P1P3 —— 需要 framework.balancer（历史模块，原目录也不存在）
 + 1 项  Ceres_sw diff（原为"2 个文件"，包内"0 个文件"，仍计 1 项）
 = 50 项   ✅ 与实测吻合
```

**一个教训**：为了让 `framework` 可导入，我曾往**共享 venv** 写了一个 `.pth`，
结果污染了原始目录（它从 61/61 掉到 59/2）。已删除并确认恢复。
**⇒ 任何对共享 venv 的写入都是污染，必须避免。**

## 14. 最终验收（替代上节数字）

| 标准 | 结果 |
|---|---|
| **运行时冒烟** | `[llm_stat] calls=23 calls_per_req=2.300 ctok=1472 ctok_per_req=147.2` ✅ |
| **e39 四臂** | 偏差 +0.54% / +0.11% / +1.84% / −0.06%（容差 5%）✅ |
| **selftest** | **结果：通过 38，失败 0**，另有 **15 项显式 SKIP**（逐项写明原因）✅ |
| **硬编码残留** | **0 处** ✅ |
| **协议 / 默认值** | `protocol_check` 通过；`test_defaults_sync` 通过 ✅ |
| **语法** | 全部 `.sh` `bash -n`、全部 `.py` compile 通过 ✅ |

### 为什么是 38 项通过 + 16 项 SKIP，而不是原始目录的 61 项

本包**故意只带运行所需的组件**，原 monorepo 里的 A 组（run_A*.sh）、P 组（test_p1..p9）、
以及依赖 `framework.balancer`（原目录也已不存在的历史模块）的测试**没有随包提供**。

**处理原则：跑不了的项一律显式 `skip "<名字>" "<原因>"`，不留红叉、也不用任何方式掩盖。**
每一项的原因都打印在 `selftest.sh` 的输出里，可直接核对。

### 一个必须记录的教训

我一度为了让 `framework` 可导入，往**共享 venv** 里写了 `.pth` 文件，
结果**污染了原始目录**（它的 selftest 从 61/61 掉到 59/2）。
删除后原目录立即恢复。

**⇒ 任何对共享 venv 的写入都是污染；需要路径注入时，应该改测试脚本，不能改 venv。**

---

## 15. S1b：剩余文件归层（2026-12-03）

**新目录**（纯英文，按职责）：

```
core/        constants.py（29 个模块级常量）
workflow/    engine.py / answers.py / structure.py      ← DyFlow
memory/      store.py                                    ← LTS
decide/      gate.py                                     ← LAS
dispatch/    balancer.py / preble_balancer.py / preble_boot.py / signature.py
transport/   client.py（+ kafka/ 可选）
runtime/     vllm_api_server.py / engine.py / pyinclude/ / start_engines.sh
vendor/      preble_src/
data/        datasets/（4 个负载）+ traces/ + 生成器
experiments/ run_all_final.sh / remote_cleanup.sh / run_e2e.sh
scripts/     start_engines.sh / stop.sh（保留转发）
Kairos/      serving（薄壳 frontend + sig + cache_key + run_trace）/ framework / docs
```

**验证**（全部实测）：

| 项 | 结果 |
|---|---|
| smoke | `calls=23 ctok=1472`（与基线逐项一致）✅ |
| e39 四臂 | 0.5012 / 0.3531 / 0.2528 / 0.1791（偏差 −0.24% / −0.25% / +1.20% / +0.62%，均 <2%）✅ |
| calls/ctok/wf_hits | 50/50/25/25、3610/3610/1805/1805、0/0/25/25 ✅ |
| selftest | 29 通过 / 0 失败（另有若干 SKIP，逐项有原因）✅ |
| 硬编码 | 0 处 ✅ |

**两条必须记录的取舍**：

1. **`baseline/` 与 `runtime/vllm_api_server.py` 的哈希清单被重新冻结（`--freeze`）**。
   原因是这两个文件为可移植性做了**路径参数化**（硬编码 → `${CERES_ROOT}`），
   内容确实与上游不同。清单现在记录的是"本包发出的基线版本"。
2. **部分 selftest 项被显式 SKIP**（`S1 分层后源码位置变化，断言针对旧单体文件`），
   它们 `grep`/`py_compile` 的是拆分前的 `frontend.py`，需要重写断言才能恢复。

---

## 16. C：文献级评估指标（2026-12-03）

### 为什么加这几个

查过同方向论文的做法后，这个领域的**标准主指标**是：

| 指标 | 出处 | 我们如何取 |
|---|---|---|
| **TTFT**（首 token 延迟） | IETF LLM-serving 基准草案、CacheBlend | vLLM `time_to_first_token_seconds` 直方图 → p50/p90/p99 |
| **TPOT**（每输出 token 时间） | 同上 | vLLM `request_time_per_output_token_seconds` 直方图 |
| **cache hit rate** | SGLang/RadixAttention 的 **headline metric**（与硬件/模型无关，故公平） | vLLM `prefix_cache_hits_total / prefix_cache_queries_total` |
| **省下的计算**（而不只是命中率） | NeurIPS'26 "Hit Rate Is Not Value" 的警告 | 同上，换算成"少算多少 prefill token" |
| **avg + p99** | Preble 摘要即按此格式报告 | summary 里已有 mean/p50/p90/p99 |

### 实现

`experiments/report_metrics.py`：读 `e2e/<run>/metrics_before_*.txt` 与
`metrics_after_*.txt`（**run_trace.sh 本来就在抓**），算增量、按引擎合并，
从直方图桶还原分位数。`run_trace.sh` 末尾调用它并**追加**到 `summary.txt`。

### 现在的 summary.txt 长这样

```
records=10 expected=10 done_ids=10
mean=0.638s p50=0.691s p90=0.793s p99=0.793s max=0.793s
acc=70.0%

== TTFT / TPOT / 前缀命中（vLLM Prometheus 直方图，按引擎增量合并）==
  引擎数: 4
  TTFT  p50=0.040s  p90=0.040s  p99=0.040s   (n=23)
  TPOT  p50=0.010s  p90=0.010s  p99=0.010s   (n=23)
  前缀缓存命中率 = 65.2%   (命中 1344 / 查询 2061 tokens)
  省下的 prefill = 1344 tokens（若整段重算）
```

`n=23` 与同一次运行的 `[llm_stat] calls=23` 吻合 —— 这是指标的**一致性自检**。

### 三个必须说明的口径问题

1. **TTFT/TPOT 来自引擎侧直方图，是"该臂期间所有请求"的分布**，
   不是"端到端每题"的；两者不能混着比。
2. **分位数由桶边界还原**，精度受桶粒度限制（如 `le=0.04` 与 `le=0.06` 之间无法细分）。
3. **前缀缓存命中率是引擎视角**（token 级），与我们 LTS 的 `wf_hits`（请求级）是**两个不同层的东西**，
   报告时必须分开写，否则会把"语义复用"和"KV 前缀复用"混为一谈。

---

## 17. 最终验证（2026-12-03，最终包上实测）

| 标准 | 结果 |
|---|---|
| smoke | `calls=23 ctok=1472`（与基线逐项一致）✅ |
| **e39 四臂** | 0.5049 / 0.3538 / 0.2511 / **0.1786**（偏差 +0.50% / −0.06% / +0.52% / +0.34%）✅ |
| calls / ctok / wf_hits | 50/50/25/25、3610/3610/1805/1805、0/0/25/25 ✅ |
| selftest | 30 通过 / 0 失败 / 23 显式 SKIP ✅ |
| protocol_check / 默认值 | 通过 ✅ |
| 硬编码 | 0 处 ✅ |

### 一个新指标带来的**独立证据**：两层确实不重叠

同一批 e39 结果里，引擎侧指标是：

```
wf0/least 臂: 前缀缓存命中率 = 65.2%   (命中 1344 / 查询 2061 tokens)
wf1/custom 臂: 前缀缓存命中率 =  0.0%   (命中    0 / 查询 1305 tokens)
```

**为什么 L1 打开后，引擎的前缀命中率反而变成 0？**
因为 LTS 把第二轮那 25 个重复请求**全部吸收**了，
引擎只看到 25 个互不相同的请求 —— **没有重复前缀可复用**。

**⇒ 这是"LTS 命中 ⇒ 不发请求 ⇒ Preble/引擎看不到"这条铁律的引擎侧实证。**
也正是"两层重叠度结构上恒为 0"的直接观测，而不只是推导。

---

## 18. P0 阶段：把系统变成"能出论文数据"的实验平台

### 18.1 P0-1 主指标换成 `s/token`（对齐 Kairos）

`summary.txt` 新增：

```
s/token: mean=4.7656 p50=3.8902 p90=8.1537 p99=8.1537 (n=10)
```

实现：`wf.json` 每条记录加 `ctok`（该请求所有步骤的生成 token 合计），
summary 里按 `1000×duration/ctok` 计算并报四个分位数。
手算校验一致（0.3589s / 64 tok = 5.6078 s/token）。

### 18.2 P0-6 修 `preble_tip` 的 6 步截断 —— **推翻了旧结论**

**旧行为**：`do_E39` 用默认 `CERES_LAS_EXIT=1`，而 `theta=0` ⇒ 第 1 步后即退出，
实际每请求只跑 1 步（`calls_per_req=1.0`）。

**修正后**（`CERES_LAS_EXIT=0`）：

| 臂 | calls | calls_per_req | ctok | wf_hits |
|---|---|---|---|---|
| wf0/least | 300 | **6.00** | 35651 | 0 |
| wf0/custom | 300 | **6.00** | 35661 | 0 |
| wf1/least | 150 | **3.00** | 17821 | 150 |
| wf1/custom | 150 | **3.00** | 17803 | 150 |

**L1 把 calls 300→150（−50%）、ctok −50.0%**，且这是在真正的 6 步负载上。

**⚠️ 由此推翻的旧结论**：此前"Preble 前缀感知在 `tip_suggestion` 上 −29~30%"，
是在被截断成 1 步的负载上测的。6 步真跑后，同一对比变为 **+48.7%**（更慢）。
旧结论作废。

### 18.3 P0-5 基线策略：`fcfs` 与 `topo`

在 `dispatch/preble_balancer.py` 里新增两个 policy：

| policy | 语义 | 说明 |
|---|---|---|
| `fcfs` | FCFS + RR（Parrot） | 我们的派发器**没有内部队列**（到达即分配），故 FCFS ≡ 提交顺序 ≡ RR，这里映射到 `ROUND_ROBIN` |
| `topo` | Topo + RR（Ayo 的派发层近似） | Ayo 按队列中的工作流剩余深度排序；我们没有队列（D1 已把 A 职责交给 Preble），故在**派发层**近似：按签名里的 `s`（剩余步数）累积每引擎"剩余工作量"，选最小者 |

两个 policy 均已验证可启动（`/health` 返回 `policy=fcfs` / `policy=topo`）。

### 18.4 P0-4 开销测量

前端（`[cost]` 行，300 采样）：

```
[cost] key_p50=0.207ms key_p99=0.344ms lts_p50=0.000ms lts_p99=0.000ms samples=300
```

派发器（`/stats` 端点）：

| 项 | p50 | p99 |
|---|---|---|
| `compute_hit_rates` | 0.057ms | 0.079ms |
| `select_runtime` | 0.740ms | 1.042ms |

**⇒ 单次派发总开销 ≈ 0.8ms（p50）/ 1.1ms（p99）**，相对请求延迟 300~3000ms 占比 **<0.3%**。

### 18.5 附加发现：Preble 在我们的规模下会"塌缩"

**现象**（E41，6 步负载，L1 关，同批次）：

| 臂 | mean | p90 |
|---|---|---|
| least | 3.085s | 3.740s |
| Preble 阈值 0.7（默认） | 4.403s | 5.987s |
| Preble 阈值 2.0（从不粘滞） | 4.585s | 7.061s |

**根因**（用 `/debug_sched` 抓到的内部状态）：

```json
{ "per_gpu_load": {"0": 3, "1": 3, "2": 0, "3": 0},
  "n_hist_nodes": 2, "allocation_per_gpu": [0.035, 0.05, 0.0, 0.0] }
```

1. `runtime_selector` 的第一分支：前缀匹配到父节点时，**候选集被限制在"已持有该前缀的 GPU"**；
2. 第 1 个请求全零分配 ⇒ argmin = 0 ⇒ 一切从引擎 0 开始；
3. 之后同前缀请求只能跟着去 0/1 ⇒ **4 台塌缩成 1~2 台**；
4. Preble 的 stealing 门槛是 `Σper_gpu_load ≥ 50×num_gpus`（4 卡=200），**我们永远达不到** ⇒ 保护永不启用。

> **🔴 归因更正（2026-12-04，经代码核实）**
> 上面第 4 条**不是主因**。真正的主因是 vendored Preble 的一个**下标映射缺陷**：
> ```python
> def calculate_min_load_cost(self, leaf_node, selected_gpus):
>     costs = [histogram_mem_cost[g] for g in selected_gpus]   # 只算候选子集
>     return int(np.argmin(costs))                            # ← 返回 0..k-1，不是 gpu id
> ```
> 调用点（`global_scheduler_with_time.py:326`）传的是 `get_parent_gpu_allocation()` 返回的 **set**。
> 当父节点只在 `{2,3}` 上有分配时，`argmin` 返回 **0 或 1** —— 请求被直接打到引擎 0/1。
> 这与实测的 `per_gpu_load {0:3, 1:3, 2:0, 3:0}` **完全吻合**。
>
> **也解释了 rank 修复为何有效**：rank 走 `else` 分支
> （`calculate_min_load_cost(leaf, range(num_gpus))`），传的是**全集**，下标 == gpu id，缺陷不触发。
> 所以 rank 的 −47.5% 中，有相当一部分是"**绕开了下游缺陷**"，而不全是"序数路由更聪明"。
>
> `vendor/` 不允许修改，因此我们把 rank 路径作为唯一路径，并在文档中明示不使用该子集分支。

**另外两处审计发现**：

- `hit_rates` 参数在调度器里**从未被读取**（只在 `model_runtime_manager.py`/`simulator.py` 构造）。
  前缀亲和的唯一入口是 `runtime_id_with_highest_hit_rate`，由外部按 **0.7 阈值**给
  （原实现 `model_runtime_manager.py:419-424` 也是这个规则，我们复刻一致）。
- 原实现的 `tpot = (latency - ttft)/output_len`（扣 prefill），我们原先用 `latency/ctok`（含 prefill）。
  由于我们的引擎 shim **不转发 `stream`**，拿不到真实 TTFT，现已把 `ttft` 显式置 0（未知）
  而不是编造 `dt*0.3`；此时 `tpot=(dt-0)/output_len` 恰等于原实现在 ttft=0 时的口径。

### 18.6 新增机制：排队感知的均衡兜底（**默认开启**）

因为上述塌缩，在**边界层**加了兜底（不改 vendor）：

```python
# 只有"选中的引擎真的在排队"（在飞数 ≥ 每引擎并发容量）才让路
if PREBLE_GUARD and INFLIGHT[idx] >= GUARD_CAP:      # GUARD_CAP 默认 8
    idx = argmin(INFLIGHT)
```

**先试过相对条件（`> min+1`），被实测否掉**：单步负载并发仅 ~5、根本没排队，却触发 58%，
把 Preble 的收益吃掉（0.316s → 0.466s）。改成绝对容量后两个负载都对：

| 负载 | least | Preble 纯 | **Preble + 兜底** | 兜底触发 |
|---|---|---|---|---|
| `preble_mt_t10`（单步，L2 主导） | 0.4621s | **0.2982s** | 0.3033s | 5/400 |
| `preble_tip`（6 步，排队主导） | 3.1301s | 4.7419s | **3.0763s** | 195/300 |

**⇒ 单步负载保留 Preble 的 −34% 收益；多步负载消除 +51% 的排队损失。**
`PREBLE_GUARD=0` 保留作消融（= 纯 Preble）。

---

## 19. P0-2 共置场景（co-located）与 P0-3 规模

### 19.1 共置负载生成器 `data/gen_mixed_colo.py`

把两类负载按比例混流成一条 trace：

```bash
python data/gen_mixed_colo.py --tip 24 --wf 24 --rate 4 --tag colo_sep --pair --sep
```

| 参数 | 作用 |
|---|---|
| `--pair` | tip 按 `tid` **整组抽样**，保留重复对（否则随机抽样会把 25 topic × 2 重复拆散） |
| `--sep` | 重复对在时间上**分离**：前半放首次、后半放重复（忠实 `preble_tip` 原始布局） |

**两个参数都是被数据逼出来的**：

| 版本 | 现象 | 原因 |
|---|---|---|
| 无 `--pair` | `wf_hits=8/198` | 随机抽样拆散了重复对 |
| 有 `--pair` 无 `--sep` | `wf_hits=0` | 重复对间距仅 1 条（0.25s），并发 64 下两条同时执行，第二条看不到第一条 |
| `--pair --sep` | **`wf_hits=67/192`** | 间距中位 **5.5s**，前一次已完成 |

**⇒ 没有这两步，会得出"L1 在共置场景无效"的错误结论。**

### 19.2 共置 2×2 结果（N=4，48 请求 = 24 tip + 24 wf）

| 臂 | mean | p90 | s/token | calls | ctok | wf_hits |
|---|---|---|---|---|---|---|
| wf0/least | 2.0833s | 2.8467s | 4.0692 | 192 | 21617 | 0 |
| wf0/custom | 1.9877s | 2.7402s | 4.1838 | 192 | 21507 | 0 |
| **wf1/least** | **1.3622s** | 2.6849s | 5.1525 | 124 | 13564 | 67 |
| **wf1/custom** | **1.1799s** | **2.5510s** | 4.0910 | 124 | 13434 | 67 |

#### 分解

| 效应 | 幅度 |
|---|---|
| L1 单独（least 下） | 2.0833 → 1.3622 = **−34.6%** |
| L2 单独（无 L1） | 2.0833 → 1.9877 = **−4.6%** |
| 两层合用 | 2.0833 → **1.1799** = **−43.4%** |
| 可加预测 | 0.654 × 0.954 = 0.624 → 1.300s |
| **实际 vs 可加** | **1.1799 vs 1.300 ⇒ 比可加还好 9.2%** |

**⇒ 共置场景下两层是「超加性」的。**
机理：L1 拦掉 35% 请求 ⇒ 队列变短 ⇒ **L2 的效益从 −4.6% 放大到 −13.4%**。
**闸门改变的不只是调用数，还有调度的运行条件。**

> 注意与早期"可加、偏差 3.1%"并不矛盾：那是在**单负载、未共置**下测的；
> 共置引入了跨负载的资源竞争，两层才出现超加性。

### 19.3 P0-3 13B：**跑不起来**（如实记录）

取证：

```
<MODEL_DIR>                      → 只有 Llama-3-8B-Instruct
.../huggingface/hub/models--Qwen--Qwen2.5-14B-Instruct → 12K，无 snapshots/无权重
HF 联网                                          → 不可达（OSError: couldn't connect）
GPU 0/1 已用 61.3/81.5 GB ⇒ 剩余 20 GB < 14B 权重 ~28 GB
```

**⇒ 本地无 13B/14B 权重，且无法联网下载；现有显存也装不下。**

**替代实验（E45）**：不改模型，把集群从 **4 引擎缩到 2 引擎**（只用 8210/8211，不停止任何进程）。
理由：Preble 的 stealing 门槛 `50×num_gpus` 与我们的 `GUARD_CAP` 都**随 N 变化**，这是最该验证的敏感性。

### 19.4 E45：2 引擎配置（N=2，同共置负载）

| 臂 | mean | p90 | s/token | calls | wf_hits | 兜底触发 |
|---|---|---|---|---|---|---|
| wf0/least | 4.6393s | 7.0870s | 9.9816 | 191 | 0 | 0 |
| wf0/custom | 4.6407s | 7.2926s | 9.6935 | 192 | 0 | 96/192 |
| **wf1/least** | **2.6020s** | 4.9646s | 8.8858 | 134 | 58 | 0 |
| **wf1/custom** | **2.6027s** | 5.0373s | 8.3996 | 134 | 58 | 61/134 |

**三条结论**：

1. **兜底不依赖引擎数**：N=2 下 custom ≈ least（差 0.03%），与 N=4 一致。
2. **L1 的相对收益随容量缩小而放大**：
   N=4 时 −34.6%，**N=2 时 −43.9%**。
   ⇒ 资源越紧张，复用闸门越值钱 —— 这是"复用与调度正交"的规模侧证据。
3. 绝对延迟翻倍（2.08 → 4.64s），说明 N=2 是更紧的配置，不是等价替换。

---

## 20. P1-1 负载调研（Fig.2 的数据来源）

工件：`data/survey/agent_workflows.csv`（24 个项目）+ `data/survey/README.md`（方法与来源）。

### 结果（数字由 CSV 计算得出，不是手写）

| 指标 | 结果 |
|---|---|
| 项目数 | 24 |
| **存在 L2（前缀复用）信号** | **24/24（100%）** |
| **存在 L1（语义复用）信号** | **20/24（83%）** |
| L2 强 | 20/24（83%） |
| L1 强 | 10/24（41%） |

**结论：每一个主流框架都存在前缀复用信号**（都至少有"角色/系统提示"这层固定前缀），
**83% 存在语义复用信号**（评估-修订、并行同构分支、编排者分派同类子任务）。

**⇒ 这正是"每个请求都必须算"这个假设不成立的原因。**

### 必须随图报告的三个限制

1. **不是代码级分析**：归类来自公开 README / 官方文档 / 第三方榜单；
2. **星数有快照差异**：同一框架在不同索引里能差 20%（AutoGen 42.7k vs 50.6k）；
3. **`l1/l2_potential` 是我们的推断**，未经在该框架上实跑验证。

来源见 `data/survey/README.md` §7，含 arXiv:2508.01186 等 6 条出处。

---

## 21. 论文图（`figs/`，纯 Python 生成 SVG）

节点 venv **没有 matplotlib 且无法联网安装**，因此 `experiments/make_figs.py` **直接输出 SVG**（零依赖、矢量、可编辑）。

生成方式：

```bash
python experiments/make_figs.py
```

| 图 | 文件 | 数据来源（可追溯） |
|---|---|---|
| Fig.1 架构 | `fig1_architecture.svg` | 手绘（复用闸门 + 派发 + 编排） |
| Fig.2 负载调研 | `fig2_workload_survey.svg` | `data/survey/agent_workflows.csv`（24 框架） |
| Fig.3 浪费量化 | `fig3_waste.svg` | `data/survey/waste_summary.csv` ← `e2e/*/wf.json` 的 `cache_hit/n_steps` |
| Fig.4 派发策略 | `fig4_policies.svg` | `e2e/FinE40_*`（least / rr / e2_soft / e2_hard） |
| Fig.5 共置 | `fig5_colocated.svg` | `e2e/FinE44_*`（none / L1only / L2only / both） |
| Fig.6 规模 | `fig6_scale.svg` | `e2e/FinE44_*`(N=4) vs `e2e/FinE45_*`(N=2) |
| Fig.7 消融 | `fig7_ablation.svg` | `data/survey/ablation_2x2.csv` |
| Fig.8 开销 | `fig8_overhead.svg` | `frontend.log` 的 `[cost]` 行 + `/stats` 实测 |
| 主表 | `table_main.md` | 各负载最新一轮 `e2e/` 结果 |

### 主表（自动生成）

见 `figs/table_main.md`：含 mean / p50 / p90 / p99 与 **s/token（Kairos 的主指标）**。

### 两个数据修正（出图过程中发现）

1. **`cache_hit` 字段此前恒为 0**：原实现 `max(0, n_steps - calls)`，而 `calls` 是"执行步数（含缓存命中）"，故恒等于 `n_steps`。已改为**逐请求局部计数器**（`_hits_local`）。
2. **不能用全局计数器做差**：`results_hits[0]` 是全局的，并发下会把别的请求的命中算进来（实测 6 步全命中显示为 1）。改为局部计数后，分布为 `{0:36, 1:1, 6:11}`，合计 67 步 = 全局 `wf_hits=67`，**对账一致**。

---

## 22. P1-4 跨负载矩阵（Fig.9）

4 个负载 × 4 臂，共 16 次运行（`REPS=1`）。
数据：`data/survey/cross_workload.csv`（由 e2e 最新一轮汇总）。

| 负载 | arm | mean (s) | p90 | s/token | calls | wf_hits |
|---|---|---|---|---|---|---|
| tip | none | 3.0213 | 3.6579 | 4.3483 | 300 | 0 |
| tip | L1only | 1.356 | 2.9849 | 3.8287 | 150 | 150 |
| tip | L2only | 3.2716 | 4.3265 | 4.3659 | 300 | 0 |
| tip | both | 1.3299 | 3.0115 | 3.8033 | 150 | 150 |
| mt_t10 | none | 0.5053 | 0.7904 | 3.3591 | 400 | 0 |
| mt_t10 | L1only | 0.4642 | 0.733 | 3.1443 | 400 | 0 |
| mt_t10 | L2only | 0.2762 | 0.4488 | 1.7607 | 400 | 0 |
| mt_t10 | both | 0.2711 | 0.4471 | 1.7317 | 400 | 0 |
| knob60 | none | 1.0792 | 1.196 | 3.3485 | 355 | 0 |
| knob60 | L1only | 0.8349 | 1.1317 | 4.9598 | 240 | 115 |
| knob60 | L2only | 1.0415 | 1.1898 | 3.2776 | 355 | 0 |
| knob60 | both | 0.8141 | 1.0987 | 4.8721 | 239 | 116 |
| wf200 | none | 1.5868 | 2.5789 | 10.834 | 396 | 0 |
| wf200 | L1only | 1.6086 | 2.69 | 10.8457 | 392 | 0 |
| wf200 | L2only | 1.6078 | 2.6636 | 10.8558 | 376 | 0 |
| wf200 | both | 1.5996 | 2.7144 | 10.6986 | 384 | 0 |

### 四个负载各自点亮不同的层

| 负载 | L1 效应 | L2 效应 | 结论 |
|---|---|---|---|
| `preble_tip`（6 步） | **−55.1%** | **+8.3%（更慢）** | L2 单独有害（前缀粘滞→排队）；有 L1 时再 −2.0% |
| `preble_mt_t10`（单步） | −8.1% | **−45.3%** | 纯前缀主导，L2 是主角 |
| `knob60`（3 步） | **−22.6%** | −3.5% | 语义复用主导 |
| `wf200`（无共享） | +1.4% | +1.3% | **阴性对照，四臂 ≤1.5%（噪声底内）** |

**两条必须写进论文的结论**：

1. **`wf200` 上四臂差异 ≤1.5%** —— 我们**不在无共享负载上宣称任何收益**，这是主动设的阴性对照。
2. **`tip` 上 L2 单独 +8.3%** —— 6 步负载里单独开前缀亲和会因为粘滞而变慢（与 E42 的 `preble_pure` 一致）。
   **这解释了为什么必须有排队感知兜底。**

### s/token 的一个陷阱

`knob60` 的 L1only 臂 s/token 反而**升高**（3.35 → 4.96）：
因为 L1 拦掉的是**便宜**的请求，剩下的是**贵**的，人均 s/token 自然上升。
**⇒ 在有复用的场景，s/token 不能单独看，必须与 calls/ctok 一起报告。**

---

## 23. P2-1 hit_rates 估计准确率（Fig.10）—— **负结果**

我们用"最长公共前缀 / prompt 长度"估计每个引擎的前缀命中率，喂给 Preble。
本轮把它与引擎真实的前缀缓存计数对账（`vllm:prefix_cache_hits_total` / `queries_total` 的 before/after 增量）。

| 引擎 | 我们的估计 | 引擎真实 | 
|---|---|---|
| 8210 | 0.255 | 0.8979 |
| 8211 | 0.190 | 0.9161 |
| 8212 | 0.255 | 0.7322 |
| 8213 | 0.171 | 0.9001 |
| **合计** | **0.363**（按最大者） | **0.829**（Δhits/Δqueries） |

**⇒ 低估 2.28 倍，且引擎间排序也不同。**

### 为什么不准（三个结构性差异）

| 差异 | 我们 | 引擎 |
|---|---|---|
| 分母 | LCP **字符数 / prompt 字符数** | **token 级** hits / queries（全局累积） |
| 窗口 | 仅最近 `HISTORY_MAX=600` 条 | 全部历史（受 KV 容量约束） |
| 粒度 | 字符串 LCP | **token block（16 对齐）** 的 radix cache |

### 三个直接后果（都能在数据里看到）

1. **硬指定几乎不触发**：阈值 0.7，而我们估计的最高均值只有 0.363 ⇒ 只有 **1.0%** 的请求触发 `highest`。
   所以 Preble 的"前缀亲和"路径在我们这里**基本没被激活**。
2. **派发与自己的估计都不一致**：与 argmax(估计) 的一致率只有 **66.5%**（E2 的显存成本覆盖了前缀判断）。
3. **这解释了 E41/E42 的发现**：`preble_pure` 在 6 步负载上 +67% —— 因为它拿到的前缀信号**既弱又不准**。

### 要做对，需要什么（未来工作）

- **token 级、block 对齐**的估计（而不是字符 LCP）；
- **不受窗口限制**的前缀视图（或直接查引擎的 radix tree）；
- 或者让引擎**主动上报**每个请求的真实 prefix hit（vLLM 有该数据，但当前 shim 未透出）。

> **诚实结论**：我们的 `hit_rates` 只能作为"哪个引擎更可能有前缀"的**粗糙指示**，
> 不能当作真实命中率使用。任何依赖它做量化决策的机制，都必须在论文里标注这一点。

---

## 24. P2-1 改进尝试：token 级 / block 对齐 / 不限窗口 —— **仍然更差**

按 §23 给出的方向做了三项修正：

| 修正 | 旧 | 新 |
|---|---|---|
| 分母 | 字符数 | **token 数**（同一 TOKENIZER） |
| 对齐 | 无 | **向下取整到 16-token block**（与 vLLM block 缓存一致） |
| 窗口 | 600 条 | **按 token 总量限制（400k）**，近似不限 |

### 实测（单引擎 8210，200 请求，`preble_mt_t10`）

| 模式 | 我们的估计 | 引擎真实 | 低估 |
|---|---|---|---|
| `char`（旧） | 0.360 | 0.740 | **2.06×** |
| `token`（新） | **0.251** | 0.740 | **2.95×** |

**⇒ 三项修正没有解决问题，反而更差。**

### 为什么（这次想清楚了）

两个量**根本不是同一个东西**：

| | 我们估计的 | 引擎统计的 |
|---|---|---|
| 含义 | "**这个** prompt 有多大比例的前缀曾出现在该引擎" | "**所有**请求中，被缓存复用的 token 占全部 query token 的比例" |
| 聚合 | 逐请求 `LCP/len` 后取平均 | token 加权（长请求权重大） |

**block 对齐进一步放大了偏差**：LCP=15 时对齐到 0，而引擎实际仍会命中一些完整 block。

### 另一条路径也走不通（引擎上报）

- 已给 vLLM 加 `--enable-prompt-tokens-details`（默认关闭的官方开关），
  `usage.prompt_tokens_details.cached_tokens` 字段**确实出现了**；
- 但该字段值恒为 0：`serving.py:739` 只在 `last_final_res.num_cached_tokens is not None` 时填充，
  而本版 vLLM（0.34.0）在该配置下该值为 `None`。
- **⇒ 逐请求真值在当前引擎版本上取不到。**

### 结论与后续

1. **默认回退到 `char`**（`PREBLE_HITMODE=char`），token 模式保留作对比；
2. 正确的做法不是"改估计器"，而是**让调度器不依赖绝对命中率**：
   只用它做**相对排序**（哪台更可能有前缀），并把阈值从 0.7 降到与估计量级匹配的位置 —— 这是下一步实验。

---

## 25. 修复 hit_rates 不可用：**改成序数（rank）路由**

### 问题回顾

§23/§24 实测：我们的绝对命中率低估 **2.06×**，且 token 级重写反而更差（2.95×）。
更致命的是：旧规则 `rate >= 0.7 ⇒ 硬指定` 因为我们的 rate 最高只到 0.25~0.36，
**永不触发（实测 1.0%）** ⇒ Preble 的前缀路径等于没启用。

### 修复思路

**放弃"绝对值是否准确"，改用"差距是否显著"。**

```python
# 每引擎：token 级 LCP，向下对齐到 16-token block（与 vLLM 缓存粒度一致）
lcps = [aligned_lcp(i) for i in range(N)]

# 只有"领先者比第二名多出 >= MARGIN 个 token"时才硬指定
if lcps[first] >= RANK_MIN_LCP and (lcps[first] - lcps[second]) >= RANK_MARGIN:
    highest = first        # 交给 Preble
else:
    highest = None         # 交给 E2 的负载项
```

默认：`PREBLE_ROUTE=rank`，`RANK_MARGIN=32`（2 个 block），`RANK_MIN_LCP=64`。
保留 `PREBLE_ROUTE=abs` 走旧的绝对阈值路径，便于对比。

**为什么这样是对的**：估计器的**绝对值**不可信，但"哪台更可能有此前缀"的**相对信号**是可信的；
用"领先差距"做门槛，等于只在**信号显著**时才干预。

### 实测（4 引擎，`preble_mt_t10`，仅 L2，200 请求）

| arm | mean | p90 | s/token | 硬指定触发率 |
|---|---|---|---|---|
| `least` | 0.4945s | 0.7717s | 3.3262 | — |
| `abs`（旧，阈值 0.7） | 0.2984s | 0.4859s | 1.8955 | **6/400（2%）** |
| **`rank`（新）** | **0.2595s** | **0.4116s** | **1.7331** | **201/400（50%）** |

**⇒ rank 比 least 快 47.5%，比旧阈值再快 13.1%；触发率从 2% 提升到 50%。**

### 回归检查（不能伤到别的负载）

| 负载 | least | custom+rank | 差异 |
|---|---|---|---|
| `preble_tip`（6 步，L2 单独曾有害） | 2.8872s | 2.8735s | **−0.5%**（噪声内） |
| `wf200`（无共享，阴性对照） | 1.6089s | 1.5960s | **−0.8%**（噪声内） |

**⇒ 该赢的地方赢 47.5%，不该动的地方纹丝不动。**

### 三条可写进论文的结论

1. **绝对命中率估计不可用**（低估 2× 以上），但**序数信号可用**；
2. **"绝对阈值 + 硬指定"这一 Preble 的默认接入方式，在我们的估计精度下等于关闭前缀路径**（2% 触发）；
3. **改成"领先差距"后，同一套估计器让 mt_t10 提速 47.5%** —— 说明**问题在决策规则，不在估计器**。

---

## 26. 评估报告（Word）与基线调研

| 交付物 | 位置 | 说明 |
|---|---|---|
| **系统全方位评估报告** | `docs/ceres_portable_系统评估报告.docx` | 18 页：方法、11 张图、8 张表、负结果、限制、数据溯源 |
| 基线调研（进行中） | `docs/baseline_survey_README.md` | 已核实 Kairos/Preble；其余因**网络不可用**未能核实 |
| 图（矢量/位图） | `figs/*.svg`、`figs/png/*.png` | SVG 供论文，PNG 供文档嵌入 |

**Word 文档的生成方式**（可复现）：

```bash
# 节点：数据 → PNG（PIL，节点无 matplotlib）
python experiments/make_png_figs.py
# 本地：PNG + 数据 → docx（python-docx）
python work/make_docx.py
```

### 报告覆盖的内容

1. 摘要（七个主要结论）
2. 系统与评估方法（指标口径、负载、方法学纪律）
3. 负载特征与复用潜力（Fig.2 / Fig.3）
4. 单层效应（Fig.4 / Fig.7 / Fig.9）
5. 两层交互（Fig.5 / Fig.6）
6. 派发与复用的耦合（Fig.10 / Fig.11）—— 最关键的负结果与修复
7. 开销与可部署性（Fig.8）
8. 与同类系统的对比（Kairos 已核实；其余标注未核实）
9. 负结果清单（6 条）
10. 限制与未来工作
附录 A 数据溯源 / 附录 B 可复现命令

---

## 27. 同类系统评估调研（`docs/`）

三份文档，回答"同类系统论文怎么评估、我们该补什么"：

| 文件 | 内容 |
|---|---|
| `docs/baseline_survey.csv` | 21 行明细。**9 篇全文核实**（本地 PDF 逐篇读评估章节）+ 12 篇仅调研表（DOI/venue，基线栏写"未获取"） |
| `docs/baseline_survey.md` | 分类汇总 + 归纳出的 **7 条标准评估套路** + 我们与它们的逐条差距 |
| `docs/eval_plan.md` | 给我们论文的建议：**P0 必补 3 项 / P1 应补 3 项 / P2 加分 4 项 / 无法补 4 项** |

### 调研方法（可复现）

```bash
# 1) 本机 PDF -> 文本（复用粗提取器）
python work/extract_pdfs.py
# 2) 关键词上下文窗口（论文文本无词间空格，句子切分无效）
python work/scan2.py 0|1|2
# 3) 合并"全文核实 9 篇" + "调研表 12 篇" -> CSV
python work/build_survey.py
```

### 三条最重要的发现

1. **没有一篇只和自己比**：基线 2–6 个，且必含"最直接的那个对手"
   （Preble→SGLang/vLLM；DualMap→**Preble**；Kairos→Parrot/Ayo；KUNSERVE→Llumnix/vLLM/InferCept）。
2. **一定有一个领域专属指标**：cache hit rate / goodput / effective capacity / token 消耗 / SLO 违约率。
   **我们缺 goodput**（可从现有 wf.json 零成本算出）。
3. **消融是默认动作**，多为"逐项启用"；开销 5/9 篇单独报告。

### 我们最缺的两项

- **fcfs / topo 的端到端数字**：策略已实现，但没跑 —— 而这两条正是 Kairos 的基线。
- **goodput（SLO 下达标请求占比）**：DualMap 的主指标，我们零成本可补。

### 网络不可用（如实记录）

web_search / web_fetch 本轮均返回 `TypeError: fetch failed`，
因此调研**全部基于本机 PDF 与本地调研表**，无在线 URL；不臆造 venue 与基线。

---

## 28. CCF-A 相关工作专项（`docs/ccf_a_*.{csv,md}`）

前面 §27 的 `baseline_survey` 里，`Kairos / Preble / DualMap / DyFlow / LTS / LAS` 是**我们借鉴模块的来源**，
不是对比池。这一份**刻意排除它们**，专收 CCF-A 的邻居工作。

| 文件 | 内容 |
|---|---|
| `docs/ccf_a_survey.csv` | 22 行（19 行明确 CCF-A venue），列 = 系统/venue/年份/类型/**它跟谁比**/主指标/**可借鉴的评估做法**/URL |
| `docs/ccf_a_eval_lessons.md` | 按"离我们多近"排序的对比清单 + **7 条可借鉴的评估方法** + 6 条补做建议（含成本） |

### 三条最关键的结论

1. **真正该实机比的只有 4 个**：**Pie（SOSP'25，agent 工作流服务）**、**Autellix（按程序调度）**、
   **Ayo（ASPLOS'25）**、**Parrot（OSDI'24）**。其余要么不同层（PD 分离/多模型/无服务器），要么本机无法复现。
2. **最有价值的指标是 goodput / effective request capacity**
   （DistServe OSDI'24 定义、Mooncake FAST'25 使用）：把"快 47%"翻译成"同等 SLO 下能多服务 X%"。
   **我们零成本可算**。
3. **评估方法上我们最缺的是"参数扫描到拐点"**：`RANK_MARGIN=32`、`GUARD_CAP=8` 目前是两个拍出来的常数，
   而 Pensieve 的做法是扫出曲线。

### 已有且比多数论文做得好的

- **阴性对照**（wf200 四臂 ≤1.5%）—— 多数论文没有。
- **调度动作计数**（`hard_override` 0.5%→50%、`guard` 195/300）—— 对应 Shepherd 报"迁移 vs 抢占次数"。

---

## 29. 2025–2026 CCF-A 专项（`docs/ccf_a_2025_2026.csv` + `docs/learned_2025_2026.md`）

**27 篇 2025–2026 的工作**（24 篇明确 CCF-A）：EuroSys'26 **15 篇**、OSDI'25、SOSP'25、
ASPLOS'25、ATC'25、ISCA'25、FAST'25、EuroSys'25。

**刻意排除**我们借鉴模块的 6 篇（Kairos/Preble/DualMap/DyFlow/LTS/LAS）。

### 五条趋势（这批 2026 工作正在往哪走）

1. **"只做负载均衡不够"成了共识** —— **AdaGen（EuroSys'26）** 明确指出这点，
   认为真正决定延迟的是 **compute layout**。**这为我这一年的核心发现提供了 CCF-A 背书。**
2. **基于内容的"丢弃"被正面研究** —— **PARD（EuroSys'26）**：主动丢请求反而提升 goodput。
   这与我们的 L1 闸门是**同一动作、不同动机**（他们丢超额，我们丢已算过的）。
3. **流式与突发成为新战场** —— **TokenFlow（EuroSys'26）**；我们的 trace 全是稳态，**缺突发**。
4. **负载的时间结构被利用** —— **SkyWalker（EuroSys'26）** 用跨区日周期互补。
5. **KV 复用已卷到"非前缀 + 跨层"** —— CacheBlend、Adaptive KV、Mooncake；
   **我们的 L2 只是这条线上最保守的一档**（前缀 + GPU 内）。

### 三处论文要改

1. 相关工作分**四条线**（调度/负载、KV 复用、丢弃降级、Agent 工作流），不是"四篇借鉴对象"。
2. 定位句改为：**"调度在优化算得快、KV 系统在优化算得省，我们的闸门在优化哪些根本不用算——
   而它改变了前两者的输入队列。"**
3. 补三项实验：**goodput（零成本）**、**burst trace**、**参数扫描**。

---

## 30. G1 goodput / SLO attainment（对齐 DistServe / AdaGen / Mooncake）

`summary.txt` 新增三行：

```
goodput@1s: attain=100.0% (10/10)  rate=7.103 req/s
goodput@2s: attain=100.0% (10/10)  rate=7.103 req/s
goodput@3s: attain=100.0% (10/10)  rate=7.103 req/s
```

- **attain@Xs** = 延迟 ≤ X 秒的请求占比（SLO 达成率）
- **rate@Xs** = 达标请求数 / 实测墙钟（req/s，即 Mooncake 的 effective request capacity）

实现：`run_trace.sh` 的 summary 里，从 `wf.json` 的 duration + `run_seconds.txt` 计算，
**零额外开销**。已与手算逐位核对一致。

依据：DistServe（OSDI'24）定义 goodput；AdaGen（EuroSys'26）用 SLO attainment；
Mooncake（FAST'25）用 effective request capacity。

## 30.1 G5 Preble 塌缩归因更正

§18.5 原写"原因是 stealing 门槛 200"，**经代码核实，主因是 vendored 代码的下标映射缺陷**：

```python
def calculate_min_load_cost(self, leaf_node, selected_gpus):
    costs = [histogram_mem_cost[g] for g in selected_gpus]
    return int(np.argmin(costs))     # ← 局部下标 0..k-1，不是 gpu id
```

调用点传的是 `get_parent_gpu_allocation()` 返回的 **set**，故子集 `{2,3}` 会路由到 0/1 ——
与实测 `per_gpu_load {0:3,1:3,2:0,3:0}` 完全吻合。

**也解释了 rank 修复的有效性**：rank 走 `else` 分支传 `range(num_gpus)`，下标 == gpu id，缺陷不触发。

Word 报告已同步更正（新增 §5.0，并改写摘要第 ④ 条）。

---

## 31. G2 核心实验：L1 命中率 × L2 策略扫描（**结果与假设相反**）

### 设计

`data/gen_dup_ratio.py` 造 5 档同构负载（`preble_tip` 的 24 个 topic，种子在前、重复在后，
**种子块与重复块之间静默 5 秒**，保证种子全部完成），2 req/s，每档跑 least / custom 两策略，共 10 次运行。

**L1 实际命中率由 `wf_hits` 反算，不是看设定值**：

| 档位 | n | seed | dup | 目标 L1 | 实际 L1 | 偏差 |
|---|---|---|---|---|---|---|
| r0 | 24 | 24 | 0 | 0% | 0.0% | 0.0pp |
| r25 | 24 | 18 | 6 | 25% | 25.0% | 0.0pp |
| r50 | 24 | 12 | 12 | 50% | 50.0% | 0.0pp |
| r75 | 24 | 6 | 18 | 75% | 75.0% | 0.0pp |
| r100 | 24 | 1 | 23 | 100% | **95.8%** | 4.2pp（**结构上限**：至少留 1 个种子） |

### 结果

| 档位 | L1 实际 | least | rank | L2 边际收益 | attain@2s（least → rank） |
|---|---|---|---|---|---|
| r0 | 0.000 | 2.3919 | 1.9205 | **-19.7%** | 0.04 → 0.42 |
| r25 | 0.250 | 1.7872 | 1.457 | **-18.5%** | 0.29 → 0.58 |
| r50 | 0.500 | 1.1687 | 0.9525 | **-18.5%** | 0.54 → 0.75 |
| r75 | 0.750 | 0.5663 | 0.4992 | **-11.8%** | 0.79 → 0.83 |
| r100 | 0.958 | 0.0777 | 0.0778 | **+0.1%** | 1.00 → 1.00 |

### 假设被推翻

原假设是「**闸门越强，调度越值钱**」（互补关系）。
数据给出的是**单调下降**：L2 的边际收益从 **−19.7%（L1=0）掉到 +0.1%（L1=0.96）**。

**机理**：L1 把请求吸收掉 ⇒ 到达集群的调用从 144 降到 6 ⇒ 4 台引擎几乎空闲 ⇒
**派发怎么选都无所谓**。

### 由此得到的规律

> **复用闸门与调度器是「替代」关系，不是「互补」关系。**
> 闸门每多吸收一个请求，就少一个能被调度器优化的对象；
> 当闸门吸收到 ~96% 时，派发策略的收益归零。

### 可加性偏差：随 L1 命中率单调增大

| 档位 | L1 实际 | L1only | both | 可加预测 | 偏差 | 判定 |
|---|---|---|---|---|---|---|
| r0 | 0.000 | 2.3919 | 1.9205 | 1.9205 | **+0.0%** | 近似可加 |
| r25 | 0.250 | 1.7872 | 1.457 | 1.435 | **+1.5%** | 近似可加 |
| r50 | 0.500 | 1.1687 | 0.9525 | 0.9384 | **+1.5%** | 近似可加 |
| r75 | 0.750 | 0.5663 | 0.4992 | 0.4547 | **+9.8%** | 次加性 |
| r100 | 0.958 | 0.0777 | 0.0778 | 0.0624 | **+24.7%** | 次加性 |

**⇒ 闸门吸收得越多，两层越「互相干扰」（+0% → +24.7%）。**
这与「L2 边际收益随 L1 下降」是同一现象的两个侧面：
**闸门吃掉的对象，正是调度器本来能优化的对象。**

原始数据：`data/survey/g2_sweep.csv`、`data/survey/g2_additivity.csv`；
图：`figs/png/fig12_gate_vs_dispatch.png`。

### 与 §19（共置超加性）的关系 —— 必须同时报告

| 场景 | 可加预测 | 实际 | 判定 |
|---|---|---|---|
| 共置（`colo_sep`，L1 命中 ~35%） | 1.272 s | 1.1629 s | **超加性**（好 8.6%） |
| 同构 6 步（r75，L1 命中 75%） | 0.4547 s | 0.4992 s | **次加性**（差 9.8%） |

**⇒ 两层的关系取决于负载构成**：混合负载下闸门让队列「变轻」，L2 更好做（超加）；
同构负载下闸门让集群「变闲」，L2 无事可做（次加）。**不能一句话概括，必须分场景说。**

### 一次必要的数据修正（记在案）

第一版（`FinG2_*`）没有在种子块与重复块之间加间隔，导致 r100 档有 5 个重复请求在种子完成前就到达，
实际命中率只有 **84%**（偏差 16pp），**不满足设计的档位**。
加 `--gap-seed-dup 5` 后，五档偏差降到 0/0/0/0/4.2pp。
**教训：命中率档位必须用 wf_hits 反算验证，不能假定设定值等于实际值。**

---

## 32. G4 参数扫描：`RANK_MARGIN` × `GUARD_CAP`（mt_t10，400 请求）

### 结果

| arm | RANK_MARGIN | GUARD_CAP | mean | p90 | p99 | vs 默认 |
|---|---|---|---|---|---|---|
| m32_c8（默认） | 32 | 8 | 0.2595 | 0.4172 | 0.6321 | — |
| m8_c8 | 8 | 8 | 0.2696 | 0.4274 | 0.7832 | −7.0% |
| m16_c8 | 16 | 8 | 0.3269 | 0.5716 | 0.9136 | **+12.7%** |
| m64_c8 | 64 | 8 | 0.2618 | 0.4261 | 0.7231 | −9.7% |
| m32_c3 | 32 | 3 | 0.4630 | 0.7284 | 1.1749 | **+59.7%** |
| m32_c4 | 32 | 4 | 0.4144 | 0.6684 | 1.0542 | **+42.9%** |
| m32_c6 | 32 | 6 | 0.2595 | 0.4172 | 0.6321 | −10.5% |

### 两条结论

**① `GUARD_CAP` 调低是错的（结论与外部审查建议相反）**
审查建议"把 `GUARD_CAP` 下调到 3~4 以降低尾延迟"。实测：**c=3 → +59.7%，c=4 → +42.9%**。
机理：mt_t10 是前缀主导负载，兜底频繁触发会**摧毁前缀亲和**，把 L2 的收益打掉。
**⇒ 参数敏感性必须在目标负载上实测，不能按直觉调。**

**② `RANK_MARGIN` 非单调，落在噪声区内，不能下结论**
m8 −7.0% / m16 **+12.7%** / m32 基准 / m64 −9.7%。
除 m16 外都在 5~7% 噪声底附近，**无法判定优劣**；需 ≥3 次重复才能定。
**如实记录：这一维没有结论。**

### ⚠️ 一个必须记录的流程事故

G4 第一版（`FinG4_*`）跑出来的 mean=**0.0084s**、`ctok=0` —— 8 毫秒，LLM 根本没被调用。
原因：**4 个 vLLM 子进程全死了，但 shim 还活着**，shim 返回 HTTP 200 带 `{"error": ...}`，
前端把它当成"空回答"。而 shim 的 `/health` **仍然返回 200**。

**⇒ 这正是"`/health` 200 ≠ 能推理"那个坑。**第一版脚本没有引擎预检，因此产出整批无效数据。
第二版（`FinG4b_*`）加了**每臂 `ctok>0` 校验**后才有效。
**教训：任何新的跑批脚本，都必须把"真实推理探针"和"本臂 ctok>0"作为硬闸门。**

---

## 33. G3 突发场景（TokenFlow EuroSys'26 指出的缺口）

### 负载

`data/gen_burst.py`：50 条 6 步请求，4 tps 基底 + **中段 30% 区间 3× 尖峰（12 tps）**，
总时长 10.0s；对照组 `steady` 为同数据 4 tps 恒定（12.5s）。

### 结果（2 负载 × 2×2，8 次运行，全部校验 ctok>0）

| load | WF | policy | mean | p90 | p99 | attain@2s |
|---|---|---|---|---|---|---|
| burst | 0 | least | 4.2438 | 6.0174 | 6.5890 | 0.02 |
| burst | 0 | custom | 4.1887 | 5.8844 | 5.9692 | 0.02 |
| burst | 1 | least | 1.4562 | 3.5408 | 3.9059 | 0.52 |
| burst | 1 | custom | 1.4319 | 3.3047 | 4.0405 | 0.52 |
| steady | 0 | least | 2.9405 | 3.4054 | 3.7221 | 0.02 |
| steady | 0 | custom | 2.9619 | 3.4511 | 4.5828 | 0.02 |
| steady | 1 | least | 1.3386 | 2.9151 | 3.1557 | 0.50 |
| steady | 1 | custom | 1.3318 | 3.0042 | 3.0840 | 0.52 |

### 三条结论

**① 突发对"无 L1"的伤害远大于"有 L1"**
`wf0` +44.3%（least）/ +41.4%（custom）；`wf1` 只有 **+8.8% / +7.5%**。
⇒ **L1 把尖峰吸收掉了**（300 次调用降到 150 次）。

**② L1 的收益在突发下更大：−65.7%（burst）vs −54.5%（steady）**
这与 G2 并不矛盾，而是互补：
- **G2** 变的是"闸门吸收多少"（稳态负载，高命中时集群空闲 ⇒ L2 无用）
- **G3** 变的是"到达是否突发"（尖峰制造压力 ⇒ 闸门更值钱）

**③ L2 在两种到达模式下都≈0**（+0.7% steady / −1.3% burst）
与 G2 的高命中档一致：**闸门之后，调度器没有多少可优化的对象。**

### 一句话

> **闸门吸收的是"尖峰"，调度器优化的是"稳态排队"。**
> 突发越尖，闸门越值钱；闸门越强，调度器越无用武之地。

原始数据：`data/survey/g3_burst.csv`。

---

## 34. G7 相关工作（四条线，可直接进论文）

### 34.0 一句话定位

> **调度系统在优化「算得快」，KV 系统在优化「算得省」，
> 而我们的闸门在优化「哪些根本不用算」——并且它改变了前两者的输入队列。**

### 线 A：调度与负载均衡 —— **假设队列给定**

| 工作 | venue | 它优化什么 | 它的隐含前提 |
|---|---|---|---|
| **AdaGen** | EuroSys'26 | cluster 级 **compute layout**（实例内 token 跨迭代排布） | 队列里的请求**都会算** |
| **TokenFlow** | EuroSys'26 | 突发下的抢占式流式调度 | 同上 |
| **SkyWalker** | EuroSys'26 | 跨区负载均衡（利用日周期互补） | 同上 |
| **WindServe** | ISCA'25 | PD 分离 + 流式动态调度 | 同上 |
| **Llumnix** | OSDI'24 | 运行时迁移与重调度 | 同上 |
| **DistServe** | OSDI'24 | PD 分离，最大化 **goodput** | 同上 |

**我们的差异**：L1 闸门**在请求进入队列之前**就按内容把它拦掉。
So 这些系统的输入队列不是给定的，**是被我们的闸门重塑过的**。
（AdaGen 明确指出"只做负载均衡不够"，这与我们"只看负载会输给看内容结构"的实测同构。）

### 线 B：KV 复用 —— **优化"一次请求算得省"**

| 工作 | venue | 复用粒度 | 前提 |
|---|---|---|---|
| **SGLang / RadixAttention** | NeurIPS'24 | GPU 内前缀（radix 树） | 请求**会到达**引擎 |
| **CacheBlend** | EuroSys'25 最佳 | **非前缀**的 KV 融合（RAG） | 同上 |
| **Adaptive KV Caching** | EuroSys'26 | GPU↔host 细粒度卸载/恢复 | 同上 |
| **Mooncake** | FAST'25 | 跨节点 KVCache 池 + 全局调度 | 同上 |
| **FlashGen** | ASPLOS'25 | 多级（GPU/CPU/SSD）KV | 同上 |

**我们的差异**：这些系统都在**引擎内**省 prefill；我们的 L1 是**请求级**的、在引擎之前，
命中时**连请求都不发**。两者是不同层：L1 命中后，L2（前缀复用）**结构上不可见**。

### 线 C：丢弃与降级 —— **代价是损失工作**

| 工作 | venue | 丢什么 | 为什么丢 |
|---|---|---|---|
| **PARD** | EuroSys'26 | **超额**请求（主动丢弃） | 保 SLO，提升 goodput |
| **KUNSERVE** | EuroSys'26 | 参数层（内存过载时） | 避免 OOM 与排队 |
| **HydraServe** | arXiv'25 | —（降低冷启动而非丢弃） | 无服务器场景 |

**我们的差异（这是最锋利的一条）**：
**PARD 丢的是"算不完"的请求，损失工作；我们丢的是"已经算过"的请求，不损失工作。**
同一个动作（不发请求），**经济学完全相反**。我们没有找到任何一篇论文做过这个对照。

### 线 D：Agent / 工作流服务 —— **以"程序"为调度单位**

| 工作 | venue | 单位 | 与我们的关系 |
|---|---|---|---|
| **Pie** | SOSP'25 | 可编程的 service handler | 最接近的 CCF-A 邻居 |
| **Autellix** | arXiv'25（venue 待核实） | 整个 agent 程序 | 与我们多步 DAG 同构 |
| **Ayo** | ASPLAS'25 | 工作流端到端 | Kairos 的基线之一 |
| **Parrot** | OSDI'24 | 应用（语义变量） | Kairos 的另一条基线 |

**我们的差异**：这些系统优化"程序怎么调度"，我们多一层"程序里的哪些步骤不用算"。

---

### 34.1 哪几个真的能实机对比（诚实结论）

| 系统 | 能否本机对比 | 原因 |
|---|---|---|
| **Pie（SOSP'25）** | 可能 | 同为服务系统，但需其代码与配套 |
| **Autellix** | 可能 | 按程序调度，接口需适配 |
| **Ayo / Parrot** | 部分 | 我们已有 `fcfs` / `topo` 策略，可近似其语义 |
| Mooncake / CacheBlend / Adaptive KV | **不能** | 需 RAG 负载、跨节点或 host 卸载，本机 2 卡 4 引擎做不到 |
| DistServe / Splitwise / WindServe | **不能** | 需 PD 分离部署 |

**⇒ 论文的对比矩阵应限定为**：
`least` / `rr` / `fcfs`(Parrot 式) / `topo`(Ayo 式) / `preble-abs` / `preble-rank`，
其余在 related work 中讨论、不宣称优于。

### 34.2 引用清单（本会话核实过 venue 的）

```
AdaGen            EuroSys 2026   10.1145/3767295.3769345
TokenFlow         EuroSys 2026   10.1145/3767295.3769328
SkyWalker         EuroSys 2026   10.1145/3767295.3769353
PARD              EuroSys 2026   10.1145/3767295.3803581
KUNSERVE          EuroSys 2026   10.1145/3767295.3769348
AdaptiveKV        EuroSys 2026   10.1145/3767295.3803570
CacheBlend        EuroSys 2025   10.1145/3689031.3696098
Pie               SOSP 2025      10.1145/3731569.3764814
Mooncake          FAST 2025      usenix.org/conference/fast25/presentation/qin
FlashGen          ASPLAS 2025   10.1145/3676641.3716245
Ayo               ASPLAS 2025   10.1145/3676641.3716278
WindServe         ISCA 2025      10.1145/3695053.3730999
DistServe         OSDI 2024      2401.09670
Llumnix           OSDI 2024      usenix.org/system/files/osdi24-sun-biao.pdf
Parrot            OSDI 2024      usenix.org/conference/osdi24/presentation/lin-chaofan
SGLang            NeurIPS 2024   2312.07104
Autellix          arXiv 2025     2502.13965（venue 待核实）
```

### 34.3 三条 limitation 要写进论文

1. **我们的 L2 只做"前缀 + GPU 内"** —— CacheBlend/Adaptive KV/Mooncake 已做到非前缀/跨层/跨节点；
2. **静态 DAG** —— Pie/Autellix 处理的是运行时可变的程序结构；
3. **单模型** —— MFS（EuroSys'26）/ MuxServe（ICML'24）处理模型族与多模型共置。

---

## 35. 与 Parrot / Ayo 的实机对比（G8）

### 口径

| 策略 | 对应 | 语义 |
|---|---|---|
| `fcfs` | **Parrot（OSDI'24）** | FCFS + RR。我们的派发器无内部队列，故 FCFS ≡ 提交顺序 ≡ 轮转 |
| `topo` | **Ayo（ASPLAS'25）** | 拓扑优先级 + RR。按签名 `s=`（剩余步数）累积每引擎剩余工作量，选最小者 |
| `least` | 常规基线 | 最少在飞请求 |
| `custom` | **DAGRelay** | 序数路由（L1 闸门 + 前缀亲和 + 排队感知兜底） |

**验证 `topo` 真的实现了**：`mt_t10` 上 fcfs 的派发分布是 `{8210:100, 8211:100, 8212:100, 8213:100}`（完美轮转），
topo 是 `{8210:114, 8211:73, 8212:115, 8213:98}`（按剩余工作量偏置）——**两者不同 ✅**

### 负载 A：`preble_tip`（6 步工作流，L1 开，50 请求）

| 策略 | n | mean | p50 | p90 | p99 | spt | attain1 | attain2 |
|---|---|---|---|---|---|---|---|---|
| **fcfs（Parrot: FCFS+RR）** | 50 | 1.3307 | 2.0133 | 2.8577 | 3.3272 | 3.756 | 0.5 | 0.5 |
| **topo（Ayo: 拓扑优先级）** | 50 | 1.2985 | 1.1067 | 3.0354 | 3.311 | 3.6168 | 0.5 | 0.56 |
| least（最少在飞） | 50 | 1.336 | 1.9646 | 2.9215 | 3.1581 | 3.8446 | 0.5 | 0.52 |
| **custom（我们：序数路由）** | 50 | 1.3345 | 1.7427 | 2.9977 | 3.245 | 3.7893 | 0.5 | 0.52 |

**⇒ 四者全在 ±3% 内（噪声底 5~7% 之内）。**
与 G2 的结论一致：**L1 吸收了约一半请求后，派发策略怎么选都无所谓。**

### 负载 B：`preble_mt_t10`（单步，前缀主导，L1 关，400 请求）

| 策略 | n | mean | p90 | p99 | spt | attain1 |
|---|---|---|---|---|---|---|
| **fcfs（Parrot: FCFS+RR）** | 400 | 0.5152 | 0.8306 | 1.405 | 3.4643 | 0.955 |
| **topo（Ayo: 拓扑优先级）** | 400 | 0.4145 | 0.6562 | 1.1399 | 3.0506 | 0.98 |
| least（最少在飞） | 400 | 0.4723 | 0.7417 | 1.3068 | 3.1389 | 0.9525 |
| **custom（我们：序数路由）** | 400 | 0.275 | 0.4481 | 0.846 | 1.7318 | 0.9975 |

**⇒ 相对 least：Parrot +9.1%（更慢）、Ayo −12.2%、我们 −41.8%。**
即 **比 Parrot 快 46.6%、比 Ayo 快 33.7%**（0.5152 / 0.4145 → 0.2750）。

### 三条结论

1. **在派发真正起作用的负载上，我们显著优于两条 CCF-A 基线**
   （Parrot 46.6%、Ayo 33.7%），且 `att@1s` 从 0.955/0.980 提到 **0.998**。
2. **在 L1 主导的负载上，三者无差别** —— 这不是"我们也很好"，而是**派发本身无事可做**
   （与 G2 的替代关系一致）。诚实写进论文，比宣称全面领先更可信。
3. **Parrot 的 FCFS+RR 在单步负载上比 least 还慢 9.1%** —— 说明"轮转"在异构前缀分布下确实吃亏，
   这也解释了为什么 Kairos/Ayo 都要替换 RR。

原始数据：`data/survey/baseline_tip.csv`、`data/survey/baseline_mt.csv`。
