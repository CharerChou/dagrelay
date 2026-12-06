# DAGRelay 代码说明书

> **这份文档写给谁**：第一次接触本仓库、要**审查代码并提出优化方案**的工程师或 AI。
> **它不写结论、不写实验数字**（那些在 `docs/` 与 `figs/`），只讲：**系统是什么、每个机制在哪个文件的哪几行、怎么跑、坑在哪**。
> 读完你应该能在不看代码的情况下画出调用链，并知道该怀疑哪里。

---

## 0. 阅读前必须知道的 4 件事

1. **本仓库是"单机多引擎 + 一个派发器"的架构**，不是分布式集群。所有实验在 2×H100、4 个 vLLM 引擎上完成。
2. **`vendor/` 是冻结的第三方代码**（Preble，Apache-2.0）。里面有已知 bug（见 §10.1），我们**不改它**，只在适配层绕过。
3. **默认配置不等于评估配置**。代码里有几个默认值会让机制"看起来启用、实际不生效"，其中最关键的是 `CERES_WF_PLAN_MODE`（见 §9.2）。**评估时必须显式覆盖**。
4. **`e2e/` 与 `data/datasets/`、`data/traces/` 不入库**（`.gitignore` 排除）：运行产物与数据集只留在实验机。仓库里只有**生成脚本**（`data/gen_*.py`、`experiments/make_wf4par.py`）。

---

> **⚠️ 分支标注**：本文描述的主干 = `main`。
> 少数条目带 **(branch)** 标记，表示只存在于尚未合并的 `work/las-queue-signal` 分支。
> 审查 `main` 时请把它们当作"不存在"。

## 1. 系统一句话与全景

**DAGRelay 是一个面向智能体工作流的 LLM 服务系统**：它把一次请求执行成一张 DAG（工作流），并在**两个层级**上做复用 ——

- **L1（答案级）**：某个子问题算过了，直接返回缓存答案，**连请求都不发**；
- **L2（前缀级）**：请求必须发时，把它送往前缀 KV 更可能命中的引擎，省掉 prefill。

外加两个控制面：**排队兜底**（引擎拥堵时强制改派）与 **LAS**（并行冗余步骤只跑一个）。

```
                 ┌──────────────────────────────────────────────┐
   Trace 驱动 ─▶ │  workflow/engine.py  main()  → run_workflow() │  ← DAG 执行（DyFlow）
                 │     每步：算缓存键 → 查 L1 → 未命中就调模型     │
                 └───────────────┬──────────────────────────────┘
                                 │ transport/client.py  ask_direct()
                                 ▼
                 ┌──────────────────────────────────────────────┐
                 │  dispatch/preble_balancer.py  /generate       │  ← L2 派发 + 兜底
                 │  选引擎：序数路由(rank) → 兜底(guard)          │
                 └───────────────┬──────────────────────────────┘
                                 │ HTTP POST /generate
                                 ▼
     ┌───────────────┬───────────────┬───────────────┬───────────────┐
     │ runtime/vllm_api_server.py  8210   8211        8212        8213 │  ← shim
     │        （薄适配层，转发 + 统计）                                │
     └───────┬───────┴───────┬───────┴───────┬───────┴───────┬───────┘
             ▼               ▼               ▼               ▼
        9210 vLLM       9211 vLLM       9212 vLLM       9213 vLLM        ← 真正的推理
```

**端口规律**：shim 在 `8210..8213`，它 spawn 的 vLLM 子进程在 `shim端口 + 1000`，即 `9210..9213`。

---

## 2. 目录地图（看到什么该去哪个文件）

