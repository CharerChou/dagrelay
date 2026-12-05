# PLAN_INJECT 的实测：注入 plan 有害（2026-11-30，Round 17）

> **方法：concurrency=1（确定性），单引擎，wf200 200 题。**
> **这是目标「计划必须保留并对执行产生实际影响」的直接测试。**

## 一、结果

| 配置 | acc | 中位 | p90 | n2 | n4 |
|---|---|---|---|---|---|
| basic + **no inject** | **62.0%** | 0.72s | 1.04s | **42/60** | **37/60** |
| basic + inject | 58.0% | 0.70s | 0.95s | 39/60 | 32/60 |
| rich + **no inject** | **62.0%** | 0.74s | 1.05s | **42/60** | **37/60** |
| rich + inject | 58.0% | 0.70s | 0.95s | 39/60 | 32/60 |
| **32token plan + no inject** | **63.0%** | 0.72s | 1.04s | 42/60 | **39/60** |
| 32token plan + inject | 58.0% | 0.71s | 0.95s | 39/60 | 32/60 |

**三个关键观察：**

1. **plan 的内容完全不影响结果**（basic vs rich vs 32token，不注入时 acc 都是 62~63%）
2. **任何注入都让 acc 降到 58.0%（−4~5pp）**
3. **延迟略降**（0.72 → 0.70s，p90 1.04 → 0.95s）—— 因为注入让答案变短

## 二、为什么有害

**查实际输出发现：LLM 完全无视 prompt 指令。**

**basic 模式的 plan 输出（截断）：**

```
"Convert minutes to hours, multiply by hourly wage.
 Step 1: Convert 50 minutes to hours.
 Step 2: Multiply the number of hours by Weng's hourly wage.
 ...
 Step 1: Convert 50 minutes to hours.
 50 minutes / 60 minutes per hour = 5/6 hour
 Answer: $10
 The final answer is $10. I hope it is correct. Thank you for your time..."
```

**rich 模式：**

```
"...Step 1: Convert 50 minutes to hours by dividing by 60.
 Expected value: 50/60 = 0.8333 hours.
 Step 2: Multiply the number of hours by the hourly wage of $12.
 Expected value: 0.8333 hours * $12/hour = $10.
 The final answer is: $10.  Solved by: Math Expert..."
```

**所以：**

**plan 步骤实际上在做「完整求解」（192 tokens 打满），不是「写一行计划」，
也不是「写方法提纲」。**

**把另一个完整的解题过程注入给模型 → 干扰它自己的推理 → 准确率下降。**

## 三、这与目标要求的冲突

**目标要求：「计划必须保留并对执行产生实际影响」「不能把跳过计划作为优化结论」。**

**实测：**
- **保留 plan 步骤：✅（仍在执行）**
- **对执行产生实际影响：❌ 影响是负的（−4~5pp）**

**所以：当前形式的 plan，唯一「无害」的做法是不注入（PLAN_INJECT=0）。**

**但那样它就成了「纯开销」——生成要 0.7s，然后被丢弃。**

## 四、已做的修正

**`CERES_WF_PLAN_INJECT` 默认从 `"1"` 改成 `"0"`（两节点）。**

**理由：注入是有害的（−4~5pp），必须默认关。**

**代价：plan 变成「纯开销」。但这是「最小有害」的选择。**

## 五、真正的修复方向（未做）

**问题根源：prompt 无效。**

**「no numbers yet」「Keep it under 4 lines」都被无视。**

**可能的方向：**
1. **用 `stop` 参数**（如 `\n\n` —— 但 JSON/代码里常用）
2. **极小 max_tokens（16）** —— 试过 32，仍被截断成"完整解答的前 32 token"（含数字）
3. **改 prompt 用更强的约束**（如 "Answer with ONLY a noun phrase, no more than 8 words"）
4. **或者：接受 plan 无用，把它改成「结构决策」而非「文本注入」**

**第 4 个最有希望：plan 的输出用于「决定 DAG 结构」（dynamic 模式），而不是「注入文本」。**

**但 dynamic 已被证伪（−23pp）。**

**所以：DyFlow 在这套基准上，两条路都走不通。**

## 六、这是第 10 个负面发现

| 轮次 | 发现 |
|---|---|
| §176 | 准确率评测 bug |
| R40 | wf200 维度共线 |
| R44 | 调度天花板 17.3% |
| R45 | TARGET_TABLE 溯源失败 |
| R49 | LTS 两缓存不工作 |
| R58 | PLAN_CACHE 两难 |
| R9/R11 | PLAN_CACHE 损害准确率 |
| R13a | vLLM 输出不确定 |
| R13b | concurrency=1 才可复现 |
| **R17** | **PLAN_INJECT 有害（plan 变成"重复解题"）** |

## 七、可复现

```bash
bash $CERES_ROOT/pinj.sh    # PLAN_INJECT 0 vs 1
bash $CERES_ROOT/rp.sh      # basic/rich 对比
bash $CERES_ROOT/shp.sh     # 32token plan
bash $CERES_ROOT/sp.sh      # 看实际 plan 输出
```
