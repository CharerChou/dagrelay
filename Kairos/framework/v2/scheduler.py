# -*- coding: utf-8 -*-
"""v2 调度层：结构优先级 + 老化（保留我们已验证的方案）。

Kairos 原文用 Wasserstein+MDS 学 agent 优先级；我们改用"结构签名"：
剩余步数 s、分支数 b、是否命中记忆 m 直接给出优先级，无需训练。
老化（aging）解决"短请求一直插队、长请求被饿死"。
"""
from __future__ import annotations

import time
from dataclasses import dataclass, field
from typing import Dict, List


@dataclass
class Pending:
    """队列里的一个请求。"""

    key: str
    s: int = 2          # 剩余步数
    b: int = 1          # 分支数
    m: int = 0          # 是否命中记忆（0/1）
    w: int = 0          # 预估总 token 数（工作量，§169）
    a: int = 0          # LAS_ATTAINED：本请求**已完成**的步数（已获得的服务量）
    enqueued_at: float = field(default_factory=time.time)


# ============================================================================
# 负载信号（供多维度优先级自适应权重用，§184）
#
# 设计意图：调度策略应随系统状态变化，而不是一套固定规则用到底。
#   · 队列空/低负载：排序越简单越好（任何"聪明"的排序都只会引入抖动）
#   · 高负载：工作量维度权重上升（SRPT 收益随排队加剧而增大）
#   · 长请求被压太久：老化权重上升（防饿死）
#
# 由 balancer 在每次派发前调用 set_load() 更新；未调用时视为低负载。
# ============================================================================
_LOAD = {"util": 0.0}


def set_load(util: float) -> None:
    """更新系统利用率（0~1）。balancer 每次派发前调用。"""
    try:
        _LOAD["util"] = max(0.0, min(1.0, float(util)))
    except (TypeError, ValueError):
        pass


def get_load() -> float:
    return _LOAD["util"]


def _n01(x: float, lo: float, hi: float) -> float:
    """把 x 线性归一化到 0~1（超出范围截断）。"""
    if hi <= lo:
        return 0.0
    return max(0.0, min(1.0, (float(x) - lo) / (hi - lo)))


def _n_log(x: float, lo: float = 16.0, hi: float = 1152.0) -> float:
    """对数归一化（工作量跨数量级时线性归一会失真）。"""
    import math as _m
    x = max(1.0, float(x or 0))
    return _n01(_m.log2(x), _m.log2(lo), _m.log2(hi))


