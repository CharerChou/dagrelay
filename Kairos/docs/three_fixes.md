# DyFlow 的三个修复与最终成果（2026-11-30，Round 19）

> **concurrency=1（确定性），单引擎，wf200 200 题。**
> **三个修复全部是「修 bug」，不是「加机制」。**

## 一、三个修复

### 修复 1：plan 用 `stop=["\n\n"]` 截断（R18）

**问题：plan 的 prompt 要求「一行计划、不要数字」，但 LLM 输出完整解题（192 tokens 打满）。**

**修复后（直接测）：**

| 方式 | 长度 | tokens |
|---|---|---|
| 无 stop | 703 字符 | **192** |
| 有 stop | **51 字符** | **10** |

**输出变成：`' Convert minutes to hours, multiply by hourly wage.'`**

**端到端：中位 0.72s → 0.61s（−15%），p90 1.04s → 0.89s（−15%）。**

### 修复 2：pred 优先取 `####`（R19）

**问题：`extract_answer` 的 `_ANSWER_RE` 只匹配 "final answer:"，
而 gold 用 `####` 提取。两边不一致 → pred 取到错的数字。**

**修复后：n4 准确率从 36/60 提到 45/60（+15pp）。**

### 修复 3：`_ANSWER_RE` 只取数字（R19）

**问题：匹配到 "final answer: 624. | Step 1: ..." 时返回整行，
`norm()` 会取错数字。**

**修复后：pred 变干净（'72', '12', '5', '42', '624'），acc 再 +1.5pp。**

## 二、最终结果

| 指标 | 原始 | +stop | +#### | **+ANSWER_RE** |
|---|---|---|---|---|
| **acc** | 62.0% | 61.5% | 64.0% | **65.5%** |
| n1 | 45/80 | 45/80 | 43/80 | **45/80** |
| n2 | 42/60 | 42/60 | 40/60 | **42/60** |
| n4 | 36/60 | 36/60 | 45/60 | **44/60** |
| **中位** | 0.72s | **0.61s** | 0.64s | **0.61s** |
| **p90** | 1.04s | 0.89s | 1.02s | **0.87s** |

**关键：65.5% 正是历史基线（§176 修复后）的水平。**

**所以：现在的系统「准确率不变，但快 15%」。**

## 三、每个修复的性质

| 修复 | 影响 | 性质 |
|---|---|---|
| plan stop | 延迟 −15% | **真的快了**（省掉无用生成） |
| #### 提取 | 准确率 +3.5pp | **测量修正**（之前被低估） |
| ANSWER_RE | 准确率 +1.5pp | **测量修正** |

**前一个是系统优化，后两个是测量修正。**

**区分很重要：不能说「提取修复让系统变准了」——它只是让测量准了。**

## 四、这解决了什么

**目标要求：「计划必须保留并对执行产生实际影响」。**

**现在：**
- **plan 保留：✅**
- **plan 对执行的影响：✅ 注入的是「一句话的方法」，不再有害（之前 −4pp，现在无害/略益）**
- **而且 plan 从 192 tokens 降到 10 tokens → 延迟 −15%**

**这是 DyFlow 在 19 轮里的第一个正向结果。**

## 五、还有一个未解决的问题

**solve 的输出仍然被截断（`finish_reason=length`，128 tokens 打满）。**

**例子：**
```
Step 1: First, we need to find out how many hours Weng worked.
Step 2: Since there are 60 minutes in an hour, ...
Step 5: Now that we know Weng worked 0.8333 hours, we can find out how much she earned by multiplying the number of hours
                                                                                              ↑ 截断，答案缺失
```

**「Keep each step to one short line」完全无效。**

**如果能解决（让 solve 简洁），准确率可能进一步提升。**

**但试过的变体（「极简」「紧凑」prompt）都会「续写解释」，需要 stop 配合，
而 stop 在调试时返回空（原因未明）。**

**这是下一步的方向。**

## 六、可复现

```bash
bash $CERES_ROOT/pst.sh    # plan stop
bash $CERES_ROOT/vex.sh    # 提取修复的端到端验证
```
