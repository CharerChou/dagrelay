# 开关审计：94 个 CERES_* 的一致性检查（2026-11-30，Round 27）

> **目标第 1 条要求「核实当前代码、默认路径、基线边界」。
> 本文对全部 94 个环境变量开关做了一致性审计。**

## 一、审计方法

**扫描 `Kairos_h100/serving/*.py` 和 `framework/**/*.py`，提取所有
`os.environ.get("CERES_*", "默认值")`，检查：**
1. **哪些默认开启**
2. **同一开关在不同位置默认值是否一致**
3. **已知有害的开关是否默认关**

## 二、结果：94 个开关，15 个默认开启

| 开关 | 默认 | 作用 | 判定 |
|---|---|---|---|
| `CERES_DM_FREEONLY` | 1 | 候选限制在有空位的引擎 | ✅ **安全**（全满时用全部） |
| `CERES_DM_PREDICT` | 1 | 预测式成本 | ✅ 核心机制 |
| `CERES_DM_SINGLE_EXIT` | 1 | 单一派发出口（P5） | ✅ 正确 |
| `CERES_DM_UNCERTAINTY` | 1 | 不确定性加权（P9） | ✅ 正确 |
| `CERES_ENGINE_METRICS` | 1 | 读引擎指标 | ✅ 良性 |
| `CERES_L2` | 1 | 二级缓存 | ✅ 良性 |
| `CERES_P2C_LOCAL` | 1 | 本地前缀缓存 | ✅ 良性 |
| `CERES_PLAN_KEY_QUESTION` | 1 | 计划缓存键加 question 哈希 | ✅ **安全化修复** |
| `CERES_PROBE_STARTUP` | 1 | 启动探测引擎能力 | ✅ 核心机制 |
| `CERES_SCHED_HIT` | 1 | 命中优先 | ✅ **已修复**（不短路工作量） |
| `CERES_SIG_COST` | 1 | 签名算成本 | ✅ 良性 |
| `CERES_VLLM_EAGER` | 1 | vLLM eager 模式 | ✅ 良性 |
| `CERES_WF_BUDGET` | 1 | 按预算分配 token | ✅ 良性 |
| `CERES_WF_CACHE` | 1 | 节点缓存 | ✅ **安全**（键含 question） |
| `CERES_WF_EARLY` | 1 | 子答案一致时跳过 combine | ✅ 良性 |

## 三、已知有害的 6 个，全部默认关 ✅

| 开关 | 默认 | 为什么有害 |
|---|---|---|
| `CERES_PLAN_CACHE` | **0** | 跨题错误复用，acc −24pp |
| `CERES_WF_PLAN_INJECT` | **0** | 注入完整解答，acc −4~5pp |
| `CERES_DM_CHEAP` | **0** | 覆盖单一出口决策 |
| `CERES_PREFER_FAST` | **0** | 重排 order，挤走成本选出的 primary |
| `CERES_WF_SKIP_PLAN` | **0** | 跳过计划（目标明确禁止） |
| `CERES_DM_AFFINE` | **0** | 旧成本模型（已被 ServiceModel 取代） |

## 四、发现并修复：一个真实的命名冲突

**`CERES_BRANCH` 被两个不同语义共用：**

| 位置 | 语义 | 默认 |
|---|---|---|
| `frontend.py:1224` | **分支采样数**（`sc2` 模式采 b 条） | `"2"` |
| `balancer.py:660` | **分支亲和**（并行分支分到不同引擎） | `"0"` |

**后果：如果设 `CERES_BRANCH=1`，前端变成「采 1 条」（等于不采样），
同时 balancer 意外开启分支亲和 —— 两个无关行为被同一变量控制。**

**已修复：balancer 的那一处改名为 `CERES_BRANCH_AFFINITY`（两节点）。**

## 五、发现并清理：两个项目目录的隐患

**H100 上有两个目录：**
- **`Kairos/`**：旧的，**没有**任何最新修复（PLAN_INJECT、#### 提取、plan stop 全无）
- **`Kairos_h100/`**：新的，实验实际用这个

**风险：如果哪天误用了旧目录，实验会跑错代码。**

**已重命名为 `_Kairos_old`（保留以防万一，但名字明确）。**

**审计脚本也因此先误读了旧目录（报「PLAN_INJECT 默认=1」），修正后确认新目录正确。**

## 六、审计脚本本身也修正了一个 bug

**第一版正则 `os\.environ\.get\("(CERES_\w+)"\s*(?:,\s*"?([^")]*)"?)?` 会跨过 `)`，
把 `!= "1"` 里的 `"1"` 当成默认值 —— 误报 `PLAN_INJECT 默认=1`。**

**修正为只匹配完整的 `get("NAME", "VALUE")`（不跨过 `)`）。**

**这是「审计工具也需要验证」的实例。**

## 七、结论

**系统默认值是干净的：**
- **所有已知有害的 6 个开关默认关**
- **15 个默认开启的都是核心机制或良性**
- **两个「嫌疑」都有合理实现和注释说明**

**唯一的真实问题是命名冲突（已修）和目录混淆（已清理）。**

## 八、可复现

```bash
/opt/ceres/miniconda3/envs/vllm312/bin/python $CERES_ROOT/ausw3.py
```