def multi_dim_priority(p: Pending) -> int:
    """多维度加权优先级（CERES_PRIO_MODE=multi）。

    score = a*norm(w) + b*norm(s) + c*norm(b) - d*norm(waited)

    四个维度：
      w      : 预估总 token 数（工作量）
      s      : 剩余步数（结构深度）
      b      : 分支数（并行度）
      waited : 已等待时间（老化）

    权重随负载自适应（见 set_load）：
      低负载(util<0.3) : a→0, b→0, c→0, d 大   -> 近似 FCFS + 强老化
      高负载(util>0.8) : a 大, d 小              -> 偏 SRPT，老化仍保底
    老化始终保留一个小底，防止长请求被无限推迟。
    """
    import os
    import time as _t

    load = _LOAD["util"]

    # 统一工作量口径（P2，修 D-7）：
    # 命中缓存的请求服务时间≈0，所以它的"有效工作量/剩余步数/分支"都应视为 0。
    # 原来只在末尾 raw -= 1.0 做粗糙修正 —— 而 raw 范围是 [-0.5,0.9]，
    # 减 1.0 后几乎全被截断到同一档，等于没区分。
    # 现在从**归一化之前**就归零，让命中者在四个维度上都"很轻"，
    # 自然排到最前；且命中者之间仍按等待时间细化排序（比"全部返回 1"更细）。
    _hit = bool(getattr(p, "m", 0))
    _eff_tokens = 0 if _hit else (getattr(p, "w", 0) or 0)
    _eff_steps = 0 if _hit else getattr(p, "s", 1)
    _eff_branch = 0 if _hit else getattr(p, "b", 1)

    w_n = _n_log(_eff_tokens)
    s_n = _n01(_eff_steps, 1, 7) if not _hit else 0.0
    b_n = _n01(_eff_branch, 1, 4) if not _hit else 0.0
    waited = max(0.0, _t.time() - float(getattr(p, "enqueued_at", _t.time())))
    # 等待时间用 4 秒作为"满值"参考：超过 4 秒即认为已经等很久
    wd_n = _n01(waited, 0.0, 4.0)

    # 负载自适应权重
    a = 0.60 * load              # 工作量：只在有排队时才有意义
    bb = 0.20 * load             # 结构深度
    c = 0.10 * load              # 并行度

    # AGING_RISES_WITH_LOAD (R55)：老化权重必须随负载**上升**，不是下降。
    #
    # 原实现 d = 0.30 + 0.20*(1-load)：负载越高，老化越弱。
    # 而 R54 的实测（E3，38.5 req/s）显示：SRPT 在深队列下均值好 −8.0%、p90 好 −10.0%，
    # 但 **p99 恶化 +70.0%**（13.03s vs 7.67s）—— 长请求被饿死。
    #
    # 机制上是必然的：load→1 时 a=0.60、d=0.30，工作量权重是老化权重的 2 倍，
    # SRPT 完全主导；**而恰恰是过载时最需要老化来抵抗饥饿**。方向是反的。
    #
    # 修正：老化随负载上升（0.30 → 0.65）。
    # 过载时 d 略高于 a（0.65 vs 0.60），使"等得太久的请求"能压过"工作量小"的偏好，
    # 从而限制 SRPT 的最坏延迟；轻载时仍为 0.30，保留 SRQT 的均值优势。
    #
    # 这不是新增开关，而是把**同一个机制的方向修正**。
    # 旧行为保留为 CERES_AGING_MODE=old（默认 off，仅用于复现旧实验）。
    # (R55 实测结论) 老化随负载上升的版本**更差**，已回退为默认关闭的消融路径：
    #   38.5 req/s 下 new（上升）vs old（原实现）：均值 +8.4%、p90 +13.1%、p99 +3.3%。
    #   即"加强老化"并不能把尾部拉回 FCFS 的水平（fcfs p99 7.69s vs srpt 13.19s），
    #   说明尾部问题不在这一个权重上，而在评分机制本身（见主文档 §139）。
    if os.environ.get("CERES_AGING_MODE", "old") == "load":
        d = 0.30 + 0.35 * load          # 默认关：仅用于复现这次失败的实验
    else:
        d = 0.30 + 0.20 * (1.0 - load)   # 默认：原实现

    raw = a * w_n + bb * s_n + c * b_n - d * wd_n

    # PRIO_SCORE_FLOAT (R56)：排序键改为**连续浮点**，去掉 9 档量化。
    #
    # 起因（R55 实测）：把老化权重从 0.30 提到 0.65 后，p99 几乎不动（13.19 -> 13.63s），
    # 而 FCFS 的 p99 是 7.65s。说明**权重不是杠杆** ——
    # 因为 `order()` 的排序键是 `score - aging*waited`，而 aging=0（默认关），
    # 于是唯一的区分度来自这个 9 档整数分数，连续权重的大部分变化被四舍五入吃掉。
    #
    # **两条老化通道都失效了**：分数内的老化被量化吃掉，分数外的 aging 被设成 0。
    #
    # 修正：分数直接返回浮点 raw（不再量化），让连续估计真的参与比较。
    # 这符合目标第 3 条："优先使用可解释的连续估计……避免固定分档"。
    #
    # 命中者（复用结果，服务时间≈0）必须严格排在最前：给一个足够大的负偏移。
    # 旧行为保留为 CERES_PRIO_SCORE=bucket（默认关闭，仅用于复现）。
    if os.environ.get("CERES_PRIO_SCORE", "float") == "float":
        return (raw - 10.0) if _hit else raw

    # bucket 模式仍需要这个下压（float 模式在返回前已处理）
    if _hit:
        raw -= 0.20

    # raw 大致在 [-0.5, 0.9]，映射到 1..9（越小越先）
    score = 1 + int(round(max(0.0, min(1.0, raw + 0.1)) * 8))
    return max(1, min(9, score))


