# 默认值变更的影响面审计（2026-11-29）

> 上一轮发现实验脚本会跑错。本轮做系统性审计：**所有调用方是否与新默认值一致。**

## 一、审计方法

从三个源码文件 + `run_trace.sh` 提取当前默认值（正则匹配
`"CERES_X", "默认"` 和 `${CERES_X:-默认}`），然后扫描所有脚本里的显式设置，
逐条对比。

**关键：只扫"代码行"，跳过注释行和行尾注释** ——
否则注释里的文字（如 `# 可单独设 CERES_DM_WARMUP=8`）会被误报。

## 二、审计结果

### 正式实验脚本（三个）

| 脚本 | 与默认值的差异 | 判定 |
|---|---|---|
| `run_all_final.sh` | **14 处** | 全部是四臂设计的有意设置 |
| `Kairos/serving/run_trace.sh` | **0 处** | 完全一致 |
| `Kairos/serving/run_trace_reuse.sh` | **0 处** | 完全一致 |

**`run_all_final.sh` 的 14 处差异逐条核对过，都是四臂设计的一部分：**

| 开关 | 用在哪 |
|---|---|
| `SCHED=fcfs` / `SIG_MODE=uniform` | PARROT 臂（论文基线） |
| `PREFER_FAST=1` | BASE 臂（旧实现） |
| `PRIO_MODE=table` / `PRIO_WORKLOAD=1` | BASE 臂（旧调度） |
| `DM_PREDICT=0` / `DM_LAT=1` / `DM_CHEAP=1` | BASE 臂（旧派发） |
| `PLAN_CACHE=0` / `WF_CACHE=0` / `WF_PLAN_MODE=basic` / `WF_PLAN_INJECT=0` | 基线 + BASE（旧 LTS/DyFlow） |
| `LTS_MAX_ENTRIES=0` | 基线（关缓存容量管理） |
| `TRANSPORT=kafka` | Kafka 传输实验 |

### 辅助脚本（不影响正式实验）

`verify_*.sh`、`dryrun*.sh`、`dbg_*.sh`、`ab_*.sh`、`attack_*.sh` 等有若干与默认不同的设置，
但它们**不产出正式数据**，只用于验证/调试。

## 三、工具化：`test_defaults_sync.py`

```python
ALLOWED = {
    "run_all_final.sh": {14 个开关的允许集合},
    "Kairos/serving/run_trace.sh": set(),        # 不允许任何差异
    "Kairos/serving/run_trace_reuse.sh": set(),
}
```

**判定逻辑：**
- 脚本里设的开关与默认值不同，**且在允许列表内** → `ok`（四臂设计）
- 不同且**不在允许列表** → `FAIL`（可能是改默认值后忘了同步脚本）

**已加入自检（51 项）。** 以后任何默认值改动，只要没同步脚本，自检立刻失败。

## 四、这个审计防的是什么

**具体场景**：我把 `PRIO_MODE` 默认从 `table` 改成 `multi`，
但 `run_all_final.sh` 里 BASE 臂还写着 `PRIO_MODE=table`。

- 如果 **BASE 臂本来就该用旧调度** → 这是对的（在允许列表内）
- 如果 **FULL 臂误写了 `PRIO_MODE=table`** → 这就是 bug（会跑成旧实现）

**上一轮发现的 `PREFER_FAST=1` 在 FULL 臂里，正是这种 bug。**

现在由 `ALLOWED` 白名单 + 回归测试 R13/R14 共同防护。

## 五、清理

删除三个自己写的临时审计脚本（有语法错误或已被替代）：
`audit_callers.sh`、`audit2.py`、`audit_formal.py`。

**保留 `test_defaults_sync.py` 作为长期护栏。**

## 六、质量门

| 项 | 状态 |
|---|---|
| 自检 | **51/51** |
| 正式实验脚本一致性 | 三个全部 ok |
| 回归护栏 | 14 项 |

## 七、这一轮做的是什么性质的工作

**不是改进机制，是防止"机制改进被错误配置抵消"。**

上一轮发现的 `PREFER_FAST=1` 会让 P5 的改进完全失效 ——
**如果卡那时空出来，36 个运行会白跑。**

这类问题的特点是：**代码是对的，测试是绿的，但实验跑的是错的东西。**
只有"检查调用方"才能发现。
