# 对《Ceres Optimization Goals / Review》两份建议的核实结论

> 我用节点上的实际代码逐条核对了这两份文档的**具体行号声明**。
> 方法：`awk/grep` 定位原文并打印上下文，**不靠印象**。
> 结论：**大部分属实**，其中 1 条是**重大 bug，并且推翻了我此前的一个结论**。

---

## 一、逐条核实

| # | 建议里的声明 | 真伪 | 证据（实际代码） | 严重度 |
|---|---|---|---|---|
| **A** | `calculate_min_load_cost` 在 `selected_gpus` 为**子集**时返回**局部下标**而非 gpu id | ✅ **真** | `for gpu_id in selected_gpus: costs.append(...)` → `gpu_selected = int(np.argmin(costs))` → `return gpu_selected`。调用点 `:326` 传的是 `get_parent_gpu_allocation()` 返回的 **set** | **🔴 致命** |
| B | 空响应仍写入 `_WF_CACHE` | ✅ 真 | `:524` `_WF_CACHE[_ckey] = txt`，前文只检查 `_seen_now >= _min_seen`，**不检查 `txt` 是否为空** | 🟠 高（会永久污染） |
| C | `self.stats` 在嵌套函数里 → NameError | ✅ **真** | `:511` `self.stats["lts_evict_val"] = ...`，而全文件 `self.` 只出现 **2 次**，都在此块；`do(sid)` 是闭包，无 `self` | 🟠 高（PLAN_CACHE=1 时崩） |
| D | `_dyn` 分支不计 `_LLM_STAT` | ✅ 真 | `:179-192` 两次 `ask_direct` 后无 `_LLM_STAT["calls"] +=` | 🟡 中（仅 dynamic 模式） |
| E | LAS 门控在默认参数下**恒为真** | ✅ **真** | `base = float(os.environ.get("CERES_LAS_THETA","0.0"))`；`_r = (base - 0.15*_las_pressure() + _pfx_term) <= 0.0`。theta=0、pfxw=0 时 `-0.15*pressure <= 0` **恒成立** | 🟠 高（门控形同虚设） |
| E2 | `any(ch.isdigit())` 硬约束使非数值任务无法 EXIT | ✅ **真** | `if not num or not any(ch.isdigit() for ch in num): return False` | 🟡 中 |
| F | `GUARD_CAP=8` 等于 `MAX_SEQS=8`；`GUARD_SLACK` 未使用 | ✅ **真** | `:247` 定义 `GUARD_SLACK`、`:305` 只用 `GUARD_CAP`；`env.sh:32` `MAX_SEQS=8`；`:248` `GUARD_CAP` 默认 `"8"` | 🟠 高（倾斜时才触发） |
| G | `Kairos/serving/` 下有 `.bak_*` / `.broken_*` | ✅ **真** | 实测 **14 个**（如 `frontend.py.bak_p1`、`balancer.py.bak_r35`、`frontend.py.broken_170723`） | 🟡 中（可读性） |
| H | `core/constants.py` 有自引用 import | ✅ **真** | `core/constants.py:21` `from core.constants import *` —— 自己 import 自己 | 🟡 中 |
| I | `combine` 被统一截断到 `min(_mt,64)` | ✅ **真** | `if _kind in ("plan","vote","combine"): _bud = min(_mt, 64)` | 🟡 中 |
| K | `_lcp_tokens_per_engine` 遍历 `TOK_HIST` **未加锁** | ✅ 真 | `:100` 写入用了 `TOK_LOCK`，但 `:108` 的读取遍历**没有** `with TOK_LOCK`；`INFLIGHT` 增减也无锁 | 🟡 中（并发下） |
| L | 全链路无连接池（每次新建 TCP） | ✅ 真 | `urllib.request.urlopen` / `requests.post` 均每次新建 | 🟡 中 |
| M | `CERES_PREFIX_CACHE` 默认 0、启动脚本未开 | ⚠️ **存疑** | 变量确实默认 `"0"`，但我们实测**引擎前缀命中率 82.4%** ⇒ vLLM v1 前缀缓存默认开启，该开关可能是遗留物 | 🟢 低（不成立） |