| 路径 | 是什么 | 先看这几处 |
|---|---|---|
| `run.sh` | **唯一入口**（check/engines/stop/selftest/protocol/smoke/phases） | L1-16 用法注释 |
| `env.sh` | 环境默认值（`CERES_ROOT`/`CERES_PY`/`CERES_MODEL`/`CERES_ENG_BASE`/`NENG`） | 39 行，全读 |
| `workflow/engine.py` (974) | **DAG 执行器**：`main()` L69、`run_workflow()` L119、`do()` L267、`run_one()` L683、`safe_run()` L841 | `do()` 是全部机制的交汇点 |
| `workflow/structure.py` (192) | DAG 结构工具：关键路径、拓扑序 | `_critical_path_remaining` |
| `workflow/answers.py` (160) | 答案解析与判分：`extract_answer()` L26、`correct()` L117、`run_mbpp()` L100 | `correct()` 决定一切准确率 |
| `dispatch/preble_balancer.py` (623) | **L2 派发器**（评估主用）：`compute_hit_rates_tokens()` L131、`build_router()` L201、`generate()` L261、`/stats` L505、`/ledger` L534 | `generate()` 是派发主逻辑 |
| `dispatch/balancer.py` (1608) | **另一套派发器**（DualMap 双哈希 + 结构优先级 + 老化） | 与 preble_balancer **二选一**，见 §3.3 |
| `dispatch/orchestrator.py` (184) | **另一条执行路径**：`/solve` → Runtime.handle（DyFlow 主循环 + LAS）→ 每算子走 balancer | 评估脚本**不走这条**，见 §3.3 |
| `dispatch/preble_boot.py` (62) | 导入 Preble 前替换 HF tokenizer（节点无外网） | 全读 |
| `dispatch/signature.py` (71) | 结构签名 `s/b/m`（剩余步/分支/模式） | `build()` |
| `decide/gate.py` (162) | **LAS 门控**：`_las_enabled()` L28、`_las_note_queue()` L66、`_las_pressure()` L92、`_las_gate()` L123 | 全读，很短 |
| `transport/client.py` (153) | HTTP 客户端：`_post()`、`ask_direct()`、`BackendError` | `ask_direct()` 是所有模型调用的唯一出口 |
| `memory/store.py` (126) | LTS 语义缓存（容量/淘汰） | `_lts_enforce_capacity()` |
| `core/constants.py` (106) | **进程内全局状态**：`_PLAN_CACHE` L80、`_PLAN_USE` L84、`_LTS_SVC` L88、`_SIG_MEASURED` L100、`_STOP` L102 | 所有可变全局变量都在这里 |
| `runtime/vllm_api_server.py` (240) | **引擎 shim**：转发 `/generate`、补旧指标名、spawn vLLM 子进程 | `generate()`、`main()` |
| `runtime/start_engines.sh`、`scripts/start_engines.sh` | 起 N 个引擎（顺序，等 serving） | `GPU_UTIL`/`MAX_SEQS` 等 |
| `Kairos/serving/run_trace.sh` (557) | **评估器**：按 trace 发请求、采集指标、写 `summary.txt` | §6 专讲 |
| `Kairos/serving/cache_key.py` | `make_key()`：结构化缓存键 | 被 engine 调用 |
| `Kairos/serving/sig.py` | 签名构造 | — |
| `Kairos/serving/frontend.py` (9) | **只是壳**：`from workflow.engine import main` | 别被文件名骗了 |
| `experiments/run_all_final.sh` | 全部实验 phase 定义（`run.sh e30` 等） | 找历史实验怎么跑 |
| `experiments/make_figs.py` / `make_png_figs.py` | 出图（SVG / PIL-PNG） | 读 `data/survey/*.csv` |
| `data/gen_*.py` | 负载生成器（混合/突发/重复率/多轮） | 数据集不在库，要自己生成 |
| `docs/*.md` | 调研、评估方案、审查协议 | 结论性内容在这 |
| `figs/` | 图（11 SVG + 12 PNG） | — |
| `vendor/preble_src/` | **冻结**上游 Preble | 只读，改了就违反协议 |

---

## 3. 一条请求的完整链路（务必按顺序读）

### 3.1 入口
`Kairos/serving/run_trace.sh` 启动两样东西：**引擎 shim**（若未启动）与**派发器**，然后用 `workflow/engine.py` 的 `main()` 作为前端进程，按 trace 文件的时间戳发请求。

