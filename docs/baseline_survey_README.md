# 同类系统论文的基线调研（进行中）

> **状态：本轮未完成。** 2026-12-04 尝试 web_search / web_fetch，两者均返回
> `TypeError: fetch failed`（工具侧网络不可用），因此无法在线核实各系统的评估设置。
> 为避免编造，本文件只记录**已核实**的内容，其余留空待补。

## 已核实（本会话完整阅读原文）

| 系统 | 来源 | 基线 | 主指标 | 场景 |
|---|---|---|---|---|
| Kairos | 论文 PDF（上海交通大学） | Parrot（OSDI'24，FCFS+RR）、Ayo（ASPLOS'25，拓扑优先级+RR） | latency per token（s/token），avg + P90 | 3 类工作流（QA/RG/CG）× 3 数据集；单应用 + co-located；13B 规模；消融；开销 |
| Preble | vendored 源码逐行核对 | —（其自身评估未获取） | — | — |

## 待补（网络恢复后按此表填写）

列：论文 / venue / 年份 / 系统类型 / 基线清单 / 对比维度 / 负载 / co-located / 开销 / 消融 / URL

候选池：
- Serving/调度：Parrot、Ayo、Llumnix、DistServe、Splitwise、Sarathi-Serve、Autellix
- 缓存/复用：SGLang(RadixAttention)、CacheBlend、Pensieve、MemServe、Mooncake、CachedAttention
- 多智能体：Parrot、Kairos、AgentScope、MetaGPT、"Make Graphs Great Again"
- 推理系统：Orca、vLLM(PagedAttention)

## 我们目前缺的对比

| 应有基线 | 我们现状 |
|---|---|
| FCFS + RR（Parrot） | 已实现 `fcfs` 策略，**未跑端到端** |
| Topo + RR（Ayo） | 已实现 `topo` 策略，**未跑端到端** |
| least-connections | ✅ 已比（多负载） |
| Preble 原样 | ✅ 已比（abs 阈值） |
| Preble + 序数路由 | ✅ 已比（rank，本系统的接法） |
| SGLang 引擎侧前缀缓存 | 引擎已开（vLLM 前缀缓存），但未做"慢/快"对照 |
| CacheBlend | ❌ 未比，需其代码与 RAG 负载 |
