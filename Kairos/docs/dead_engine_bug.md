# DualMap 的两个派发缺陷：「失败即最快」与「候选对退化」

> **2026-11-30，Round 31。这份文档记录一个让整个 A 组实验作废的 bug。**
> **它也是「为什么不能只看合成指标」的最好例证。**

## 一、现象

第一次跑正式 A 组（5 臂，4 引擎）时：

| 臂 | acc | 中位延迟 | 判定 |
|---|---|---|---|
| PARROT（rr） | 53.0% | 0.658s | 偏低但"能看" |
| AYO（rr） | 55.5% | 0.652s | 偏低但"能看" |
| **BASE（dualmaps）** | **0.5%** | **0.038s** | 明显坏了 |
| **FULL（dualmaps）** | **0.5%** | **0.038s** | 明显坏了 |
| **DYN（dualmaps）** | **0.7%** | **0.044s** | 明显坏了 |

`0.038s` 比正常快 **17 倍**，`pred` 字段 **199/200 为空**，`url` 字段为空。

balancer 日志：

```
[probe] http://127.0.0.1:8014 failed: Connection refused
[probe] done. identified slow engines: none
[FWD_DBG] slow forward #1 url=http://127.0.0.1:8014   elapsed=0.000
svcmin_dbg[8010=0 8011=0 8012=0 8014=2]      ← 8014 被记成 2 微秒/token
dist[8010=0% 8011=0% 8012=0% 8014=100%]      ← 100% 流量给了死引擎
```

## 二、根因：两个缺陷叠加

### 缺陷 1：失败的调用被当成「服务观测」

```python
finally:
    bal.release(url, max_tokens, time.time() - t_start, reserved=max_tokens)
```

**无论成功还是异常，`release()` 都会执行**。而连接被拒只要 ~0.3ms，于是：

```python
self.svc_min[url] = elapsed / tokens        # 0.0003/128 = 2.3 微秒/token
self.service_model.observe(url, 128, 0.0003)  # 喂给服务画像
```

**这台引擎从此被记成「全集群最快」。**

### 缺陷 2：未知引擎的默认速率比实测引擎更乐观

```python
rates = {u: (served_tokens[u] / served_time[u]
             if served_time[u] > 0.5 else 900.0)   # ← 900 tok/s
         for u in self.inflight}
```

**实测快机是 213 tok/s，而「没数据」的引擎一律按 900 tok/s 估** ——
于是**没测量过的引擎永远比测量过的便宜**。这是方向性错误：未知不应该等于最优。

### 缺陷 3（顺带发现）：双哈希候选对会退化成同一个

```python
c1 = _pool[h % len(_pool)]
c2 = _pool[(h // len(_pool) + 1) % len(_pool)]
```

**`len=2` 时 `(h//2+1)%2` 与 `h%2` 会相等**（h=1 → 两个都是下标 1；h=2 → 两个都是下标 0）。
**约一半的请求根本没有做成本比较，被哈希强行钉在同一台引擎上** ——
Power-of-Two-Choices 的前提是「两个不同候选」，这里被破坏了。

## 三、修复

| 位置 | 改动 |
|---|---|
| `release()` | 增加 `ok` 参数；`ok=False` 时只归还 inflight 计数，**不写任何画像**，只累计 `failed`/`consec_fail` |
| `rates` | 无数据引擎的默认速率取「**已知引擎里最慢的**」；一个都没测到才退回 900（冷启动全体同值，退化为公平竞争） |
| handler | 用 `_ok` 标志区分成功/异常，传给 `release` |
| 双哈希 | 第二个下标在「除 i1 之外的 n-1 个」里取，保证 `i2 != i1` |

## 四、验证

### 4.1 单元 A/B（加载修复前/后两份真实代码）

```
修复前版本: balancer.py.bak_r31_（64066 字节，不含修复）
修复后版本: balancer.py（快照）

【修复前】 svc_min[DEAD]=2.3us  served_time=0.0015s
           200 次派发 = {'18011': 200}   → 死引擎 100%

【修复后】 svc_min[DEAD]=0.0us   served_time=0.0s   consec_fail=5
           200 次派发 = {'18010': 200}   → 死引擎 0%

PASS：修复前死引擎吃 100% 流量 → 修复后 0%
```

### 4.2 不变量测试（已入自检，两节点）

