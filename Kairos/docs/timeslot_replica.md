# timeslot 基线复刻：三轮迭代后仍不可信（2026-11-30，Round 34）

> **结论先说：这次复刻没有达到「可以作为公平对照」的程度。
> 记录它，是因为「失败的对基线与成功的对照组同样重要」。**

## 一、为什么要做这件事

上一轮我发现：**基线 `Ceres-main` 的派发不是 `rr`**，而是「优先级队列 + KV 显存增长预测 +
0.1s 时间槽预留 + 跳过 busy 引擎」。而我们的 A 组里 `AYO` 臂用的是 `rr` ——
**这是一个被弱化的基线**，据它算出的 `FULL vs AYO p90 −58%` 可能严重高估。

所以我要补一个真正贴近基线的 `timeslot` 臂。

## 二、复刻的是什么（基线源码事实）

```python
# Ceres-main/framework/balancer/balancer.py: select_req_and_decide_llm
# 每 0.1s：按优先级排序取队首 → try_add_request(...)
# Ceres-main/framework/balancer/memory_perceptor.py: try_add_request(urls, ...)
for llm_url in urls:
    if metrics["waiting"] is True: continue          # (a) 跳过 busy
    if mem_pred.try_add_request(msg_id, prompt_length, predicted_time):
        available_llms.append((llm_url, pred_max_tokens))
available_llms.sort(key=lambda x: x[1])              # (b) 选预测 KV 最小
```

`try_add_request(msg_id, prompt_length, predicted_time)` 内部：

```python
start_time = current_time - (current_time % self.interval_length)   # 0.1s 对齐
end_time = start_time + new_request.predicted_time
# 把 [start_time, end_time] 覆盖的每个 interval 都占上，检查 KV 累积是否超限
```

## 三、我实现的 `DISPATCH=timeslot`

- `_ts_slots[url][slot_idx] = 已占用数`，`_ts_res[url] = [(start, n), ...]`
- `_est_svc(url, tok)`：与成本模型同口径的服务时间（affine / ServiceModel / 未知按最慢）
- `_ts_pick(slot)`：跳过 `engine_waiting>0` → 检查 `[idx, idx+n)` 是否都未超 cap →
  主键选「预测窗口内占用量最小」，次键 KV 比例，末键预测时长
- 命中后 `return`，**不回落到我们的任何机制**（避免 DM_CHEAP / PREFER_FAST 污染）

## 四、三轮迭代与结果

| 轮次 | 发现的问题 | timeslot p90 | 同期 rr p90 |
|---|---|---|---|
| 1 | `--dispatch` 的 `choices` 里没有 `timeslot`（argparse 直接拒绝） | 起不来 | — |
| 2 | **时间槽预留从不释放** → 槽位泄漏、引擎恒"满"、请求无限排队 | **9.91s** | 3.29s |
| 3 | 加了 release（按 url FIFO 归还） | **6.43s** | 3.29s |

**第 3 轮仍比 `rr` 差一倍。真实的基线不可能比轮询更差** —— 说明复刻仍有偏差。

## 五、为什么判定「不可信」而不是「基线就是差」

**判据不是"结果对我有利/不利"，而是"结果与已知事实矛盾"：**

基线在有优先级的真实工作负载上被设计成优于轮询（否则论文不会用它做 baseline）。
`6.43s > 3.29s` 意味着复刻比"什么都不做"更糟，这在机制上说不通。

**最可能的三处偏差：**

1. **`engine_waiting > 0` 就跳过** —— 在 64 并发下 vLLM 几乎总有排队，
   于是频繁全部跳过、`_ts_pick` 返回 None，请求在我们的 `submit()` 队列里长时间滞留。
   基线的 `is_queue` 是**主动停在取队列**，语义与"返回 None 让调用方等"并不等价。
2. **0.1s 槽位粒度 vs 64 并发** —— 同一 100ms 窗口内的 64 个请求映射到同一批槽位，
   前 8 个占满后其余全部失败。基线的并发度（agent 数）远低于 64。
3. **`pred_max_tokens` 只是代理** —— 我用"窗口占用量 + KV 比例"近似，
   而基线是真实的 KV 累积内存预测（含 `S_k × interval_length` 的增长）。

## 六、因此本轮**不产生**任何「我们优于基线」的声明

保留的只有两个可复用的产物：

| 产物 | 状态 |
|---|---|
| `DISPATCH=timeslot` 实现 | 语义测试全过（跳过 busy / 预留生效 / 均衡），但**端到端未校准** |
| 两份实测数字 | 仅作为"复刻迭代过程"记录，**不得引用为基线性能** |

## 七、正确的做法（下一步）

**不要再复刻，直接跑真实基线。**

我们手上有 `Ceres/Ceres-main` 全套代码，它可以独立启动（自己的 balancer + orchestrator）。
用它跑同一份 wf200、同一批引擎，得到的才是**基线真实的 p90**。

代价是它依赖 Kafka 与 orchestrator，启动更重；但这是唯一不引入"复刻偏差"的路径。

**次优**：把 `AYO` 臂从 `rr` 换成 `least`（最小在途数）——这是**我们代码里已有、且实现可信**的
负载感知策略（`choices` 里也有）。它比 `rr` 强、比复刻可信，可以作为"强基线"的下界。

## 八、顺带发现的一个真实问题

```python
# balancer.py 的 argparse
choices=["dualmaps", "rr", "least"]
```

**`p2c` / `prefix` / `wrr` 三个分支在 `_pick_url_inner` 里都实现了，但从官方入口不可达。**

这是"实现与入口不一致"的遗留项。本次只放开了 `timeslot`（因为要对照），
其余三个**没有**一并放开 —— 未经验证的策略暴露成可选项是另一种风险。

## 九、可复现

```bash
# 语义测试（三个断言：跳过 busy / 预留生效 / 均衡）
./venv/bin/python test_timeslot.py

# 端到端（引擎需先就绪）
bash tsc.sh
```