`main()`（`engine.py:69`）解析参数 → 构造 `run_one` → 由 `safe_run()`（L841）包一层异常处理 → 多线程 `worker()`。

### 3.2 单请求：`run_workflow()`（`engine.py:119`）
1. 读数据集一行的 `steps`，构造 `steps` 字典与依赖图；
2. **`CERES_WF_PLAN_MODE` 决定是否重写 DAG**（见 §9.2 —— 这是最容易被忽略的一步）；
3. 进入 `while` 主循环：每轮算 `ready`（依赖已满足的步）；
4. **LAS 拦截**（`engine.py` 中 `if _las_mode and _las_final is None and len(ready) >= 2:`）：
   若同时就绪的兄弟步"确实是重复任务"，只跑第一个，`_las_gate()` 通过就整体提前结束；
5. 否则逐 step 调 `do(sid)`（L267）。

### 3.3 `do(sid)` —— 全部机制的交汇点
按顺序做五件事：

| 步骤 | 代码位置 | 说明 |
|---|---|---|
| ① 生成缓存键 | `engine.py:380-425` | `_step_key` → `"step:"+reuse_key`；否则 `make_key("struct", ...)` |
| ② 键上加指纹 | L405-425 | 模型版本 `_MODEL_FP` + 生成长度预算 + stop 语义；**数据集自带 reuse_key 时再加 prompt 指纹** |
| ③ 查 L1 | L~430 | `_WF_CACHE.get(_ckey)`，命中就**直接返回，不发请求** |
| ④ 调模型 | `ask_direct()` → `transport/client.py` | 经派发器 → shim → vLLM |
| ⑤ 写回 L1 | L~560 | **只有非空成功响应才写**（失败不污染） |

### 3.4 派发：`preble_balancer.py:generate()`（L261）
1. 编码 prompt → `compute_hit_rates_tokens()`（L131）算"每引擎的最长公共前缀（token，已按 16 对齐）"；
2. **序数路由**：领先第二名 ≥ `RANK_MARGIN`(32) 且绝对前缀 ≥ `RANK_MIN_LCP`(64) → 硬指定该引擎；否则交回 Preble 的计分器；
3. **兜底 guard**：若选中引擎在飞数 ≥ `GUARD_CAP`(8)，改投最闲引擎，并**把记账搬到最终引擎**（`sel_idx` → `idx`，见 L312-350）；
4. 转发；失败分类为 `timeout`(504)/`backend`(502)/`conn`；
5. **只有成功才写前缀历史**（`TOK_HIST`/`HISTORY`）；
6. 回写 Preble 的 `finish_request`；异常时按"是否已扣账"决定是否补账（L418-462）。

### 3.5 两套并存的东西（**审查重点**）

| 层 | 评估实际用 | 仓库里还有另一套 | 怎么区分 |
|---|---|---|---|
| 执行器 | `workflow/engine.py` 的 `main()+run_workflow()` | `dispatch/orchestrator.py`（`/solve` 路径，`Runtime.handle`） | 评估用 `MODE=wf` 走前者；`MODE=route` 才用 `ask_orchestrator` |
| 派发器 | `dispatch/preble_balancer.py` | `dispatch/balancer.py`（DualMap 双哈希 + SRID 优先级 + 老化，1608 行） | 看 `run_trace.sh` 启动哪个：`dispatch/preble_balancer.py --port 8280` |

**这两对是历史叠加的产物**，同一个概念有两份实现。审查时请先确认你评的是哪一份 —— 这也是当前最大的结构债（§10.5）。

---

## 4. 机制说明书