```
[PASS] svc_min 未被污染           svc_min=0.0
[PASS] svc_ewma 未被污染          ewma=0.0
[PASS] served_time 未被污染       served_time=0.0
[PASS] served_tokens 未被污染     served_tokens=0
[PASS] ServiceModel 无观测       est=None
[PASS] consec_fail 累计到 5      consec_fail=5
[PASS] failed 计数到 5           failed=5
[PASS] inflight 已归还           inflight=0
[PASS] 成功调用仍记画像          served_time=0.5 served_tokens=100
[PASS] n=2/3/4/7 候选对互不相同   退化 0/500
```

## 五、影响范围（必须承认）

### 5.1 A 组的三臂彻底作废

BASE / FULL / DYN 的 `pred` 全空，准确率 0.5% —— **没有任何信息量**。

已移到 `e2e/_bad_8014_missing/` 和 `_bad_8014_missing2/`，保留作为证据。

### 5.2 PARROT / AYO 的 53~55% 也是**被低估的**

它们用 `rr`（轮询），不受 DualMap 缺陷影响，但 **8014 是死的，轮询仍会把 25% 的请求送给它**。

所以真实准确率应该在 `53% / 0.75 ≈ 70%` 附近。

**这意味着：之前引用的任何 A 组数字都不能用。**

### 5.3 为什么只有 dualmaps 踩坑

`rr` 不读服务画像，所以「失败即最快」对它无效。
**DualMap 因为信任画像，被错误画像直接带偏。**

## 六、这件事与「合成指标」的关系

**这正是我拒绝直接用 `u = 准确率/成本` 的理由。**

如果只看「成本」这一个轴：

| 臂 | acc | 中位延迟 | 朴素 cost 视角 |
|---|---|---|---|
| **FULL** | 0.5% | **0.038s** | **「最快！最优！」** |
| AYO | 55.5% | 0.652s | 「慢 17 倍」 |

**只看成本，坏掉的臂会被判为最优。**

论文的 `u = Δq/c` 通过**减去参考基线准确率**避免了这一点（Δq 为负 → u 为负）。
但这也说明：**任何比值型指标都必须配合「分项必报」**，否则一个把请求全部打到死引擎的配置，
能在"延迟"这一列拿到全场第一。

## 七、一个小小的正面收获

**8014 的 `probe` 失败（Connection refused）本来是正确信息** ——
它在说"这台引擎没起来"。缺陷在于**后续代码把这个信息用反了**。

修复后，`consec_fail` 会如实累计（本次是 5），这是一个可直接观测的健康信号，
后续可以在此基础上做「连续失败 → 临时隔离」，但那属于下一步，不在本次改动内。

## 八、可复现

```bash
# A/B（需要修复前备份 balancer.py.bak_r31_，按内容自动识别）
./venv/bin/python test_dead_ab.py

# 不变量（已入 selftest）
./venv/bin/python test_balancer_invariants.py
```

## 九、遗留：8014 的生命周期不由脚本管理

修完「失败即最快」和「候选对退化」之后，重跑 A 组**仍然失败**，但失败形态变了 ——
这次是 8014 本身反复死掉：

```
=== 起 8014（GPU 1, cap=1）===
  8014 就绪（40s）
  8014 health=200
=== 启动 A 组 ===
  [kafka] ok (1s)
  0, 2 MiB / 1, 2 MiB / 2, 2 MiB / 3, 2 MiB      ← 8014 已消失
  8014 仍健康? 000
```

`eng8014_v3.log`：

```
(APIServer pid=1608185) ERROR vllm.v1.engine.exceptions.EngineDeadError:
    EngineCore encountered an issue.
INFO:     Shutting down
```

**EngineCore 被 SIGKILL，APIServer 随之退出。**

### 9.1 根本问题：依赖没有主人

`run_all_final.sh` 只是把 `CERES_EXTRA_ENGINES=http://127.0.0.1:8014` 传给 balancer，
**它自己不启动 8014，也不负责在它死掉后重启**。

于是 8014 成了"谁都假设它存在、谁都不维护"的依赖。
一旦它消失，**balancer 的引擎表里仍然有它** —— 这才是最危险的部分：
配置看起来是 4 引擎，实际只有 3 台活着。

### 9.2 已加的两道防线

