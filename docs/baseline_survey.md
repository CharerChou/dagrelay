# 同类"系统"论文的评估套路调研

> **数据来源说明（三级标注）**
>
> | 级别 | 数量 | 依据 | 基线栏 |
> |---|---|---|---|
> | **A 全文核实** | **9 篇** | 本机 `D:\desktop\课题相关\2026.9.30调研（多智能体工作流调度）\` 的 PDF，逐篇抽取全文并定位「Baseline / Metrics / Workloads / Ablation / Overhead」章节 | 逐字填写 |
> | **B 仅调研表** | **46 篇** | 本地 `论文调研3-LLM服务.xlsx` 提供 DOI 与会议（部分含开源代码地址） | **一律"未获取"**（未读原文，不推测） |
> | **C 仅有本地 PDF** | 8 篇（含在 A 里） | 有全文但调研表无 DOI，因此只给本地路径 | 逐字填写 |
>
> **URL 状态：57 行全部有 http URL（100%）。**
>
> 补充过程：早前 `web_search` / `web_fetch` 连续两轮 `TypeError: fetch failed`
> （诊断结论：本机国际出口部分 IP 不可达 + harness 用 Node undici 不跨 IP 重试，
> 而节点 2213 网络正常）。网络恢复后，用在线检索补齐了余下 9 篇：
>
> | 论文 | URL | 核验强度 |
> |---|---|---|
> | Kairos | arXiv:2508.06948 | **fetch 验证**：标题/作者/摘要与本地 PDF 逐字一致 |
> | Preble | arXiv:2407.00023 | **fetch 验证**：标题一致 |
> | DUALMAP | openreview.net/forum?id=zCadrJ32Xn | 检索命中，标题一致 |
> | KUNSERVE | doi.org/10.1145/3767295.3769348 | DOI 来自本地调研表 |
> | Lodestar | arXiv:2606.00946 | 检索命中，标题一致 |
> | LLM-as-Scheduler | aclanthology.org/2026.acl-long.581/ | 检索命中正式页 |
> | DyFlow | proceedings.neurips.cc（2025） | 检索命中正式论文集 |
> | HybridFlow | arXiv:2512.22137 | 检索命中，标题一致 |
> | Learning to Share | arXiv:2602.05965 | 检索命中（标注 ICML 2026） |
>
> 另补两行：**Parrot（OSDI'24）** 与 **Ayo（ASPLOS'25）** —— Kairos 的两条基线，
> 也是我们最该实机对比的对象（目前只到"有出处"，未读其评估章节）。
>
> 明细见 `baseline_survey.csv`（57 行 × 14 列）。

---

## 一、这 9 篇是怎么做评估的

| 论文 | venue | 基线（几个） | 主指标 | 关键场景 | 消融 | 开销 |
|---|---|---|---|---|---|---|
| **Preble** | ICLR'25 | SGLang、vLLM（2） | avg latency、p99（**明确拒绝 TTFT/TPOT**） | 长且共享的 prompt；7B/70B；2×A6000 & 8×H100 | ✅ | ✅ |
| **Kairos** | arXiv'25 | Parrot、Ayo（2） | avg / P90 / P95 / **P99** | 3 类工作流 × 3 数据集；**co-located**；8B | ✅ | ✅ |
| **DUALMAP** | ICLR'26 | Cache Affinity、Least Loaded、MinTTFT、**Preble**（4） | P50/P90 + **cache hit rate + load balance ratio + effective request capacity** | 2 个 **Mooncake 真实 trace**；14B | ✅ | ✅ |
| **KUNSERVE** | EuroSys'26 | Llumnix、vLLM(默认/PP)、InferCept（3） | **P50/P99 TTFT + P50/P99 TPOT + SLO 违约率** | LongBench + 真实 trace；14B | ✅ | ✅ |
| **Lodestar** | arXiv'25 | prefix-cache-and-load-aware、prefix-cache(多阈值)、Mooncake 模拟器、least-loaded | **avg TTFT + P99 TTFT** | 同构 + **异构**集群；多 RPS | ✅ | ✅ |
| **LLM-as-Scheduler** | ACL'26 | IO、CoT、Self-Refine、Reflexion、ADAS、AFlow（6） | **token 消耗 + e2e 延迟 + 准确率** | MBPP、HumanEval | 部分 | 定性 |
| **DyFlow** | NeurIPS'25 | Vanilla、CoT 等（表内 7 种） | **Pass@k / 准确率** + token 用量 | 5 个推理域 | ✅ | ✅ |
| **HybridFlow** | arXiv'25 | Direct Prompt、CoT 等 | 准确率 + 延迟/成本 | GPQA/MMLU-Pro/AIME24/LiveBench | ✅ | ✅ |
| **Learning to Share** | ICML'26 | memory-free 并行框架、Magentic-One | **wall-clock 运行时 + 准确率** | GAIA、Assistant Bench | ✅ | 定性 |

---

## 二、归纳出的「标准评估套路」（7 条）

1. **基线 2–6 个，且必含"最直接的那个对手"**
   Preble→SGLang/vLLM；DualMap→Preble；Kairos→Parrot/Ayo；KUNSERVE→Llumnix/vLLM/InferCept。
   **没有一篇只和自己比。**

2. **延迟一定报分位数，不报单点**
   至少 avg + P90 或 P99。Kairos 报了 avg/P90/P95/P99 四个。

3. **一定有一个"领域专属"指标**，不只报延迟
   cache hit rate（DualMap）、goodput / effective request capacity（DualMap）、
   token 消耗（LAS、DyFlow）、SLO 违约率（KUNSERVE）、wall-clock（LTS）。

4. **消融是默认动作**，且多为「逐项启用」（incremental enabling）
   DualMap 三个技术逐项开、Kairos 的 w/o priority / w/o packing、KUNSERVE 同理。

5. **开销单独报**（5/9 篇明确报）
   Kairos 报 MDS 0.1–4.3s/排序 3.6ms/装箱 4.1ms；Preble 强调"只维护 token 计数"。

6. **场景要有"组合压力"**
   co-located（Kairos）、异构集群（Lodestar）、边云（HybridFlow）、内存过载（KUNSERVE）。

7. **规模轴**：换更大模型（Preble 到 70B、KUNSERVE 14B）或换硬件（A6000 ↔ H100）。

---

## 三、我们当前的评估 vs 这套套路

| 套路 | 我们现状 | 对应产物 | 差距 |
|---|---|---|---|
| 基线含最直接对手 | 有 least / rr / fcfs / topo / Preble(abs) / Preble(rank) | Fig.4、Fig.11 | **fcfs、topo 只有策略实现，没有端到端数字** |
| 延迟分位数 | avg/p50/p90/p99 全有 | `table_main.md` | ✅ |
| 领域指标 | s/token、cache hit、wf_hits、ctok | Fig.3、Fig.9 | 缺 **goodput / effective capacity**（DualMap 式） |
| 消融 | none / L1only / L2only / both | Fig.7 | ✅ |
| 开销 | 4 项 p50/p99 | Fig.8 | ✅ |
| 组合场景 | co-located 2×2 | Fig.5 | **只有 48 请求，规模偏小** |
| 规模轴 | N=4 vs N=2 | Fig.6 | **缺更大模型（13B 不可得）** |
| 阴性对照 | wf200 全平 | Fig.9 | ✅（这是加分项，多数论文没有） |

---

## 四、三条最值得抄的做法

1. **Preble 的"拒绝不合适指标"要学**：它明确写"我们目标场景输出短，所以 TPOT 无意义、TTFT ≈ 延迟"，
   并给出理由。我们报 TTFT/TPOT 时也应说明适用条件。
2. **DualMap 的 effective request capacity**（TTFT ≤ SLO 的请求占比）比"平均延迟"更贴近服务方视角，
   我们完全可以算：`在给定 SLO 下，多少请求达标`。这是**低成本、高说服力**的补充。
3. **Kairos 报 P90/P95/P99 三档**：我们目前 p99 的样本数偏少（50~200 请求），
   应在报告里**注明分位数的样本量**，避免过度解读。

---

## 五、无法核实的事项（如实记录）

| 事项 | 数量 | 原因 |
|---|---|---|
| B 组的基线/指标/负载 | 46 | 未读原文，**不推测** |
| Parrot（OSDI'24）自身评估细节 | 1 | 本地 PDF 为**图片式**，文本抽取结果为 0 字符；已有官方页 URL，但未读正文 |
| Ayo（ASPLOS'25）自身评估细节 | 1 | 本地无该 PDF；已有 ACM DOI，但未读正文 |

> 关于 Parrot：它是 Kairos 的两条基线之一，**其评估细节目前只能从 Kairos 的转述得知**
> （FCFS 调度 + Round-Robin 分发）。若论文需要引用 Parrot 的原始数字，必须拿到其原文。