---

## 二、🔴 最重要的一条：A 推翻了我此前的一个结论

### 我原来的说法
> "Preble 在本规模下会塌缩：stealing 门槛 `Σload ≥ 50×num_gpus = 200` 永远达不到，
> 于是 4 台收缩成 1~2 台（实测 `per_gpu_load {0:3, 1:3, 2:0, 3:0}`）。"

### 实际机理（更可能的主因）
```python
def calculate_min_load_cost(self, leaf_node, selected_gpus):
    costs = [histogram_mem_cost[g] for g in selected_gpus]   # 只对候选子集
    return int(np.argmin(costs))                             # ← 返回 0..k-1，不是 gpu id
```
当父节点只在 `{2,3}` 上有分配时，候选集是 `{2,3}`，`argmin` 返回 **0 或 1** ——
**直接打到引擎 0/1**。这与我测到的 `{0:3, 1:3, 2:0, 3:0}` **完全吻合**。

### 而且它解释了我的 rank 修复为何效果那么好
`rank` 模式走的是 `else` 分支：`calculate_min_load_cost(leaf, range(num_gpus))` ——
**传的是全集，下标 == gpu id，bug 不触发**。
所以 rank 的 −47.5% 里，**有相当一部分是"绕开了这个下游 bug"，而不是"序数路由更聪明"**。

### 处置
- **不能改 `vendor/`**（项目硬约束）。
- 正确做法：**把 rank 路径作为唯一路径**，并在论文/文档里明确写：
  "vendored Preble 的子集分支存在下标映射缺陷，我们不使用该分支" ——
  这既诚实，也解释了我们的设计选择。
- **必须更正** README §18.5 与 Word 报告里"塌缩原因是 stealing 门槛"的归因。

---

## 三、我采纳的行动计划

| 优先级 | 动作 | 依据 | 风险 |
|---|---|---|---|
| **P0** | 修 `self.stats` → 模块级统计（加锁） | C，**真 bug，会崩** | 低 |
| **P0** | 空响应不写缓存 | B，**真 bug，会永久污染** | 低 |
| **P0** | `_lcp_tokens_per_engine` 加锁 | K，并发下会抛异常 | 低 |
| **P0** | 更正"Preble 塌缩"归因（README + 报告） | A | 无 |
| **P1** | `GUARD_CAP` **做扫描（3/4/6/8）**而不是直接调低 | F + 我自己的教训（Pensieve 式扫描） | 低 |
| **P1** | `combine` 预算解耦 | I | 低 |
| **P2** | LAS 门控：theta 设正值 + 压力源换成 `wait_ms`/`INFLIGHT` | E/E2 | 中（会改变行为，需重跑） |
| **P2** | 清理 14 个 `.bak/.broken` + `constants.py` 自引用 | G/H | 低 |
| **P3** | 连接池 + 流式 TTFT | L | 中（要重启引擎） |

---

## 四、我不采纳 / 保留意见的

| 建议 | 我的判断 |
|---|---|
| "淘汰 `TOK_HIST`/`HISTORY`，直接用 `LPRadixCache` 的前缀匹配" | **方向对，但风险高**：`LPRadixCache` 的 `find_node` 语义与我们的"每引擎见过哪些前缀"不是一回事（它是单实例的 radix，不跨引擎）。要用得先证明它返回的是"该引擎的命中长度"。**暂缓，先在探针里对比两者数值** |
| "`CERES_PREFIX_CACHE=1` 必须开" | **不成立**：实测引擎命中率已 82.4% |
| "`GUARD_CAP` 直接下调到 3~4" | **不直接采纳** —— 应扫描后选择，而不是换一个拍出来的常数 |
| "改用 `async def` + `httpx.AsyncClient`" | 改动面太大，且 FastAPI 同步路由在 `ThreadPoolExecutor` 里跑是现有架构；**先做加锁**，不动并发模型 |