| 防线 | 行为 |
|---|---|
| `cleanup()` 白名单加「父进程命令行含 `--port 8014`」 | 避免把外部慢机的 EngineCore 误杀 |
| 准备阶段健康检查 | 8014 不可用时 **`exit 5` 快速失败**，不再产出垃圾数据 |

**第二道是关键：宁可什么都不跑，也不产出无法解释的数据。**

（可用 `CERES_ALLOW_NO_8014=1` 显式跳过，用于"3 引擎同构"的对照。）

### 9.3 还没解决的

- **谁杀的 EngineCore 仍未确定**：主机 503 GB 内存、当时 150 GB 已用，不像是 OOM；
  清理逻辑已排除自身。需要下一轮在 4 引擎同时启动时盯 `dmesg`/`journalctl`。
- **正确的长期做法**：让 `run_all_final.sh` 自己 `ensure_8014()`
  （启动 + 健康等待 + 每臂前检查），把依赖变成脚本自己的责任。
  这样即使它中途死了，下一个臂也会重建，不会静默降级。

## 十、结论

**这个 bug 的价值不在"修好了"，而在它揭示的三件事：**

1. **"配置里写了"不等于"实际存在"** —— 引擎表与真实存活必须分开验证。
2. **失败路径的统计污染是最隐蔽的一类错误** —— 它让系统"看起来更快"（0.038s 全场第一）。
3. **任何只看单一轴的指标都会奖励这种错误** —— 这也是为什么本文拒绝用合成 utility 代替分项。

## 十一、R32：把外部依赖变成脚本自己的责任

### 11.1 上一轮"保护白名单"为什么不生效

R31 给 cleanup 加的白名单是「命令行里含 `--port 8014` 就放过」。
实测**没生效**，慢机仍然每轮被杀。

原因是 vLLM 的进程结构：

```
bash（启动 ensure_8014）
  └─ vllm_api_server.py --port 8014        ← 命令行里有 --port 8014
       └─ <spawn 出来的通用 launcher>       ← 命令行里**没有**端口信息
            └─ VLLM::EngineCore            ← 真正占 GPU 的进程
```

`cleanup` 遍历的是 `nvidia-smi --query-compute-apps=pid`，拿到的是 **EngineCore**。
它的**父进程**是那个通用 launcher，命令行里没有 `--port 8014` —— 所以白名单判定失败。

**教训：不要用「命令行特征」去判断一个进程的身份。** 它依赖实现细节，vLLM 换个版本就变。

### 11.2 改成按「GPU 归属」清理（不需要任何命令行特征）

实验引擎只跑在 `GPUS` 指定的卡上（默认 `0,2,3`），慢机 8014 独占 **GPU 1**。

于是 cleanup 的规则变成：**只杀物理落在 0/2/3 上的计算进程，GPU 1 一概不碰。**

```bash
local _clean_gpus="${GPUS:-0,2,3}"
while read -r _pid _gidx; do
  case ",${_clean_gpus}," in *",${_gidx},"*) _doomed+=("$_pid") ;; esac
done < <(awk -F', *' 'NR==FNR{gi[$1]=$2; next} ($2 in gi){print $1, gi[$2]}' \
           <(nvidia-smi --query-gpu=uuid,index --format=csv,noheader) \
           <(nvidia-smi --query-compute-apps=pid,gpu_uuid --format=csv,noheader))
```

**这个规则与实现无关、不可绕过**：只要进程在 GPU 1 上，清理就不动它。

### 11.3 加上 `ensure_8014()`：脚本自己负责慢机

```bash
ensure_8014 [model]     # 健康就复用；不健康就启动；模型变了就重启
```

调用点两处：
- **准备阶段**：cleanup 之后立刻确保（否则 dualmaps 臂全废）
- **每个臂开跑前**：中途死了，下一个臂会重建 —— 而不是静默降级成 3 引擎

还记了一个 `/tmp/slow8014.model`，用于判断「现在跑的是不是我需要的那个模型」。

### 11.4 验证

```
=== 准备 ===
  [8014] 启动（GPU 1, cap=1, model=Llama-3-8B-Instruct）...
  [8014] 就绪（45s）
  0, 82330 MiB / 1, 82348 MiB / 2, 82330 MiB / 3, 82330 MiB   ← 4 引擎齐全
########## A（单应用 λ=16）##########
  [8014] ok (健康, model=Llama-3-8B-Instruct)                  ← cleanup 之后仍然活着
```

