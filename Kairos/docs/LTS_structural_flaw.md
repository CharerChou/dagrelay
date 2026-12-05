# LTS 的结构性缺陷：跨请求复用没有生效路径（2026-11-29，Round 49）

> **本文发现的是设计层面的问题，不是实现 bug。**
> LTS 定位是"跨请求记忆复用"，但在当前实现下，两个缓存都不产生跨请求价值。

## 一、起因

历史数据 `calls == n_steps`（0 次跳过）+ 我新加了 `cache_hit` 字段。

**但从未验证过"命中到底会不会发生"。** 本轮直接测缓存键的构造与查找。

## 二、两个缓存的键不同

### 2.1 `_PLAN_CACHE`（计划缓存）

```python
def _plan_key(r, steps, sp):
    skeleton = tuple((x.get("kind"), len(x.get("deps") or []))
                     for x in steps.values())
    return (expert, fmt, dataset, skeleton)
```

**只含 skeleton，不含 question** → **可跨题复用**。

**验证：**
```
2步结构 + 题1  ->  key_A
2步结构 + 题2  ->  key_A     ✅ 相同
4步结构 + 题1  ->  key_B     ✅ 不同（正确区分结构）
```

### 2.2 `_WF_CACHE`（节点缓存）

```python
parts = [
    "k|v1", f"kind={kind}", f"sid={step_id}",
    f"exp={expert}", f"fmt={fmt}",
    f"q={norm_text(question)}",          # ← 含 question！
    "deps=" + "|".join(dep_answers),
]
```

**含 `question`** → **每题不同** → **单次实验中永不命中**。

## 三、wf200 的结构分布（决定 PLAN_CACHE 的上限）

```
200 条请求，共 3 种结构：
    80 条  ((solve,0),)
    60 条  ((plan,0), (solve,1))
    60 条  ((plan,0), (solve,1), (solve,1), (combine,2))
```

**理论命中率：**

```
第一次遇到每种结构 -> miss（3 次）
之后同结构 -> hit（197 次）
命中率 = 197/200 = 98.5%
```

**看起来很高 —— 但价值呢？**

## 四、关键问题：命中的是"废话"

**plan 的输出被 prompt 限制为"一行、不给数字"：**

```
"First, write a one-line plan for solving this problem (no numbers yet)."
```

**所以复用的 plan 长这样：**
> "I need to compute the total, then divide by the rate."

**对任何一道 2 步题，这句话都是对的，但也都没用。**

**而且它还不被注入下游（`PLAN_INJECT` 历史上是 0）。**

**所以：`PLAN_CACHE` 命中率高，但**省下的是一次"生成废话"的调用** —— 
延迟上确实省了，但对准确率零贡献。**

## 五、WF_CACHE 的真实语义

**它的键含 `question`，意味着：**

| 场景 | 命中 |
|---|---|
| 单次实验（每题跑一次） | **0%** |
| 重复实验（同一 trace 跑 3 次） | 第 2、3 次约 100% |

**所以它本质是「同题重跑缓存」，不是「跨请求记忆复用」。**

**这解释了：**
- 历史数据 0 命中（P1 之前缓存默认关，且每题只跑一次）
- 早期 TARGET_TABLE 说"LTS 命中 51%"，可能来自重复实验的场景

## 六、这是一个设计缺陷，不是实现 bug

**目标对 LTS 的要求是：**
> 「跨请求记忆复用……复用键应支持**安全的结构级泛化**，同时防止错误复用损害质量」

**当前实现的两个极端：**

| 缓存 | 泛化程度 | 问题 |
|---|---|---|
| `_PLAN_CACHE` | 过泛（只看结构） | 复用**废话** |
| `_WF_CACHE` | 过窄（含题目内容） | **不能跨题** |

**缺的是"中间层"：复用「可迁移的推理方法」，而不是「具体步骤」或「具体答案」。**

## 七、什么才是真正可跨请求复用的

| 类型 | 例子 | 可否跨题 |
|---|---|---|
| 具体答案 | "答案是 72" | ❌ |
| 具体步骤 | "先算 48/2=24" | ❌ |
| **方法模板** | **"先求总量，再按比例分配"** | ✅ |
| **陷阱提示** | **"注意最后要加上初始值"** | ✅ |
| **结构模式** | "这类题通常 3 步" | ✅（但数据集已给） |

**当前 PLAN_CACHE 复用的是"具体步骤"（第一行），所以无用。**

**要做真正的跨请求复用，plan 应该输出"方法模板"而不是"这道题的步骤"。**

## 八、可能的修复方向（需要验证）

### 方向 A：让 plan 输出"方法标签"

```python
# 当前
"First, write a one-line plan for solving this problem (no numbers yet)."

# 改成
"Identify the problem TYPE and the METHOD needed, in the form:
 TYPE: <e.g. rate-and-total>
 METHOD: <e.g. compute total first, then divide by rate>
 Do not solve this specific problem."
```

**然后按 TYPE 缓存 METHOD。**

**跨题复用时，把 METHOD 注入下游。**

**风险**：方法标签可能不准（LLM 分类错误）。

### 方向 B：缓存"错误模式"

**从失败的请求中提取"这类题容易错在哪"，复用于校验。**

**这比复用方法更安全（错误模式更通用）。**

### 方向 C：接受现状，把 LTS 定位改为"重复实验加速"

**诚实但价值低。**

## 九、本轮不做修复的理由

| 理由 |
|---|
| 需要改 prompt（影响准确率） |
| 需要 GPU 验证 |
| 没有"不一致率"这类前置数据 |

**所以本轮只记录问题，不改代码。**

**这符合目标第 1 条「先建系统模型」——LTS 的模型现在清楚了：**
**它不缺实现，缺的是"什么值得复用"的定义。**

## 十、证据

```bash
python verify_cache.py       # 缓存键构造
python verify_lts_real.py    # 两个缓存的作用范围
```

**两个脚本都能复现本文的所有结论。**
