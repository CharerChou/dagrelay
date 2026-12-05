# CCF-A 相关工作调研：能拿来对比的，和能学评估方法的

> **这一份刻意排除**了我们借鉴模块的 6 篇（Kairos、Preble、DualMap、DyFlow、Learning to Share、LLM-as-Scheduler）——
> 那是"来源"，不是"对比池"。它们另见 `baseline_survey.csv`。
>
> **核验口径**：venue 与年份只写在检索结果里能看到的；**基线只在检索结果明确提到时填写，否则写"未核实"**。
> 明细 22 行见 `ccf_a_survey.csv`（其中 19 行是明确 CCF-A venue）。

---

## 一、能直接拿来当对比基线的（按"离我们多近"排序）

| 距离 | 系统 | venue | 它跟谁比 | 我们能怎么用 |
|---|---|---|---|---|
| **最近** | **Pie** | **SOSP'25** | vLLM、TGI | 面向 **agent 工作流**的服务系统，是与我们最接近的 CCF-A 邻居 |
| **最近** | **Autellix** | 2025 | vLLM 等 | 以"**程序**"为单位调度（跨调用依赖），与我们多步 DAG 同构 |
| 近 | **Ayo** | ASPLAS'25 | 未核实 | 工作流端到端编排，Kairos 已把它当基线 |
| 近 | **Parrot** | OSDI'24 | 未核实 | 应用级（语义变量）服务，Kairos 的另一条基线 |
| 中 | **Mooncake** | FAST'25 | **vLLM / vLLM+前缀缓存 / vLLM+chunked prefill**（16 节点四配置） | 它的"同引擎不同配置"四臂，正是我们该显式化的方法 |
| 中 | **CacheBlend** | EuroSys'25 最佳 | Full recompute、prefix cache | 非前缀 KV 复用；报 TTFT×/吞吐× 且强调质量无损 |
| 中 | **SGLang** | NeurIPS'24 | vLLM、TensorRT-LLM、Guidance | **cache hit rate 作 headline**（我们已采纳） |
| 中 | **DistServe** | OSDI'24 | **vLLM、TensorRT-LLM** | **goodput** 指标的定义者 |
| 远 | **Sarathi-Serve** | OSDI'24 | **FasterTransformer、vLLM、Orca** | TTFT + TBT 双指标，且**单独量化分块开销** |
| 远 | **Llumnix** | OSDI'24 | vLLM/Orca/Sarathi（后续论文常并列） | 运行时迁移 |
| 远 | **AlpaServe / Splitwise / MuxServe / Nexus / FlashGen / CacheGen / CachedAttention / Pensieve / Shepherd / ServerlessLLM / Orca** | OSDI/ISCA/ICML/EuroSys/ATC/SIGCOMM/NSDI | 多数未核实 | 提供评估维度，不一定要实机对比 |

**结论：真正"该实机比"的只有 4 个** —— **Pie（SOSP'25）、Autellix、Ayo、Parrot**。
其余要么不在同一层（PD 分离、多模型、无服务器），要么根本没法在我们的单机 4 引擎上复现。

---

## 二、能学到的评估方法（7 条，按价值排序）

### 1. **goodput / effective request capacity** —— 最有价值的指标
- **DistServe（OSDI'24）**：goodput = 同时满足 TTFT 与 TPOT SLO 的请求/秒。它靠这个把"快 4.48×"讲成"同等 SLO 下能多服务 4.48 倍"。
- **Mooncake（FAST'25）**：effective request capacity = 满足 SLO 的最大请求数。
- **我们能立刻用**：从已有 `wf.json` 的 duration 直接算，**零成本**。

### 2. **同引擎、不同配置的四臂** —— 方法论的骨架
- **Mooncake** 的对照就是：Mooncake vs vLLM vs **vLLM+prefix caching** vs **vLLM+chunked prefill**。
- 意思：**先证明"配置差异"能解释多少，再谈系统本身的增益**。
- **我们已有**（none/L1only/L2only/both），但**没写成显式方法**，应补一句"所有臂共用同一引擎配置"。

### 3. **双指标同时报：TTFT + TBT/TPOT**
- **Sarathi-Serve** 报 TTFT 与 TBT（token 间隔）；**DistServe** 报 TTFT 与 TPOT。
- 我们目前只在 run 级报 TTFT/TPOT 直方图，**未按配置拆分**。这是明显缺口。

### 4. **把"副作用开销"单独量化**
- **Sarathi-Serve** 专门有一张图：chunked-prefill 在不同块长下的开销（normalized to no-chunking）。
- **我们的对应物**：排队感知兜底触发的 195/300 次改写 —— 应报"兜底本身带来多少额外决策开销"。

### 5. **参数扫描到拐点**
- **Pensieve**：think-time 从 60s 扫到 600s，画出吞吐随参数变化。
- **我们的对应物**：`RANK_MARGIN`（32 token）、`GUARD_CAP`（8）应该扫一遍 —— 目前是拍的两个值。

### 6. **"质量不变"要和"变快"一起报**
- **CacheBlend** 强调 "generation quality unchanged"；**LAS** 报 "acc −0.5pp"。
- 我们已有 acc，但**没在每张图上并列**。

### 7. **把调度动作本身计数**
- **Shepherd** 报迁移次数 vs 抢占次数（114 vs 40，共 513 请求）。
- **我们已有**：`hard_override` 触发率（0.5% → 50%）、`guard` 触发数（195/300）。**这一条我们做得比多数论文好**。

---

## 三、对我们论文的直接建议（按性价比）

| 补什么 | 依据 | 成本 | 收益 |
|---|---|---|---|
| **goodput（SLO 达标请求占比）** | DistServe / Mooncake | **零**（现有数据可算） | ★★★ 把"快 47%"翻译成"能多服务 X%" |
| **参数扫描（RANK_MARGIN / GUARD_CAP）** | Pensieve | 低（各 3 档 × 1 次） | ★★★ 从"两个拍出来的常数"变成"有依据的曲线" |
| **按配置拆分的 TTFT/TPOT** | Sarathi / DistServe | 中（需改 report_metrics 按臂聚合） | ★★ 补上最明显的指标缺口 |
| **兜底开销单独报** | Sarathi | 低（已有 guard 计数） | ★★ 证明"保护不是免费的" |
| **fcfs / topo 端到端** | Parrot / Ayo | 低（策略已实现） | ★★★ 补上最强的两条对比线 |
| **多模型 / PD 分离对照** | MuxServe / Splitwise | **高**（需改架构） | ☆ 本机做不到，写进 limitation |

---

## 四、无法核实与刻意不做

| 项 | 状态 |
|---|---|
| 多数论文的**完整基线清单** | 只从检索结果的摘要/正文片段获取；**未读全文**，故大量标"未核实" |
| Pie / Autellix / Nexus 的确切 venue | 检索结果显示 Pie 为 SOSP'25、Autellix 与 Nexus 为 2025 年 arXiv 工作；**Autellix/Nexus 的正式会议未在本轮确认** |
| PD 分离、多模型、无服务器的实机复现 | 本机 2 卡 4 引擎，**架构上做不到**；只能引用其指标定义 |
| 与我们借鉴的 6 篇的关系 | 已在 `baseline_survey.csv` 中；**本文件刻意不重复** |