**连续 10 次采样（21:08:17→21:09:02）8014 一直 `health=200`、GPU1 稳定 82348 MiB。**

对比 R31：修前每轮 cleanup 后 `8014=000`、`gpu1=2MiB`。

### 11.5 这条经验的一般形式

| 反模式 | 后果 | 正解 |
|---|---|---|
| 配置里写了 `CERES_EXTRA_ENGINES` 就假设引擎存在 | 4 引擎退化成 3，数据静默失真 | **启动前健康检查**，失败即 `exit 5` |
| 用命令行特征识别"自己的进程" | 依赖实现细节，换个版本就错 | **用资源归属**（GPU/端口/进程树根） |
| 清理时"杀掉所有不相干的" | 误杀自己依赖的外部服务 | **把清理范围限定在自己管理的资源上** |

## 十二、R32b：速率口径表达不了固定开销

### 12.1 修完之后**还是**错的

修完「失败即最快」+「GPU 归属清理」+「ensure_8014」后重跑 A 组，
PARROT/AYO 终于正常了（56.5% / 52.5%），但三个 dualmaps 臂**仍然废**：

| 臂 | acc | p50 | 说明 |
|---|---|---|---|
| PARROT | 56.5% | 0.691s | ✅ |
| AYO | 52.5% | 0.733s | ✅ |
| BASE | 8.5% | 0.025s | ❌ |
| FULL | 11.5% | 0.028s | ❌ |
| DYN | 3.5% | 0.022s | ❌ |

日志：

```
[probe] http://127.0.0.1:8014 failed: Connection refused
dist[8010=4% 8011=6% 8012=4% 8014=86%]
svcmin_dbg[8010=1826 8011=2587 8012=2476 8014=0]
```

**8014 在这次运行中途又断了**，而「未知引擎」依然被算成最优（86%）。

### 12.2 为什么 R31 的「保守默认速率」没用

R31 把无数据引擎的默认速率从 `900 tok/s` 改成「已知引擎里最慢的速率」。
看起来已经保守了，但**速率口径无法表示固定开销**：

| 口径 | 快机（fixed=0.18s, 2.8ms/tok） | 未知引擎 |
|---|---|---|
| affine（正确） | `0.18 + 128×0.0028 = 0.54s` | 应该 ≥ 0.54s |
| 速率（错误） | `1/0.0028 = 357 tok/s` → `128/357 = 0.36s` | **0.36s < 0.54s → 更便宜** |

**所以「未知」永远赢过「已测」** —— 因为速率模型把 0.18s 的固定开销抹掉了。

### 12.3 正解：未知引擎按「已知最慢的 affine 估计」兜底

```python
if fx <= 0 and pt <= 0:
    _worst = None
    for _u2 in self.inflight:
        _f2 = self.svc_fixed.get(_u2, 0.0)
        _p2 = self.svc_pertok.get(_u2, 0.0)
        if _f2 > 0 or _p2 > 0:
            _v2 = _f2 + tok * _p2
            _worst = _v2 if _worst is None else max(_worst, _v2)
    if _worst is not None:
        return _worst
```

**这样「未知」永远不优于「已测」**；只有其他引擎都排满时才可能被选中 ——
既没有永久排除慢机，也没有让「未知」冒充最优。

### 12.4 验证

```
=== 估计值 ===
  快机(8010) est = 0.5384s
=== 300 次派发分布 ===
  8010=300
=== 判定 ===
  PASS：未知引擎占比 0%（≈1/4，没有被当成最优）
```

node-3 上（4 引擎、其中 1 台未知）：**未知占比 19%**，从 86% 降下来。

### 12.5 一句话总结这个 bug 家族

> **同一个错误在三个不同层面各出现了一次：**
> 1. **数据层**：失败的调用被记成「服务观测」
> 2. **清理层**：按命令行特征识别自己的进程（vLLM 换个版本就失效）
> 3. **估计层**：用速率口径代替 affine 口径，把固定开销抹掉
>
> **三次都是"让未知/异常显得更好"。** 凡是"缺省值偏乐观"的地方，都是这类 bug 的温床。

## 十三、R33：真凶是 `remote_cleanup.sh` 的三处杀点