### 4.1 L1：答案级复用（语义缓存）
- **在哪**：`workflow/engine.py` 的 `_WF_CACHE`（定义在 `core/constants.py:78`）+ 键构造 L380-425。
- **键的构成**：`step:<reuse_key>|<cfg:模型@mtime|预算|stop语义>`；若 `reuse_key` 来自数据集（非自动生成），追加 `|p:<prompt sha1 前12位>`。
- **为什么这么做**：`reuse_key` 只保证"语义同一"，不保证"有效 prompt 同一"（数据集里存在常量键被多题共用）。指纹是防误命中的闸。
- **自动键**：叶子步若无 `reuse_key`，用 `skey_body`/`own_prompt` 经 `_skey_normalize()` 生成，并打 `_skey_auto=True`（由构造保证等价，故不加 prompt 指纹）。
- **写入条件**：`_seen_now >= CERES_LTS_MIN_SEEN` 且 `str(txt).strip()` 非空。
- **观测**：`[wf_cache] hits=N n_req=M`；每请求 `cache_hit` 字段。
- **失败语义**：L1 命中 ⇒ **不发请求** ⇒ `ctok=0`，但该请求 `ok=True`（这是合法成功，不是失败）。

### 4.2 L2：前缀感知派发
- **在哪**：`dispatch/preble_balancer.py`。
- **前缀知识**：`TOK_HIST[i]`（每引擎最近请求的 token 序列，`TOK_BUDGET=400000`）、`HISTORY`（600 条 char 级）。
- **两种度量**：`HITMODE=char`（默认，字符 LCP）与 `token`（token LCP，按 16 对齐）。**实测 token 更差**（block 对齐把 LCP 15→0），保留仅为对比。
- **路由模式**：`PREBLE_ROUTE=rank`（默认，序数）或 `abs`（绝对阈值 `PREBLE_HIT_THRESHOLD=0.7`）。**abs 在本规模几乎不触发**（实测 0.5%），故默认 rank。
- **底层**：`build_router()`（L201）构造 `DataParallelRequestRouter` + `GlobalSchedulerWithTime`（vendor），策略由 `PREBLE_POLICY` 选：`custom`/`least`/`round_robin`/`fcfs`/`topo`/`random`。
- **观测**：`/stats`（开销 p50/p99、guard 计数、逐引擎 ok/fail/timeout）、`/ledger`（账本）、`/health`、`/debug_sched`（Preble 内部状态）。

### 4.3 排队兜底（guard）
- **在哪**：`preble_balancer.py` L~380-400（`GUARD_CAP`/`GUARD_SLACK`）。
- **规则**：选中引擎 `INFLIGHT[idx] >= GUARD_CAP` ⇒ 改投最闲引擎。
- **为什么需要**：vendored Preble 的重平衡门槛是 `Σper_gpu_load ≥ 50×num_gpus`（4 卡=200），在本规模永不触发 ⇒ 前缀粘滞会把 4 台收缩成 1–2 台。
- **账本正确性**：改派后必须把 `select_runtime` 记在旧引擎的那一笔搬到新引擎，否则 `least` 的 `outstanding` 会漂移；`finish_request` 抛异常时只补"确实没扣"的一笔（`PREBLE_LEDGER_FIX` 控制，默认 1）。

### 4.4 LAS：并行冗余步提前退出
- **在哪**：`decide/gate.py`（全部）+ `engine.py` 的 LAS 拦截块。
- **触发前提**（缺一不可）：
  1. `len(ready) >= 2`（同一时刻有兄弟步就绪）；
  2. 全部 `kind ∈ {solve, vote}`；
  3. 依赖集合相同；
  4. **"确实是重复"的证据**：要么都有相同 `reuse_key`，要么都无键且后续兄弟 `suffix` 含 `"again"`。
- **门控式**：`(θ − w·pressure + pfx_w·prefix_ema) ≤ 0` 则退出。
  - `θ = CERES_LAS_THETA`（默认 0.0 ⇒ **恒真**）
  - `pressure` 默认来自"最近耗时 / 中位数 − 1"；**(branch)** `CERES_LAS_USE_QUEUE=1` 时改用真实在飞数 EMA（`_LAS_Q`，由派发器响应的 `inflight_max` 喂入）
  - `w = CERES_LAS_PW`（默认 0.15）
- **计点**：`[las_exit] mode= exit=/ skip_steps= theta=`；**(branch)** `[las_trig] see2/all_solve/same_dep/dup_ev/branch/gate_pass`（只统计，不改行为）。

