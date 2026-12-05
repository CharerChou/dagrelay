# DyFlow 的第一个正向优化：plan 用 stop 截断

> **2026-11-30，Round 18。concurrency=1，单引擎，wf200 200 题。**

## 一、问题

**plan 步骤的 prompt 要求「写一行计划，不要数字」，但 LLM 完全无视：**

```
输出（703 字符，192 tokens 打满）：
"Convert minutes to hours, multiply by hourly wage.\n\n
 Step 1: Convert 50 minutes to hours.\n
 Step 2: Multiply the number of hours by Weng's hourly wage.\n
 ...
 Step 1: Convert 50 minutes to hours. 50/60 = 5/6 hour\n
 Answer: $10\n
 The final answer is $10. I hope it is correct. Thank you for your time..."
```

**它实际在做「完整求解」，不是「写计划」。**

**后果：**
- **生成 192 tokens（0.7s），纯浪费**
- **注入这个「另一个完整解答」会干扰模型自己的推理（−4~5pp）**

## 二、修复：用 `stop=["\n\n"]`

**引擎支持 stop（`vllm_api_server.py` 的 `if data.get("stop"): body["stop"] = data["stop"]`），
balancer 也正确转发（已验证）。**

**在 `do()` 里给 plan 步骤加 `stop=["\n\n"]`：**

```python
if sp.get("kind") == "plan":
    txt, _dt, _meta = ask_direct(a.balancer, prompt, _bud, sig,
                                 stop=["\n\n"])
else:
    txt, _dt, _meta = ask_direct(a.balancer, prompt, _bud, sig)
```

**效果（直接测）：**

| 方式 | 长度 | tokens |
|---|---|---|
| 无 stop | 703 字符 | **192**（打满） |
| 有 stop | **51 字符** | **10** |

**输出变成：`' Convert minutes to hours, multiply by hourly wage.'`** —— 这才是真正的一句话计划。

## 三、端到端效果

| 配置 | acc | 中位 | p90 | gen 中位 |
|---|---|---|---|---|
| **优化前（无 stop）** | 62.0% | **0.72s** | **1.04s** | 0.71s |
| **优化后（有 stop）** | 61.5~63.5% | **0.61s** | **0.88~0.90s** | **0.60s** |
| 变化 | 不变 | **−15%** | **−14%** | **−15%** |

**三次重复延迟稳定在 0.61~0.62s。**

## 四、注入从「有害」变成「无害」

| 配置 | acc（无 stop） | acc（有 stop） |
|---|---|---|
| 不注入 | 62.0% | 61.5~63.0% |
| **注入** | **58.0%（−4pp）** | **62.5~63.5%（无害，可能 +1pp）** |

**为什么？**

**优化前：注入的是「另一个完整解答」（含答案和推理），与模型自己的推理冲突。**

**优化后：注入的是「一句话的方法」（'Convert minutes to hours, multiply by wage'），
这是有用的指引，不会冲突。**

**这正好实现了目标的要求：「计划必须保留并对执行产生实际影响」。**

**现在 plan 真的在起作用：它是一句话的方法提示，而且不再有害。**

## 五、这个优化的性质

**不是「减少生成量」的一刀切，而是「让 plan 做它该做的事」。**

| 对比 | 优化前 | 优化后 |
|---|---|---|
| plan 的语义 | 完整求解（偏离设计） | 一句话方法（符合设计） |
| plan 的 token | 192 | **10** |
| 注入的影响 | 有害（−4pp） | 无害 |
| 延迟 | 0.72s | **0.61s（−15%）** |

**符合「智能化」：用 `stop` 精确控制输出的语义边界，而不是调阈值。**

## 六、同步状态

- **H100（2213）**：已应用，已验证
- **node-3（2210）**：待同步

## 七、这是 18 轮里 DyFlow 的第一个正向结果

| 之前的尝试 | 结果 |
|---|---|
| dynamic 改结构 | −23pp（确定性否定） |
| plan 注入（完整解答） | −4~5pp |
| **plan stop 截断 + 注入** | **延迟 −15%，准确率不变** ✅ |

**机制：不是改 DAG 结构，而是让 plan 的输出「短而准」。**

## 八、可复现

```bash
bash $CERES_ROOT/pst.sh    # stop 前后对比
bash $CERES_ROOT/tsp.sh    # 验证 stop 在引擎/balancer 链路上生效
```
