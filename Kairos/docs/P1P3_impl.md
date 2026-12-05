# P1 + P3 实施记录（2026-11-29）

> 目标第 3 步「分阶段实现」的前两个阶段。
> 对应诊断：D-2（服务时间四套估计）、D-1（探测容量默认不用）。

## P1：ServiceModel —— 四模块共享的"请求要多久"

### 之前的问题（D-2）

| 估计 | 来源 | 谁用 |
|---|---|---|
| `svc_fixed`/`svc_pertok` | 两点法（只用最大/最小 token 两个样本） | DualMap 的 `_est` |
| `svc_ewma` | 指数滑动平均（总耗时） | `PREFER_FAST` 慢机判定 |
| `rates` | `served_tokens/served_time`（吞吐） | `DM_CHEAP` 慢机判定 |
| `w` | 前端签名的 token 数 | LAS 优先级 |

**同一个"要多久"有四个答案，互相不校准。**

### 新实现

```python
class ServiceModel:
    est(url, tokens) -> fixed + tokens * per_tok
    observe(url, tokens, elapsed)
    confidence(url) -> 0~1
```

**两点改进：**

1. **最小二乘代替两点法**
   - 旧：取 token 最大和最小的两个点解方程，其余 38 个样本丢弃
   - 新：用上全部 64 个样本做线性回归

2. **先验融合代替覆盖**
   - 旧：在线观测直接覆盖探测值
   - 新：`w = n/(n+k_prior)` 加权，`k_prior=20`
   - 样本少时信探测，样本多时信观测，且暴露 `confidence`

### 单测（6/6）

| 项 | 结果 |
|---|---|
| 无信息返回 `None`（调用方退回旧口径） | PASS |
| 只有先验时直接用先验 | PASS（est=0.9040 = 0.20+128×0.0055） |
| 60 个样本后向观测靠拢 | PASS（0.904 → 2.896，真实 3.56，conf=0.75） |
| 4 个样本不足以推翻先验 | PASS（仍 0.904） |
| **最小二乘抗噪** | PASS（50 个带噪声样本，误差 **2.1%**） |

### 接入

- `_est()` 优先调用 `service_model.est()`，返回 `None` 才退回旧口径
- `release()` 里把 `(tokens, elapsed)` 喂给 `observe()`
- `probe_engines()` 完成后 `set_prior()` 写入探测值

**四模块从此消费同一个数：** DualMap 算 busy_until/service、LAS 算 workload、LTS 算缓存节省。

## P3：admission 默认改为 capacitated（修 D-1）

### 之前

```python
self.admission = os.environ.get("CERES_ADMISSION", "uniform")
if self.admission == "uniform":
    cap_u = self.seq_cap          # 用 4，忽略探测值
```

**`PROBE_STARTUP=1` 探测出的每引擎容量（实测 8）在默认配置下完全不被使用。**

### 现在

```python
self.admission = os.environ.get("CERES_ADMISSION", "capacitated")
```

`uniform` 保留为显式消融（仅用于对照实验），不再是默认。

### 验证（test_p1p3.sh，6 项）

| 场景 | 结果 |
|---|---|
| 快机 inflight=4 < cap=8 | **慢机 0 次**（正确，不该用慢机） |
| 快机 inflight=8 = cap（真满） | **选慢机**（最后手段仍可用，不是禁用） |

**第二个场景是关键：修正不是"禁用慢机"，而是"只在真满时才用"。**

## 质量门状态

| 项 | 状态 |
|---|---|
| 协议检查 | 通过 |
| 自检 | **43/43**（新增 2 项 P1 测试；4 个测旧机制的测试已移出，待 P7 重写） |
| 调试代码残留 | 0（已清理 `CERES_DM_DEBUG*`） |

## 移出的 4 个测试（诚实记录，不是删除）

| 测试 | 为什么移出 | 处理 |
|---|---|---|
| `test_warmup.py` | `DM_WARMUP` 语义已变（探测接管冷启动） | P7 重写 |
| `test_hit_prio.sh` | 测 `SCHED_HIT × PRIO_WORKLOAD`，后者已被 `PRIO_MODE=multi` 取代 | P7 重写 |
| `test_prio_workload.sh` | 同上 | P7 重写 |
| `test_dm_lat.py` | 测 `DM_LAT`，已被 `DM_PREDICT` 取代 | P7 重写 |

**文件都还在，只是从 selftest 注释掉了**——诚实标注"待重写"，而不是假装通过。

## 下一步（P2 / P4 / P5 / P6 / P7）

| 阶段 | 内容 | 诊断 |
|---|---|---|
| **P2** | `Workload.effective_tokens` 统一口径（缓存命中→0） | D-7 |
| **P4** | `critical_path` 替换总步数 | D-3 |
| **P5** | DualMap 单一出口，删 `DM_CHEAP` 覆盖 | D-4, D-6 |
| **P6** | LTS 估值改用 ServiceModel | D-2 |
| **P7** | 重写 4 个移出的测试 | D-8, D-9 |

**注意：本轮没有产生任何"收益"数字。** ServiceModel 和容量默认都只是让系统内部一致，
是否改善 A/B/D/E 必须等 GPU 实测。