### 4.5 DyFlow：工作流执行
- **在哪**：`workflow/engine.py`（执行）+ `workflow/structure.py`（结构）+ `dispatch/signature.py`（签名）。
- **能力**：拓扑序、并行派发、`vote` 聚合、`combine` 汇总、`plan` 步、每步 `own_prompt`/`suffix`。
- **注意**：`combine`/`plan`/`vote` 的输出预算被统一截到 `min(_mt, 64)`（`engine.py:408`），复杂汇总可能被截断（§10.4）。

### 4.6 DualMap（另一套派发器）
- **在哪**：`dispatch/balancer.py`。
- **思路**：两个独立哈希把请求映射到两个候选实例，按系统状态二选一（power-of-two-choices）+ 结构优先级 + 老化防饿死。
- **状态**：**当前评估脚本不使用**。若要评估它，需改 `run_trace.sh` 里启动的那条命令。

---

## 5. 运行时与引擎

- `runtime/vllm_api_server.py`（240 行）是 **shim**：
  - `POST /generate` → 转发到 `127.0.0.1:(port+1000)/v1/completions`；
  - `GET /metrics` → 把 vLLM 新指标名补回旧名（`vllm:gpu_cache_usage_perc` ← `vllm:kv_cache_usage_perc`）；
  - `GET /stats` → 逐端口 `ok/backend/timeout/other`；
  - **`/health` 只证明 shim 活着，不证明能推理**（见 §10.2）；
  - 启动时 spawn vLLM 子进程，参数由 `GPU_UTIL`/`MAX_MODEL_LEN`/`MAX_SEQS`/`CERES_QUANT`/`CERES_SPEC` 等决定。
- **端口**：shim `8210..8213`，子进程 `9210..9213`；派发器默认 `8280`（`--port` 可改）。
- **模型**：`CERES_MODEL` 指向本地权重目录（`Llama-3-8B-Instruct`）。

---

## 6. 测量系统：`Kairos/serving/run_trace.sh`（557 行）

这是**唯一**产出论文数据的地方。它做四件事：

1. **前置检查**：引擎真实推理探针（`/generate` 返回 `completion_tokens ≥ 1`），不是只看 `/health`；
2. **按 trace 发请求**：`TRACE` 文件是时间戳列，`REQS` 条，`CONC` 并发；
3. **采指标**：请求前后各抓一次 `/metrics`（Prometheus），算 TTFT/TPOT/前缀命中增量；
4. **算汇总**写 `summary.txt`：

| 行 | 含义 |
|---|---|
| `records=.. ok=.. failed=.. timeout=..` | 总记录 / 成功 / 失败 / 超时 |
| `mean= p50= p90= p99= max=` | **只统计成功请求**（失败无有效 duration） |
| `acc=.. acc_ok=..` | 全部口径 / 仅成功口径 |
| `s/token:` | `1000 × duration / ctok`（Kairos 主指标） |
| `goodput@Xs: attain=..% (.. / N issued; ok=.. fail=..)` | **分母 = 全部发出请求**，失败/超时算不达标 |
| `failed_kinds={backend:n, timeout:m}` | 失败分类 |

**约定**：`ok=True` 且 `duration=None` 不可能同时出现；`ctok=0` 只允许出现在"L1 全命中"的成功请求上。

---

## 7. 运行手册

```bash
# 环境
export CERES_MODEL=/path/to/Llama-3-8B-Instruct
cd /opt/ceres                      # 本仓库根

./run.sh check                     # 自检（不占 GPU）
./run.sh engines                   # 起 N 个引擎（顺序启动，每个等 serving）
./run.sh smoke                     # 冒烟：10 请求，应输出 [llm_stat] calls=23 ctok=1472
./run.sh selftest                  # 代码自检（30 通过 / 0 失败 / 若干 SKIP）
./run.sh protocol                  # 协议检查（基线文件未被改动、配置一致）
./run.sh stop                      # 停引擎与派发器
./run.sh phases                    # 列出 run_all_final.sh 的所有 phase
./run.sh e30                       # 跑某个 phase
```