### 13.1 又一个"我查错了文件"

前两轮我一直在改 `run_all_final.sh` 的 `cleanup()` 和 `run_trace.sh`。
但实际用的是 **`run_trace_reuse.sh`**，它在**每次运行结束时**调用
`remote_cleanup.sh`（`run_trace_reuse.sh:333`，输出写进 `$OUT/cleanup.log`）。

而 `remote_cleanup.sh` 有三处会把慢机杀掉：

| # | 代码 | 为什么杀到 8014 |
|---|---|---|
| 1 | `pkill -9 -f "vllm_api_server.py"` | 外层入口就是这个名字 |
| 2 | `pkill -9 -f "vllm.entrypoints.openai.api_server"` | 慢机的**推理子进程**（shim 会 spawn `--port 9014`） |
| 3 | `pgrep -f "EngineCore\|vllm"` + cwd 判定 → `kill_tree` | 外层 api_server 名字里有 `vllm`，但它不占 GPU，所以"按 GPU 跳过"那步查不到 UUID，等于没跳过 |

**三处都得修，少一处 8014 就死。** 这也是为什么前面两轮"修了却没用"。

### 13.2 修法

```bash
# 1) 外层
for _p in $(pgrep -f "vllm_api_server.py"); do
  case "$(tr '\0' ' ' < /proc/$_p/cmdline)" in
    *--port\ 8014*) ;;                 # 慢机，放过
    *) kill -9 "$_p" ;;
  esac
done

# 2) 推理子进程
for _p in $(pgrep -f "vllm.entrypoints.openai.api_server"); do
  case "$(tr '\0' ' ' < /proc/$_p/cmdline)" in
    *--port\ 9014*) ;;                 # 慢机的子进程，放过
    *) kill -9 "$_p" ;;
  esac
done

# 3) cwd 扫描：进入判定前先按命令行排除慢机
_cmd0=$(tr '\0' ' ' < /proc/$p/cmdline)
case "$_cmd0" in *--port\ 8014*|*--port\ 9014*) continue ;; esac
```

### 13.3 验证（这次是干净的单点测试）

```
=== 起 8014 === 8014 就绪（40s）
=== 执行 remote_cleanup.sh ===
--- remaining our procs ---
1721602 ./venv/bin/python baseline/vllm_api_server.py --port 8014 ...
--- gpu ---
0, 2 MiB   1, 82348 MiB   2, 2 MiB   3, 2 MiB
=== cleanup 后 ===
  8014=200   GPU1: 82348 MiB   vllm 进程: 1
=== PASS：remote_cleanup 不再杀掉 8014 ===
```

**修前**：`8014=000`、`GPU1=2 MiB`、`vllm 进程: 0`。

### 13.4 这个 bug 造成的实际失真

修前跑出来的 parrot 臂（应受 rr 均分，4 台各 ~25%）：

```
url 分布: {'8010': '34%', '8011': '33%', '8012': '33%'}      ← 8014 一次都没收到
pred 空 = 44/200 (22%)
acc = 55.0%
```

**8014 在臂启动时就被清掉了，所以：**
- **rr 臂实际只有 3 台引擎**，不是 4 台
- **22% 的请求失败**（`pred` 为空），真实准确率应是 `55.0 / 0.78 ≈ 70%`
- **dualmaps 臂**则会把流量打到已死的 8014（历史 `dist[8014=86%]`）

**所以此前所有 4 引擎的 A 组数字都不可用。**

### 13.5 教训：清理脚本比实验脚本更容易成为污染源

| 反模式 | 本次表现 |
|---|---|
| 用 `pkill -f` 按名字清进程 | 匹配到了不该清的外部服务 |
| 一个服务由"外层 + spawn 的子进程"组成 | 只保护外层，子进程被杀 → 外层跟着退出 |
| 同一份清理逻辑分散在多个脚本里 | `run_all_final` / `run_trace` / `run_trace_reuse` / `remote_cleanup` 各一套 |
| 只在"跑实验"时验证清理 | 应该**单独**测一次 `cleanup` 后目标是否还活着 |

**最后一条是本次能定位的关键**：写了一个 12 行的单点测试（起 8014 → 跑 cleanup → 查 health），
才把"三处杀点"逐一定位出来。**在整条流水线里排查是排查不出来的。**
