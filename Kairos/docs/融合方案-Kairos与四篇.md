# 融合方案：Kairos 骨架 + 四篇（v2 实现）

> 目标：把 DyFlow（编排）、LTS（记忆）、LAS（门控/路由）、DualMap（派发）按 Kairos 的四层结构拼起来，
> 每层职责单一、接口明确，并且能对应到官方实现。
> 代码：`framework/v2/`；测试：`test_v2/`（56 条）。

---

## 一、总览：一次请求的完整路径

```
① 前端 Frontend
   发题、计时、判分；把 task_type / 结构信息放进请求
        │
        ▼
② 调度层 Scheduler（Kairos）
   队列按"结构优先级 + 老化"排序
   优先级 = f(剩余步数 s, 分支数 b, 是否命中 m)
        │  取出
        ▼
③ 编排层 Workflow（DyFlow）
   循环：z = state.summary() → designer(z) → stage 子图 → executor 执行
   阶段内每个算子 = (instruction_type, params{input_keys})
        │  每个算子 → 一次 LLM 调用
        ▼
④ 派发层 Dispatcher（DualMap）
   结构签名 "s=..|b=..|m=.." → 两个哈希环各给一个候选 → 比预期完成时间
        │
        ▼
⑤ 引擎层 vLLM
   执行并返回；负载（pending tokens）回流给派发层
```

横切两个机制：

- **LTS（记忆）**：算子输出经准入进 `SharedMemory`，下游算子按 `input_keys` 取用；
  L2 用"两次一致才提升"的延迟验证。
- **LAS（门控/路由）**：每阶段结束算一次 gate 分数，决定下一步动作
  `early_exit / verification / test / refinement`。

---

## 二、每篇在系统里"具体占哪个位置、解决什么"

| 工作 | 位置 | 解决的 Kairos 痛点 | 关键实现 |
|---|---|---|---|
| **Kairos** | 骨架（调度 + 派发 + 引擎） | 过载时谁先跑、发给哪台 | `scheduler.py`、`dispatcher.py`、`runtime.py` |
| **DyFlow** | 编排层（请求内部） | 工作流写死，不能按中间结果改写 | `workflow.py` + `stage_designer.py` + `operators.py` |
| **LTS** | 横切（记忆） | 跨分支/跨请求重复劳动 | `lts.py` + `memory.py` |
| **LAS** | 横切（门控/路由） | 所有请求都跑全套，浪费 | `las.py`（gate 公式 + 四动作） |
| **DualMap** | 派发层 | 峰值显存派发产生羊群效应 | `dispatcher.py`（双哈希两候选） |

---

## 三、四个"接口契约"（这是融合的关键）

融合不是把四份代码拼在一起，而是让它们在**同一组数据契约**上工作。

### 契约 1：结构签名（编排 → 调度 → 派发）

```python
signature = f"s={remaining_steps}|b={branches}|m={hit}"
```

- 编排层每阶段更新 `s`（剩余算子数）、`b`（并行分支数）、`m`（是否命中记忆）；
- 调度层用它算优先级；
- 派发层用它做哈希输入。

**意义**：同一套结构信息，同时驱动"先跑谁"和"发给谁"，不需要两套预测。

### 契约 2：算子 = (instruction_type, params{input_keys, guidance})

```python
{"instruction_type": "REVIEW_SOLUTION", "params": {"input_keys": ["s0-0-GENERATE_ANSWER"]}}
```

- `input_keys` 就是 DyFlow 的 ψ：从 LTS 记忆里取哪些键；
- 这让"记忆"和"编排"解耦：算子不关心数据从哪来，只声明要哪些键。

### 契约 3：阶段设计 JSON（designer → executor）

```python
{"stage_id": "s1", "stage_description": "复核候选解",
 "operators": [{"instruction_type": "REVIEW_SOLUTION", "params": {...}}]}
```

- 与 DyFlow 官方 `_design_next_stage()` 的输出格式一致；
- 规则版 designer 与 LLM 版 designer 输出同一格式，可互换。