**单次自定义实验**的骨架（评估脚本都在 `experiments/run_all_final.sh` 里）：

```bash
PYTHONPATH="$PWD/vendor/preble_src/_stubs:$PWD/vendor/preble_src/preble:$PWD" \
PREBLE_POLICY=custom PREBLE_FEED_HITS=1 PREBLE_RUNTIMES="http://127.0.0.1:8210/generate,..." \
  nohup $PY dispatch/preble_balancer.py --port 8280 > /tmp/disp.log 2>&1 &

env BASE=8210 N=4 SKIP_ENGINE_START=1 BAL_EXTERNAL=1 BAL_PORT=8280 \
    TAG=my_run MODE=wf DATASET=... TRACE=... REQS=50 CONC=8 MAX_TOKENS=128 \
    CERES_TRANSPORT=direct \
    bash Kairos/serving/run_trace.sh
# 结果在 e2e/my_run_<HHMM>/：wf.json / summary.txt / frontend.log / metrics_*.txt
```

---

## 8. 环境变量（按机制分组，共 ~120 个）

| 组 | 变量 |
|---|---|
| 全局 | `CERES_ROOT` `CERES_PY` `CERES_MODEL` `CERES_ENG_BASE` `NENG` `MAX_TOKENS` |
| 引擎 | `GPU_UTIL` `MAX_MODEL_LEN` `MAX_SEQS` `CERES_QUANT` `CERES_SPEC` `CERES_SPEC_TOKENS` `CERES_PREFIX_CACHE` `CERES_KV_BYTES` |
| 工作流 | `CERES_WF_CACHE` `CERES_WF_SKEY` `CERES_STEP_KEY` `CERES_CACHE_KEY` `CERES_WF_BUDGET` `CERES_LTS_MIN_SEEN` `CERES_LTS_MAX_ENTRIES` `CERES_PLAN_CACHE` `CERES_PLAN_VERSIONS` |
| **plan 模式** | **`CERES_WF_PLAN_MODE`**（`dynamic`/`basic`/`rich`/`static`）`CERES_WF_PLAN_INJECT` `CERES_DYN_MIN_CP` `CERES_DYN_SOLVE_TOKENS` |
| 派发 | `PREBLE_RUNTIMES` `PREBLE_POLICY` `PREBLE_ROUTE` `PREBLE_RANK_MARGIN` `PREBLE_RANK_MIN_LCP` `PREBLE_HITMODE` `PREBLE_HIT_THRESHOLD` `PREBLE_BLOCK` `PREBLE_TOK_BUDGET` `PREBLE_HISTORY` `PREBLE_FEED_HITS` `PREBLE_FORCE_SOFT` |
| 兜底 | `PREBLE_GUARD` `PREBLE_GUARD_CAP` `PREBLE_GUARD_SLACK` `PREBLE_LEDGER_FIX` `PREBLE_FORWARD_TIMEOUT` |
| LAS | `CERES_LAS_EXIT`（`0`/`1`/`probe`，**默认 1**）`CERES_LAS_THETA`（默认 0.0）`CERES_LAS_PW`（0.15）`CERES_LAS_PFXW` `CERES_LAS_PFX_ALPHA` `CERES_LAS_USE_QUEUE` `CERES_LAS_ALLOW_TEXT` `CERES_LAS_Q_ALPHA` `CERES_LAS_DEBUG` `CERES_LAS_TRIG_DEBUG` |
| 传输 | `CERES_TRANSPORT`（`direct`/`kafka`）`CERES_REQ_TIMEOUT` `CERES_STOP` `CERES_METADATA` `CERES_SHARED_PREAMBLE` |
| 观测 | `PREBLE_HITLOG` `PREBLE_HITLOG_PATH` `CERES_LOG_BODY` |

---

## 9. 不变量与"默认值陷阱"

