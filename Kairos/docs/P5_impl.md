# P5：DualMap 单一派发出口（2026-11-29）

> 目标第 3 步第四阶段，也是最关键的一步。对应诊断 **D-4、D-6**，并顺带发现 **D-10（量纲错误）**。

## 一、三个问题一起修

### D-10：排队请求数被当成秒用

```python
self.engine_waiting[u] = waiting     # vllm:num_requests_waiting —— 请求数
...
costs[u] = self.engine_waiting.get(u, 0.0) + _busy + _svc_req
                ↑ 请求数（0~几十）直接加到"秒"上
```

**量纲不一致**。请求数最多几十，加到秒上相当于常数偏移，把成本排序打乱了。

**修正：**

```python
_waiting_n = float(self.engine_waiting.get(u, 0.0))
_busy = (self.inflight.get(u, 0) + _waiting_n) * _avg_svc   # 秒
costs[u] = _busy + _svc_req
```

### D-4：DM_CHEAP 覆盖成本决策

原来有两段决策：

```python
# 第一段：按 costs 在两个候选里选
primary = c1 if costs[c1] <= costs[c2] else c2

# 第二段（DM_CHEAP）无条件覆盖
if _cheap and not _fast_free and _slow:
    primary = min(_slow, key=rates)        # 覆盖，且换了排序键
elif _fast_free:
    primary = min(_fast_free, key=costs)   # 覆盖，且缩小了候选集
```

**第一段的"双哈希选二"被第二段整体作废。**

**修正：删掉第二段的 `primary` 赋值**，只保留统计（`dm_cheap` / `dm_cheap_would`）。
`DM_CHEAP` 默认改为关闭，其语义由成本函数自然承担。

### D-4b：FREEONLY 让成本比较看不到满的引擎

```python
if CERES_DM_FREEONLY == "1":
    _free = [u for u in urls if inflight < cap]
    if _free:
        urls = _free        # 快机满了就被踢出
# 下面成本循环只遍历 urls —— 看不到满的快机
```

**于是"等快机 vs 用慢机"根本没法比，只能无条件用慢机。**

**修正：成本在 `list(self.inflight)`（全部引擎）上计算**，
`FREEONLY` 只影响最终能不能派发。

## 二、核心：从"候选过滤"改为"成本比较"

```python
_best_any = 成本最低的引擎（含已满的）
_free_now = 当前有空位的引擎

if _free_now:
    _best_free = _free_now 里成本最低的
    if 最优引擎有空位:
        primary = _best_any                 # 用它
    elif costs[_best_any] < costs[_best_free]:
        return None                          # 等最优更快，让请求排队
    else:
        primary = _best_free                 # 次优更快（可能是慢机）
else:
    return None                              # 全满，排队
```

**这才是"慢机是最后手段"的正确实现：**
- 不是"快机满了就用慢机"（旧行为，滥用）
- 也不是"永远不用慢机"（另一个极端）
- 而是**比较"等快机"和"用慢机"哪个快**

## 三、单测（7 项全过）

| 项 | 结果 |
|---|---|
| 编译 | PASS |
| DM_CHEAP 不再覆盖 primary（排除注释） | PASS |
| 单一出口开关存在 | PASS |
| 量纲：queued 被乘成秒 | PASS |
| **快机空闲 → 选快机** | PASS（10 次慢机 0 次） |
| **快机满、无排队 → 返回 None（排队等）** | **PASS（不滥用慢机）** |
| **快机满 + 排队 10 → 用慢机** | **PASS（等太久才用）** |

## 四、行为对比（关键）

| 场景 | 旧行为 | 新行为 |
|---|---|---|
| 快机空闲 | 可能选慢机（DM_CHEAP bug） | 选快机 |
| **快机满、无排队** | **立刻用慢机** | **排队等**（等更快） |
| 快机满 + 排队深 | 用慢机 | 用慢机 |
| 全部引擎满 | 返回 None | 返回 None |

**第 2 行是本质改进：慢机不再因为"快机刚好满了"就被用掉。**

## 五、这个改动如何体现"协同"（D-6）

之前 DualMap 与 LAS 对"长请求"态度相反：
- DualMap：长请求给慢机会推高 p99 → 惩罚 → 倾向快机
- LAS：长请求占资源 → 推后

**现在两者都建在同一个 `ServiceModel` 上**（P1），
且 DualMap 的"惩罚"是成本里的**连续项**，不是独立的排序规则。
两个模块看同一个 `service` 估计，方向自然一致。

## 六、诚实说明

**这仍然不是收益。** 它只保证：
- 派发决策只有一处，可解释
- 慢机的使用条件由成本比较决定，不是阈值
- 量纲一致

**这些是否转化为 p90/p99 改善，必须等 A/B/D/E 实测。**

## 七、进度

| 阶段 | 状态 |
|---|---|
| ~~P1~~ ServiceModel | ✅ |
| ~~P2~~ 统一工作量 | ✅ |
| ~~P3~~ 容量默认探测值 | ✅ |
| ~~P4~~ 关键路径 | ✅ |
| ~~P5~~ **单一派发出口** | ✅ **本轮** |
| **P6** LTS 用 ServiceModel | 待做 |
| **P7** 重写 4 个旧测试 | 待做 |

**自检 46/46，协议检查通过。**
