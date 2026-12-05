# R45：两步工程前置完成；负载扫描改用「走 run_all_final」的结论（2026-12-01）

> **本轮交付了 R44 承诺的两步前置，但也第四次确认：手写独立脚本这条路不通。**

## 一、已完成的两步前置（都是真改进，不是补丁）

### 1.1 单请求超时可配置 + 超时作为一等指标

`frontend.py` 的 `_post` 原本硬编码 `timeout=120.0`，且超时是**沉默失败**
（请求失败但计数里看不出来）。

```python
# REQ_TIMEOUT_CFG (R45)
_TIMEOUTS = {"n": 0, "total": 0}
def _req_timeout() -> float:      # 读 CERES_REQ_TIMEOUT，默认 120
...
    _TIMEOUTS["total"] += 1
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            ...
    except Exception:
        _TIMEOUTS["n"] += 1
        raise
```

结束时打印：

```
[timeout] n=K / total=N (x%) limit=30s
```

**意义**：从此"跑不动"（大量超时）与"跑得慢"（全成功但慢）在日志里可区分。
默认值仍是 120s，不改变既有行为。

### 1.2 准入侧打点：队列长度

`balancer.py` 的 `[perf]` 行新增 `q={len(self.queue)}`：

```
[perf] n=... adm_us=... inflight=... q=... ticks=...
```

**用途**：分离两种过饱和解释 ——
(a) 准入循环吞吐塌陷（`q` 长且 `n` 涨得慢）
(b) 引擎侧排队（`q` 长但 `n` 涨得快）

## 二、负载扫描仍然失败，但这次拿到了新的定位信息

用 5.5/app + `CERES_REQ_TIMEOUT=30` 跑，10 分钟后：

```
balancer.log: 只有 probe 的 6 行，之后什么都没有
              -> [probe] 8014 fixed=0.25s per_tok=2.1ms est(128)=0.52s
              -> [probe] done. identified slow engines: none
frontends:    7 个进程存活，stdout 全为空
GPU:          4 张卡都被引擎占用（正常）
```

**⇒ 没有任何请求到达 balancer。堵塞点在「frontend 起来之后、发出第一个请求之前」。**

结合前三次失败，**四次都卡在同一段：我手写脚本没能复现 `run_all_final` 的启动时序**
（清场 → 引擎就绪 → warmup → frontend → 等 summary）。

## 三、一个顺带得到的机制观察（有意义）

`[probe] 8014 est(128)=0.52s` —— **慢机在空载探测下看起来比快机还快**
（快机 0.54s）。因为 `max_num_seqs=1` 是**并发限制**，不在单请求时延里体现。

**这不是缺陷，而是说明：慢机的代价只在排队时出现。**
DualMap 的成本模型用 `inflight × avg_svc` 项来捕捉它 —— 这个设计是对的
（R36 已证 `least` 与 `dualmaps` 因此持平：两者都只能看到"负载"这一层信息）。

**反过来这也给了一个可检验的设计点**：若要区分"并发受限的慢机"与"真正快的机器"，
探测必须**在有负载时做**（例如并发发 2~4 个请求测排空时间）。
这是 DualMap 设计方向上尚未实现的一处，**本轮不实现、不计贡献**。

## 四、结论：改走 `run_all_final`，不再手写脚本

**四次失败全部来自脚本搬运，而 `run_all_final` 的同一条链路（A/B/D/E 共 57 次运行）
一直正常。** 继续手写只是在重复已经付过学费的错误。

**正确的做法**：给 `run_all_final.sh` 加一个 E2 阶段，
`COLO_SPECS` 用 5.5/app，臂取 `full` 与 `nodisp`，其余（清场、引擎、warmup、校验）全部复用现成逻辑。

**下一轮就做这件事**，预计 6 次运行 ≈ 30 分钟。

## 五、本轮产出

| 项 | 状态 |
|---|---|
| 单请求超时可配 + 计数 | ✅ 已完成并编译验证 |
| 队列长度打点 | ✅ 已完成并编译验证 |
| 负载扫描数据 | ❌ 第 4 次失败 |
| 新机制观察 | 慢机在空载探测下不可见（→ 探测需带负载） |
| 自检 / 协议 | 待跑（本轮结束前验证） |
