# 多智能体框架的工作流形态与复用潜力调研（P1-1，Fig.2）

> **方法学声明（必须随图一起报告）**
> 本表**不是代码级分析**，而是基于**公开 README / 官方文档 / 第三方榜单**的归类。
> 星数为第三方索引快照（见来源），不同来源之间差异可达 20%（例如 AutoGen 在
> 不同快照里是 42.7k / 50.6k），因此**星数只用于排序，不作为精确事实**。
> `l1_potential` / `l2_potential` 是**我们的推断**（基于该框架的工作流形态是否
> 天然产生"重复子任务"与"共享前缀"），不是框架作者的声明。

---

## 1. 为什么要做这个表

论文需要回答："**为什么复用值得做**"。
Kairos 用 30 个 GitHub 项目的调研来论证"多智能体工作流有三类形态"；
我们的论证是：**主流框架的工作流形态天然产生大量可复用内容**，而这个事实被现有
调度系统（Parrot / Ayo / Kairos）的"每个请求都必须算"假设忽略。

## 2. 两种复用信号

| 信号 | 定义 | 对应我们的机制 |
|---|---|---|
| **L2（前缀复用）** | 同一框架/同一角色反复使用**相同的前缀**（系统提示、SOP、角色描述、tool schema） | Preble 分派 + 引擎前缀缓存 |
| **L1（语义复用）** | 同一**子问题**在不同轮次/不同分支被重复求解（评估-修订、并行同构分支、编排者分派同类子任务） | LTS 闸门（整个调用被跳过） |

## 3. 工作流形态归类（对齐 survey 的 5 种模式）

引自 *A Survey on Agent Workflow — Status and Future*（arXiv:2508.01186）的
工作流模式划分：**链式 / 并行 / 路由 / 编排者-工作者 / 评估者-优化器**。

| 模式 | 典型框架 | 主要复用信号 |
|---|---|---|
| 链式（SOP pipeline） | MetaGPT、ChatDev、crewAI(sequential) | **L2 极强**（固定 SOP 前缀）、L1 中 |
| 并行 | AgentVerse、camel | **L1 强**（同构分支） |
| 路由 | swarm、Magentic-One | **L2 极强**（router 提示固定） |
| 编排者-工作者 | AgentVerse、Magentic-One、AutoGen | L1 强（同类子任务反复分派） |
| 评估者-优化器 | AutoGPT、OpenHands、camel | **L1 极强**（同一任务反复修订） |

## 4. 统计（24 个项目）

| 指标 | 结果 |
|---|---|
| 项目数 | 24（其中 11 个有星数记录，13 个仅定性归类） |
| **至少存在 L2 复用信号** | **24 / 24（100%）** |
| **至少存在 L1 复用信号** | **20 / 24（83%）** |
| L1 强（high/very_high） | 10 / 24（41%） |
| L2 强（high/very_high） | 20 / 24（83%） |

**结论**：**每一个主流框架都存在前缀复用信号**（因为都至少有"角色/系统提示"这层固定前缀），
**近八成存在语义复用信号**（评估-修订、并行同构、编排分派）。

**⇒ 这正是"每个请求都必须算"这个假设不成立的原因。**

## 5. 与我们 4 个负载的对应

| 我们的负载 | 对应形态 | 实测复用率 |
|---|---|---|
| `preble_tip`（6 步，25 topic × 2） | 链式 + 重复到达 | L1 命中 50% 请求；引擎前缀命中 82.4% |
| `knob60`（115/120 共享） | 编排者-工作者（同题多分支） | L1 省 calls −32.9%、ctok −39.3% |
| `preble_mt_t10`（单步、前缀高共享） | 路由 / 单步 | L2 单独 −34%（vs least） |
| `wf200`（几乎无共享） | 阴性对照 | 两层均 0 收益 |

## 6. 不确定性（必须写进 limitation）

1. **星数有快照差异**：同一框架在不同索引里能差 20%。
2. **形态归类来自文档而非代码**：框架支持多种形态，我们取"官方示例最常用的那一种"。
3. **`l1/l2_potential` 是推断**，未经在该框架上实跑验证。
4. **没有覆盖闭源产品**（Devin、Claude Code 等）。

## 7. 来源

- Agentic-Index 多智能体榜单（星数快照，2025-06）：
  https://github.com/adrianwedd/Agentic-Index/blob/729988272ba7a77745b24f722ecc899e39136e56/README_Multi-Agent.md
- 22-Agentic-Framework 对比（含 AutoGPT 182k、Semantic Kernel 27.4k、TaskWeaver 6.1k）：
  https://github.com/GPT-Laboratory/22-Agentic-Framework-Comparison-for-Reasoning-Tasks-across-BBH-GSM8K-and-ARC-Benchmarks
- 框架对比表（MetaGPT 64.5k、ChatDev 31.2k、CrewAI ~50k、AutoGen ~40k）：
  https://github.com/Aureliolo/synthorg/blob/1d8bfa52dcf58c3f56c423164317f5e4739e7f90/docs/reference/research.md
- 工作流模式与 24 框架综述：*A Survey on Agent Workflow — Status and Future*, arXiv:2508.01186
  https://arxiv.org/abs/2508.01186
- 工作流优化综述（静态模板 → 动态运行时图）：
  https://aclanthology.org/2026.findings-emnlp.1393.pdf
- 执行结构分类（Serial / Parallel / Hybrid）：
  https://export.arxiv.org/pdf/2610.34467

## 8. 粗粒度形态分布（对齐 5 模式后）

| 形态组 | 数量 |
|---|---|
| 链式（chain） | 10 |
| 路由（routing） | 4 |
| 编排者-工作者 / 图（orchestrator_worker） | 9 |
| 其他 | 1 |

> 说明：24 个项目里有 21 种原始标签，过于细碎；
> 粗粒度归组后可见**链式与图/编排两类占绝大多数**，这与 Kairos 的观察一致
> （其调研中顺序工作流占 76.6%、动态分支占 63.3%）。