### 9.1 不变量（改代码不能破坏）
1. **L1 命中 ⇒ 不发请求**：因此 `ctok=0` 的成功请求是合法的；下游统计必须允许。
2. **失败不写 L1、不写前缀历史**；失败请求 `duration=None`，不进延迟分布。
3. **SLO 分母 = 全部发出请求**，失败/超时算不达标。
4. **`vendor/` 不改**；需要它的 bug 就绕（§10.1）。
5. **改派后账本必须归零**：`/ledger` 的 `inflight`/`least_outstanding`/`decode_len_per_gpu` 在一批请求结束后应回到初值。
6. **smoke 是硬闸门**：`[llm_stat] calls=23 ctok=1472`。

### 9.2 ⚠️ `CERES_WF_PLAN_MODE` 默认 `dynamic`（最大陷阱）

- 默认值见 `workflow/engine.py:172`；`env.sh` **没有**覆盖它。
- 当 `_dyn=True` 且存在 `plan` 步、关键路径 ≥ `CERES_DYN_MIN_CP`(3) 时，引擎会**用 plan 生成的 JSON 子问题重写整张 DAG**（sid 变成 `d0/d1/d2`）。
- **后果一**：数据集里的 `reuse_key` **全部丢失** ⇒ LAS 的 `dup_ev` 恒假 ⇒ **LAS 永不触发**（实测 `dup_ev=1/35`）。
- **后果二**：你评的不再是"预定义静态工作流"，而是"动态重写后的图"。
- **正确做法**：评估静态图必须显式 `CERES_WF_PLAN_MODE=basic`（或 `static`）；用 `dynamic` 时要明确声明。
- 判据：看 `[dynamic-plan]` 日志行；`[las_trig] dup_ev=` 是否为 0。

### 9.3 LAS 默认 `CERES_LAS_EXIT=1`（开启）
- `decide/gate.py:28` 默认返回 `"1"`，即**默认开启**；`0` 才是关闭。
- 但 θ 默认 0.0 ⇒ 门控恒真；真正拦住它的是 §4.4 的四条前提。

---

## 10. 已知缺陷与设计债（**这就是给审查者的靶子**）

### 10.1 vendor 的下标映射缺陷（已确认，未修，只能绕）
`vendor/preble_src/preble/global_scheduler_with_time.py` 的 `calculate_min_load_cost()`：
```python
costs = [histogram_mem_cost[g] for g in selected_gpus]
return int(np.argmin(costs))      # ← 返回 0..k-1 的局部下标，不是 GPU id
```
调用方传入的是 **set**，于是候选子集 `{2,3}` 会路由到引擎 `0/1`。
我们因此**弃用该分支**，改走 `rank` 序数路由（其 `else` 分支传 `range(num_gpus)`，下标恰好等于 id）。

### 10.2 shim 的 `/health` 会撒谎
vLLM 子进程死了、shim 还活着时，`/health` 仍返回 200，`/generate` 返回 shim 自己的错误 JSON。
**判据**：必须看 `/stats` 的 `ok` 是否增长，或发一次真实 `/generate`。

### 10.3 LAS 的可测性依赖 DAG 有并行兄弟
- `wf200`（1 步）、线性链 DAG 上 LAS 天然无法触发；`preble_tip` 有并行但 `answer` 为空（无法判分）。
- 目前唯一"可判分 + 有并行"的负载是 `experiments/make_wf4par.py` 生成的 `wf4par`（必须配 `CERES_WF_PLAN_MODE=static`）。

### 10.4 `combine`/`plan`/`vote` 预算被统一截到 64
`engine.py` 中 `if _kind in ("plan","vote","combine"): _bud = min(_mt, 64)`。复杂汇总会被截断，导致 `extract_answer` 拿不到最终数字。

### 10.5 两套执行栈 / 两套派发器并存
`workflow/engine.py` vs `dispatch/orchestrator.py`；`dispatch/preble_balancer.py` vs `dispatch/balancer.py`。
**同一概念两份实现**，修改时极易改错地方。这是最大的结构债。