### 契约 4：动作（LAS → 编排）

```python
Action = early_exit | verification | test | refinement
```

- gate 分数低于阈值时不调用调度器，直接按规则走；
- 动作决定下一阶段加什么算子（或直接结束）。

---

## 四、控制流的三个闭环

### 闭环 A：请求内（DyFlow × LAS）

```
stage → executor → 拿到产物/答案
     → gate 算分
     → 通过则问调度器（规则/LLM）要动作
     → early_exit：结束；verification：加 REVIEW 算子；test：加 TEST_CODE；
       refinement：加 GENERATE_ANSWER（带失败反馈）
```

### 闭环 B：请求间（LTS）

```
第一次请求：产物进 L1；答案进"候选"
第二次同题：答案与候选一致 → 提升为 L2 可用；不一致 → 丢弃候选
```

### 闭环 C：系统级（编排 → 调度/派发）

```
编排层每阶段刷新 s/b/m
   → 调度层用它排序（越接近完成越优先）
   → 派发层用它哈希（同结构落点稳定）
派发层把 pending tokens 回流
   → 编排层看到"系统堵"，gate 倾向 early_exit
```

---

## 五、与 Excel 设计的逐条对照

| Excel 设计 | 本方案 | 状态 |
|---|---|---|
| Kairos 骨架：编排器、agent 级优先级、显存感知派发 | 保留骨架；优先级换成结构优先级；派发换成 DualMap | ✅ 按设计 |
| DyFlow：Designer–Executor、阶段子图、反馈重规划、动态算子 | `workflow.py`（主循环/循环检测）、`stage_designer.py`（JSON 阶段）、`operators.py`（8 类算子） | ✅ |
| LAS：Cascade Gate + LLM-as-Scheduler + 早退/路由 | `las.py`：官方 gate 公式（0.85/0.07/0.06/0.02，阈值 0.803）+ 四动作；第二级默认规则版 | ✅（第二级简化） |
| LTS：全局键值记忆 + 选择性准入 | `lts.py`（官方键约定、摘要、落盘）+ `memory.py`（准入） | ✅ |
| DualMap：双哈希两候选 + 局部比较；不用 KV 亲和 | `dispatcher.py` | ✅ |

---

## 六、实现状态

| 文件 | 作用 | 行数 |
|---|---|---|
| `v2/types.py` | 基础类型（Operator / StageGraph / State） | ~120 |
| `v2/operators.py` | 8 类算子与官方模板 | ~150 |
| `v2/workflow.py` | WorkflowExecutor（主循环、循环检测、终止） | ~130 |
| `v2/stage_designer.py` | 规则版 + LLM 版阶段设计师 | ~90 |
| `v2/las.py` | gate 公式 + 四动作 + 规则调度器 | ~120 |
| `v2/lts.py` | 共享记忆（键约定/摘要/落盘） | ~80 |
| `v2/memory.py` | 准入 + L1/L2 + 延迟验证 | ~110 |
| `v2/scheduler.py` | 结构优先级 + 老化 | ~50 |
| `v2/dispatcher.py` | 双哈希两候选 + 预期完成时间 | ~100 |
| `v2/runtime.py` | 把上面接成一条请求的完整生命周期 | ~200 |

测试 `test_v2/`：**56 条全过**（算子模板、阶段设计、循环检测、gate、四动作、
记忆准入/摘要/落盘、双候选、优先级/老化、端到端、L2 延迟验证）。

---

## 七、下一步（接真实引擎）

1. `Gateway.engine` 换成真实调用（`requests.post(balancer/generate)`）；
2. 前端仍用现有 `run_frontend_struct.py`，把 `task_type` 传进来；
3. 三组对照（同负载、含预热、两次重复）：
   - `two_stage`（固定两步，DyFlow 的"静态工作流"对照）
   - `rule`（动态阶段，本方案）
   - 旧系统（`PROFILE=ours`）
4. 指标：准确率、mean/p90、调用数、`early_exit` 次数、L2 命中率。
