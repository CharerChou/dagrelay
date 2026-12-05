# 实验臂重设计（2026-11-29）

> P1~P9 把四模块的新机制变成了系统默认。这导致**实验脚本里的旧配置会跑错**。
> 本文记录发现的两个问题与修正。

## 一、问题 1：`PREFER_FAST=1` 覆盖了单一派发出口

### 发现

```bash
ENV_BASE="... CERES_PREFER_FAST=1"
ENV_FULL="... CERES_PREFER_FAST=1 CERES_FULL_STACK=1"
```

而 `PREFER_FAST=1` 会重排 `order`：

```python
order = ([u for u in order if u not in _slow]     # 快机在前
         + [u for u in order if u in _slow])      # 慢机在后
```

**于是 P5 通过成本比较选出的 `primary` 被挤走** —— BASE 和 FULL 两臂都会绕过单一出口。

**结果：P5 的改进在这两个臂里完全没生效，而实验者不会察觉。**

### 修正

```bash
# 旧写法（错）
ENV_BASE="... CERES_PREFER_FAST=1"
ENV_FULL="... CERES_PREFER_FAST=1 CERES_FULL_STACK=1"

# 新写法
ENV_BASE="... 一组旧开关 ..."      # 旧实现
ENV_FULL="... 只用默认 ..."        # 新实现（P1~P9）
```

## 二、问题 2：基线也享受了我们的模块

### 发现

PARROT / AYO 臂没有关闭 `PLAN_CACHE` / `WF_CACHE` / `WF_PLAN_MODE`。
而 P1~P9 之后这些是**系统默认开启**。

**于是论文基线的请求也会命中我们的缓存、也会走动态分解。**

这不是"基线"，是"基线 + 我们的 LTS + 我们的 DyFlow"。
**对比不公平**：BASE/FULL 的领先无法归因于调度/派发。

### 修正：显式关闭

```bash
_BASELINE_OFF="CERES_PLAN_CACHE=0 CERES_WF_CACHE=0 CERES_LTS_MAX_ENTRIES=0
               CERES_WF_PLAN_MODE=basic CERES_WF_PLAN_INJECT=0
               CERES_PRIO_MODE=table CERES_DM_PREDICT=0
               CERES_DM_CHEAP=0 CERES_PREFER_FAST=0"

ENV_PARROT="${_BASELINE_OFF} ... SCHED=fcfs SIG=uniform DISPATCH=rr"
ENV_AYO="${_BASELINE_OFF} ... SCHED=srpt SIG=struct DISPATCH=rr"
```

## 三、修正后的四条臂

| 臂 | 调度 | 派发 | 我们的模块 | 含义 |
|---|---|---|---|---|
| **PARROT** | fcfs | rr | **关闭** | 论文基线（最朴素） |
| **AYO** | srpt | rr | **关闭** | 论文基线（结构感知） |
| **BASE** | srpt | dualmaps | **关闭**（旧实现） | 三模块 P1~P9 之前 |
| **FULL** | srpt | dualmaps | **开启**（新实现） | 三模块 P1~P9 之后 |

## 四、这个矩阵能回答四个问题

| 对比 | 回答什么 |
|---|---|
| PARROT → AYO | 论文基线内部：SRPT + 结构签名值多少 |
| **AYO → BASE** | **DualMap 的贡献**（rr → dualmaps，同样 srpt） |
| **BASE → FULL** | **P1~P9 的贡献**（旧实现 → 新实现） |
| PARROT/AYO → FULL | 我们的系统 vs 论文基线的总差距 |

**第三行是本轮新增的** —— 之前没有"旧实现"这个臂，
所以无法单独度量 P1~P9 的效果。

## 五、BASE 臂的开关（复现旧实现）

```bash
CERES_PRIO_MODE=table          # 单维度（按步数）
CERES_PRIO_WORKLOAD=1          # 按 w 分档（§169 的旧机制）
CERES_DM_PREDICT=0             # 不用预测式成本
CERES_DM_LAT=1                 # 用旧 lat 模式
CERES_DM_CHEAP=1               # 旧的大小感知
CERES_PREFER_FAST=1            # 旧排序
CERES_PLAN_CACHE=0             # 无计划缓存
CERES_WF_CACHE=0               # 无节点缓存
CERES_WF_PLAN_MODE=basic       # 无结构化计划
CERES_WF_PLAN_INJECT=0         # 计划不注入
```

**这是"P1~P9 之前"的完整快照** —— 每一组都对应一个被取代的机制。

## 六、新增的质量门

| 项 | 作用 |
|---|---|
| `verify_fair.sh`（进自检） | 打印四臂对照表 + 逐臂协议检查 |
| **R13** | 基线必须关掉我们的模块（防公平性回退） |
| **R14** | FULL 臂不得再设 `PREFER_FAST=1`（防覆盖单一出口） |

## 七、这次发现的意义

**这是"改了默认值 → 旧脚本失效"的典型后果。**

P1~P9 每一轮我都验证了代码和单测，但**没有验证实验脚本**
—— 而实验脚本才是最终产出数据的地方。

**如果卡现在空出来，我会用错误的配置跑完 36 个运行，
得到一组"看起来正常但实际测的是旧实现"的数据。**

**教训：改了默认行为，必须同步检查所有调用方（包括脚本）。**

## 八、质量门

| 项 | 状态 |
|---|---|
| 自检 | **50/50** |
| 回归护栏 | **14 项** |
| 四臂配置 | 已验证（打印对照表） |