def struct_priority(p: Pending) -> int:
    """1..9，数值越小越先。命中记忆最优先，其次剩余步数少，再其次分支少。

    CERES_SCHED_HIT=1 时改用"命中即最高优先级"：
    实测（离线 14 个 LTS 运行）表明，命中缓存的请求服务时间≈0，
    而原来的"m 只减 1"不足以让它排在前面——4 步命中(4-1=3) 仍输给 1 步未命中(1)。
    改成命中直接取 1，排序准确率从 ~79% 提到 ~98%，未命中场景零影响。
    """
    import os as _os

    # CERES_PRIO_MODE=multi：多维度加权（§184）
    #   四维度 w/s/b/waited 加权，权重随负载自适应（见 set_load）
    #   与 single 模式的差别：不再依赖单一阈值分档，而是连续加权
    if _os.environ.get("CERES_PRIO_MODE", "multi") == "multi":
        return multi_dim_priority(p)

    # HIT_PRIO_COMPOSE：修复 SCHED_HIT 与 PRIO_WORKLOAD 互斥的问题。
    #
    # 原实现：
    #   if SCHED_HIT == "1":
    #       if p.m: return 1
    #       return ...            # 直接返回
    #   if PRIO_WORKLOAD == "1":  # 永远不执行（死代码）
    #
    # 而 FULL_STACK 同时开了两者，所以 §169 的工作量维度**完全没生效**。
    #
    # 修复：命中仍然取 1（绝对最高），未命中的走统一评分逻辑
    # （PRIO_WORKLOAD 优先，否则按步数），并把结果下界钳到 2，
    # 保证"命中者严格排在所有未命中者之前"。
    _hit_mode = _os.environ.get("CERES_SCHED_HIT", "1") == "1"
    if _hit_mode and p.m:
        return 1                          # 命中：绝对最高优先级
    _floor = 2 if _hit_mode else 1        # 命中优先时，未命中最低也是 2
    # PRIO_WORKLOAD：引入"工作量"维度（结构性改进，见拆解文档 §169）
    #
    # 缺陷：s=（剩余步数）只有 1/2/4/7 几档。在异构多应用负载里，
    # 同一步数但 token 数差 10 倍的请求会得到完全相同的优先级，
    # 排序退化为 FCFS。
    # 仿真（7 应用，token 16~384）：按 token 排序 vs 按步数排序
    #   利用率 130%: 均值 -20.0%，p90 -53.8%
    #   利用率 160%: 均值 -16.5%，p90 -40.0%
    # 且"按 token"与"按真实服务时间（oracle）"结果**完全相同**，
    # 说明 max_tokens 是服务时间的完美代理。
    #
    # 实现：把预估总 token 数（w）按 2 的幂分档映射到 1..9。
    # w 的范围 16~1152（tiny 到 wf7）-> 档位 1~7，比步数的 3 档细得多。
    if _os.environ.get("CERES_PRIO_WORKLOAD", "0") == "1":
        import math as _math
        _w = getattr(p, "w", 0) or 0
        if _w > 0:
            _score = 1 + int(_math.log2(max(1.0, float(_w))) - 4.0)   # 16->1, 32->2, ...
            if p.m:
                _score -= 1
            _score += max(0, int(p.b) - 1)
            return max(_floor, min(9, _score))
    base = max(1, int(p.s))
    score = base
    if p.m:
        score -= 1
    score += max(0, int(p.b) - 1)
    return max(_floor, min(9, score))


def las_priority(p: "Pending"):
    """LAS_ATTAINED (R56)：Least Attained Service 排序键。

    排队论里的 LAS（也叫 FB，Foreground-Background）：
      **优先服务"到目前为止获得服务最少"的那个请求。**

    与 SRPT 的关键差别：
      SRPT 按【剩余】量排序 -> 长请求永远排在后面 -> **会饿死**（R54 实测 p99 +70%）。
      LAS 按【已获得】量排序 -> 长请求一旦累积的服务超过别人，就自然升到最前 -> **饥饿自由**。

    理论性质：在重尾服务时间分布下，LAS 的平均响应时间接近 SRPT，
    而最坏情况延迟有界 —— 这正是"既保住均值、又不让 p99 爆掉"所需要的。

    实现上只用两个观测量：a（已完成步数）与入队时间。
      hit 请求（m=1）不用花时间，直接排最前；
      其余按 a 升序，a 相同则先到先服务（FIFO）。
    **注意：这里没有任何权重、阈值或分档** —— 键就是整数计数。
    """
    import os as _os
    _hit = 1 if getattr(p, "m", 0) else 0
    return (0 if _hit else 1, int(getattr(p, "a", 0) or 0), p.enqueued_at)


def plasma_priority(p: "Pending"):
    """SPS 的程序级 plasma 排序键（Autellix/PLASMA 思路）。

    优先级 = **已完成步数 / 程序总步数**（比例），而不是绝对已完成步数。

    为什么必须用比例：
      R56 的 las_priority 用绝对 `a` 升序 —— 于是"步数多的程序"每一轮都被
      "步数少的程序"插队，4 步题被系统性饿死（实测 p99 20.65s、均值 2.492s，
      三者中最差）。
      用比例后：3/4 的程序 frac=0.75，新到的 1 步程序 frac=0，新到的 4 步程序 frac=0。
      **长程序随推进自然升权 => 饥饿自由**，同时短程序仍然优先完成（均值不退化）。

    总步数 = a + s（已完成 + 剩余关键路径）。s 来自签名，缺省 2。
    """
    a = max(0, int(getattr(p, "a", 0) or 0))
    s = max(1, int(getattr(p, "s", 2) or 2))
    frac = a / float(a + s)
    _hit = 1 if getattr(p, "m", 0) else 0
    # 命中者排最前；其余按 frac 升序；同 frac 先到先服务
    return (0 if _hit else 1, frac, p.enqueued_at)


def order(queue: List[Pending], aging: float = 0.0, now: float = None) -> List[Pending]:
    """按有效优先级排序；aging 表示"每秒抵扣多少档"。

    CERES_SCHED=las 时改用 Least Attained Service（饥饿自由，见 las_priority）。
    """
    import os as _os
    now = time.time() if now is None else now
    _sched = _os.environ.get("CERES_SCHED", "srpt")
    if _sched == "las":
        return sorted(queue, key=las_priority)
    if _sched == "plasma":
        return sorted(queue, key=plasma_priority)
    return sorted(queue, key=lambda p: (struct_priority(p) - aging * max(0.0, now - p.enqueued_at),
                                        p.enqueued_at))