### 10.6 全局可变状态集中在 `core/constants.py`
`_PLAN_CACHE`/`_PLAN_USE`/`_PLAN_TRY`/`_LTS_SVC`/`_SIG_MEASURED`/`_STOP`/`_MSG_SEQ` 等均为**进程级全局**，并发下靠零散 `with lock` 保护；`_LAS_LAT`/`_LAS_Q` 在 `decide/gate.py`。审查时请逐个确认读写是否成对加锁。

### 10.7 每引擎前缀知识的复杂度
`_lcp_tokens_per_engine()` 每次请求遍历该引擎全部历史（最多 40 万 token），是 O(N_hist × L)。高并发下是热点。

---

## 11. 给审查者的建议路线（按此顺序，2 小时能摸透）

**先读 5 个文件**（约 2100 行）：`workflow/engine.py` → `dispatch/preble_balancer.py` → `decide/gate.py` → `transport/client.py` → `Kairos/serving/run_trace.sh`。

**然后回答这 10 个问题**（答不上来说明还没读懂）：

1. 一个请求从进入 `main()` 到拿到答案，经过哪些函数？在哪一步可能"不发请求就返回"？
2. L1 的键由哪几部分组成？为什么数据集自带的 `reuse_key` 还要额外加 prompt 指纹？
3. `rank` 路由与 `abs` 路由的判据差别是什么？为什么默认 `rank`？
4. guard 改派之后，Preble 与 `least` 的账本各记在哪？如果不搬账会怎样？
5. LAS 的四条前提分别是什么？为什么 `dynamic` 模式下它永不触发？
6. 失败请求在 `wf.json` 里长什么样？为什么 `duration` 是 `None` 而不是 0？
7. `summary.txt` 里 `attain` 的分母是什么？为什么不是成功请求数？
8. `/health` 返回 200 能不能说明引擎能推理？怎么才能确认？
9. `vendor/` 里那个 `argmin` bug 会造成什么现象？我们的 `rank` 路径为什么绕开了它？
10. 如果要新增一个派发策略，需要改哪几个文件？（提示：`build_router()` + 环境变量 + `/stats`）

**最后可以动手的方向**（按收益/风险排序）：
1. 把两套执行栈合并（§10.5）—— 收益最大、风险最高；
2. `_lcp_tokens_per_engine` 换增量索引 / radix（§10.7）；
3. 全局状态收拢到一个带锁的对象（§10.6）；
4. `combine` 预算解耦（§10.4）；
5. 把 `dynamic` 从默认值改掉，并重建 smoke 基线（§9.2）。

---

> **先读这个**：`docs/DECISIONS.md` 记录了三个已定型的决策
> （规划模式默认 `basic`、LAS 只对**并行冗余兄弟**触发、`PREBLE_FORCE_SOFT` 保持 0），
> 每条都带依据与验证方式。若你看到的外部总结与此冲突，**以代码 + DECISIONS.md 为准**。

## 12. 禁改区与协议

- **`vendor/` 冻结**：不改、不重排、不动许可证与署名（Apache-2.0，见 `NOTICE`）。发现 bug 就绕过，并在 `docs/` 记录。
- **`AGENTS.md`**：本仓库的协作铁律（提交即推送、未验证走 `work/` 分支、Codex 走 `codex/` + PR）。
- **不要提交**：`e2e/`、`*.log`、数据集、模型权重、任何凭据或内网地址（`.gitignore` 已挡，但请自查）。

---

## 附：常用观测命令

```bash
curl -s localhost:8280/stats   | python -m json.tool   # 派发开销 / 逐引擎成败
curl -s localhost:8280/ledger  | python -m json.tool   # 账本是否归零
curl -s localhost:8210/stats   | python -m json.tool   # 单引擎 ok/backend/timeout
curl -s localhost:8280/debug_sched                     # Preble 内部状态（custom 策略）
grep -E '\[llm_stat\]|\[las_exit\]|\[las_trig\]|\[wf_cache\]|\[dynamic-plan\]' e2e/<run>/frontend.log
```
