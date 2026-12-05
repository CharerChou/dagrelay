# -*- coding: utf-8 -*-
"""① DyFlow 的 Designer：把一条请求拆成"分支 + 步骤"的计划。

第一期实现是**规则版 Designer**（不额外调 LLM）：目的是先把 `s / b` 这条结构信号
打通、并能被单测稳定复现；`CERES_DESIGNER=llm` 时走 LLM 版（失败自动回退规则版）。

为什么规则版也能撑住论文：
- 我们的负载里"需要裂变分支"的请求是由**负载生成器的 branch_hint** 指定的（§7.2 旋钮 1），
  规则版按 hint 裂变即可，不会污染"分支率"这个自变量；
- LLM 版只是把"拆解质量"做好，属于工程增强，不改变四项工作的因果结构。

计划（Plan）的数据结构刻意做成纯 JSON：它要塞进 `Message`（Kafka pickle），
再被 Executor 读出来执行。
"""

from __future__ import annotations

import json
import os
import re

from framework.las import classify
from framework.orchestrator.policy import Policy, Signals
from framework.structure import normalize_text

DESIGNER_MODE = os.environ.get("CERES_DESIGNER", "rule")     # rule | llm
MAX_BRANCHES = int(os.environ.get("CERES_MAX_BRANCHES", "3"))
LOOKUP_TOKENS = int(os.environ.get("CERES_EST_LOOKUP_TOKENS", "420"))
ANALYZE_TOKENS = int(os.environ.get("CERES_EST_ANALYZE_TOKENS", "640"))
SOLVE_TOKENS = int(os.environ.get("CERES_EST_SOLVE_TOKENS", "700"))

_COMPARE_RE = re.compile(r"(compare|contrast|difference|versus|vs\.?|比较|对比|差异|异同)", re.I)
_IMPACT_RE = re.compile(r"(impact|effect|influence|why|explain|影响|为什么|为何|意义)", re.I)


class StepSpec:
    __slots__ = ("step_id", "branch_id", "step_type", "subgoal", "max_tokens", "est_tokens")

    def __init__(self, step_id, branch_id, step_type, subgoal,
                 max_tokens=128, est_tokens=400):
        self.step_id = step_id
        self.branch_id = branch_id
        self.step_type = step_type
        self.subgoal = subgoal
        self.max_tokens = int(max_tokens)
        self.est_tokens = int(est_tokens)

    def to_dict(self):
        return {"step_id": self.step_id, "branch_id": self.branch_id,
                "step_type": self.step_type, "subgoal": self.subgoal,
                "max_tokens": self.max_tokens, "est_tokens": self.est_tokens}

    @classmethod
    def from_dict(cls, d):
        return cls(d["step_id"], d["branch_id"], d["step_type"], d["subgoal"],
                   d.get("max_tokens", 128), d.get("est_tokens", 400))

    def __repr__(self):
        return f"Step({self.branch_id}:{self.step_type}:{self.subgoal[:24]})"


class Plan:
    __slots__ = ("branches", "deps", "difficulty", "budget", "reason", "task_type",
                 "skip_writer")

    def __init__(self, branches, difficulty="complex", budget=6, reason="", task_type="",
                 skip_writer=False, deps=None):
        # branches: dict[branch_id] -> list[StepSpec]
        # deps:     dict[branch_id] -> list[branch_id]，表示"先跑完这些再跑我"
        self.branches = branches
        self.deps = {k: list(v) for k, v in (deps or {}).items()}
        self.difficulty = difficulty
        self.budget = int(budget)
        self.reason = reason
        self.task_type = task_type
        self.skip_writer = bool(skip_writer)

    @property
    def b(self) -> int:
        return len(self.branches)

    @property
    def depth(self) -> int:
        return max((len(v) for v in self.branches.values()), default=0)

    @property
    def total_steps(self) -> int:
        return sum(len(v) for v in self.branches.values())

    def steps_of(self, branch_id):
        return self.branches.get(branch_id, [])

    def to_dict(self):
        return {
            "branches": {k: [s.to_dict() for s in v] for k, v in self.branches.items()},
            "difficulty": self.difficulty,
            "budget": self.budget,
            "reason": self.reason,
            "task_type": self.task_type,
            "deps": {k: list(v) for k, v in self.deps.items()},
            "b": self.b,
            "depth": self.depth,
            "total_steps": self.total_steps,
        }

    @classmethod
    def from_dict(cls, d):
        if not d:
            return None
        branches = {k: [StepSpec.from_dict(s) for s in v]
                    for k, v in (d.get("branches") or {}).items()}
        return cls(branches, d.get("difficulty", "complex"), d.get("budget", 6),
                   d.get("reason", ""), d.get("task_type", ""),
                   deps=d.get("deps") or {})

    def __repr__(self):
        return (f"Plan(b={self.b}, depth={self.depth}, steps={self.total_steps}, "
                f"B={self.budget}, {self.difficulty})")


def _topic(question: str, limit: int = 60) -> str:
    t = (question or "").strip().replace("\n", " ")
    return t[:limit] if t else "未知主题"


def _hint_branch_count(hint: dict, question: str) -> int:
    raw = (hint or {}).get("branch_hint")
    try:
        n = int(raw)
        if n >= 1:
            return max(1, min(MAX_BRANCHES, n))
    except (TypeError, ValueError):
        pass
    # 没有显式 hint 时按题面推断
    if _COMPARE_RE.search(question or ""):
        return 2
    if _IMPACT_RE.search(question or "") and len(question or "") > 160:
        return 2
    return 1


_STATS_CACHE = {"ts": 0.0, "value": None}
_POLICY_NOTICE_DONE = False


def _queue_pressure():
    """返回 balancer 当前队列长度；查不到返回 None（带 0.3s 缓存）。"""
    import time as _t
    ttl = float(os.environ.get("CERES_PRESSURE_TTL", "0.3"))
    now = _t.time()
    if now - _STATS_CACHE["ts"] < ttl:
        return _STATS_CACHE["value"]
    value = None
    try:
        import json as _json
        import urllib.request as _ur
        url = os.environ.get("CERES_BALANCER_URL", "http://127.0.0.1:8080") + "/stats"
        with _ur.urlopen(url, timeout=0.15) as r:
            value = float(_json.loads(r.read().decode("utf-8")).get("queue_len", 0))
    except Exception:
        value = None
    _STATS_CACHE["ts"] = now
    _STATS_CACHE["value"] = value
    return value


class _Level:
    """给规则计划构造器用的轻量 difficulty 替身（learned 版要用）。"""

    __slots__ = ("level", "budget", "score")

    def __init__(self, level, budget, score=None):
        self.level = level
        self.budget = budget
        self.score = score


class Designer:
    """规则版 Designer（默认），可选 learned / band / llm。"""

    def __init__(self, mode: str = None):
        self.mode = (mode or os.environ.get("CERES_DESIGNER", DESIGNER_MODE)).lower()
        self._learned = None

    def _learned_model(self):
        if self._learned is None:
            from .designer_learned import LearnedDesigner
            self._learned = LearnedDesigner()
        return self._learned

    # ------------------------------------------------------------------ 入口
    @staticmethod
    def _slo_of(question: str) -> float:
        """按题目哈希把请求分到 SLO 档位（混合负载用）。

        `CERES_SLO_MIX="1:30,2:50,5:20"` 表示 30% 请求 1s、50% 2s、20% 5s。
        默认 0 -> 不启用 SLO 分档（走原逻辑）。
        """
        mix = os.environ.get("CERES_SLO_MIX", "").strip()
        if not mix:
            return 0.0
        slots = []
        for part in mix.split(","):
            if ":" not in part:
                continue
            t, w = part.split(":", 1)
            slots.extend([float(t)] * max(0, int(float(w))))
        if not slots:
            return 0.0
        h = sum(ord(c) * (i + 7) for i, c in enumerate(question or "")) % len(slots)
        return float(slots[h])

    @staticmethod
    def _is_big_model() -> bool:
        tag = (os.environ.get("CERES_MODEL", "") or "").lower()
        return any(k in tag for k in ("7b", "8b", "13b", "14b", "32b", "70b"))

    def design(self, question: str, hint: dict = None, difficulty=None) -> Plan:
        hint = hint or {}
        difficulty = difficulty or classify(question, hint)
        budget = difficulty.budget

        # ---- 统一策略：一个档位 + 四个信号（显式设置 CERES_POLICY 才启用）
        use_policy = bool(os.environ.get("CERES_POLICY"))
        global _POLICY_NOTICE_DONE
        if use_policy and not _POLICY_NOTICE_DONE:
            _POLICY_NOTICE_DONE = True
            legacy_on = [k for k in ("CERES_PLAN_MODE", "CERES_PLAN_SHAPE",
                                     "CERES_FORCE_LEVEL", "CERES_COMPLEX_STEPS",
                                     "CERES_ROUTE_BY_TYPE", "CERES_SLO_MIX")
                         if os.environ.get(k)]
            if legacy_on:
                print(f"[policy] NOTICE: CERES_POLICY={os.environ['CERES_POLICY']} "
                      f"已启用，以下旧开关将被忽略: {', '.join(legacy_on)}", flush=True)
        if use_policy:
            sig = Signals(
                task_type=(hint.get("task_type") or hint.get("category") or ""),
                question=question,
                slo=hint.get("slo") or 0.0,
                queue=_queue_pressure(),
                big_model=self._is_big_model(),
                budget=budget,
            )
            dec = Policy().decide(sig)
            plan = self._plan_from_decision(question, hint, difficulty, dec)
            return plan

        if self.mode in ("learned", "band"):
            plan = self._design_learned(question, hint, difficulty, budget)
            if plan is not None:
                return plan
        if self.mode in ("llm", "band"):
            plan = self._design_llm(question, hint, difficulty)
            if plan is not None:
                return plan
        # 档位开关：fast=一律 1 步；accurate=按难度分档；route=按题型规划
        plan_mode = os.environ.get("CERES_PLAN_MODE", "").lower()
        if os.environ.get("CERES_ROUTE_BY_TYPE", "0") == "1":
            plan_mode = "route"
        if plan_mode == "auto":
            # 多信号自主切换：
            #   (a) 题型决定"该走几步"（multihop 必须 2 步）；
            #   (b) 请求若带 SLO 预算且很紧，且不是 multihop，就降级为 1 步；
            #   (c) 未知题型回落到 1 步。
            try:
                slo = float((hint or {}).get("slo") or 0)
            except (TypeError, ValueError):
                slo = 0.0
            thr = float(os.environ.get("CERES_SLO_ROUTE_AT", "5.0"))
            routed = self._route_plan(question, hint, difficulty, budget)
            q = _queue_pressure()
            q_high = float(os.environ.get("CERES_Q_HIGH", "20"))
            if routed is None:
                routed = self._design_rule(question, hint, _Level("simple", budget), budget)
                routed.reason = f"auto:fallback,slo={slo:g},q={q}"
            else:
                n_steps = sum(len(v) for v in routed.branches.values())
                must_multi = routed.task_type in ("multihop",)
                too_late = (0 < slo < thr) or (q is not None and q >= q_high)
                if n_steps > 1 and not must_multi and too_late:
                    routed = self._design_rule(question, hint, _Level("simple", budget), budget)
                    why = "slo" if (0 < slo < thr) else "queue"
                    routed.reason = f"auto:downgrade({why}),slo={slo:g},q={q}"
                else:
                    routed.reason = f"{routed.reason},auto,slo={slo:g},q={q}"
            routed.skip_writer = self._skip_writer(routed.task_type)
            return routed
        if plan_mode == "route":
            routed = self._route_plan(question, hint, difficulty, budget)
            if routed is not None:
                routed.skip_writer = self._skip_writer(routed.task_type)
                return routed
        # hint 里的 force_level 优先（SLO 分档按请求指定档位），其次才是全局环境变量
        force = str((hint or {}).get("force_level") or
                    os.environ.get("CERES_FORCE_LEVEL", "")).lower()
        if not force and plan_mode == "fast":
            force = "simple"        # 默认档：钉死 1 步
        if force in ("simple", "complex"):
            # 消融用：强制所有请求走同一档，用来判断收益来自“路由”还是“步数本身”
            use_budget = budget if force == "simple" else max(
                budget, int(os.environ.get("CERES_LEARNED_MIN_BUDGET", "3")))
            plan = self._design_rule(question, hint, _Level(force, use_budget), use_budget)
            plan.reason = f"forced:{force},slo={(hint or {}).get('slo', 0)}"
            plan.skip_writer = self._skip_writer(plan.task_type)
            return plan
        plan = self._design_rule(question, hint, difficulty, budget)
        plan.skip_writer = self._skip_writer(plan.task_type)
        return plan

    # ---------------------------------------------------------------- 学习版
    def _design_learned(self, question, hint, difficulty, budget):
        """p >= 阈值走 1 步，否则走 2 步；band 模式下不确定带交给 LLM 规划器。"""
        model = self._learned_model()
        p = model.score(question)
        if p is None:
            return None
        th = float(os.environ.get("CERES_LEARNED_TH", "0.5"))
        lo = float(os.environ.get("CERES_PLANNER_LO", "0.35"))
        hi = float(os.environ.get("CERES_PLANNER_HI", "0.65"))
        if os.environ.get("CERES_PLANNER_BAND", "quantile") == "quantile":
            # 按训练集分数的分位数划带：模型越自信，固定概率区间越不触发。
            # 默认取 q45–q55（约 10% 流量），可用 CERES_BAND_LO_Q / HI_Q 调整。
            meta = getattr(model, "meta", {}) or {}
            pct = meta.get("pct") or {}
            lq = int(os.environ.get("CERES_BAND_LO_Q", "45"))
            hq = int(os.environ.get("CERES_BAND_HI_Q", "55"))
            qlo = pct.get(f"q{lq}", meta.get("band_q40"))
            qhi = pct.get(f"q{hq}", meta.get("band_q60"))
            if isinstance(qlo, (int, float)) and isinstance(qhi, (int, float)) and qhi > qlo:
                lo, hi = float(qlo), float(qhi)
        min_complex = int(os.environ.get("CERES_LEARNED_MIN_BUDGET", "3"))

        if self.mode == "band" and lo <= p <= hi and (hint or {}).get("_llm_call"):
            plan = self._design_llm(question, hint,
                                    _Level("complex", max(budget, min_complex), p))
            if plan is not None:
                plan.reason = f"band:p={p:.3f},llm"
                return plan

        level = "simple" if p >= th else "complex"
        # 可选：按"预算化的路由强度"决定要不要走复杂计划。
        # CERES_ROUTE_FRAC=0.35 表示"只把分数最低的 35% 送去走 2 步"，
        # 用来在"全部 1 步（最快）"和"全部按 p 路由（最准）"之间插值。
        frac = os.environ.get("CERES_ROUTE_FRAC")
        if frac not in (None, ""):
            try:
                q = max(0.0, min(1.0, float(frac)))
                pct = getattr(model, "meta", {}).get("pct") or {}
                k = int(round(q * 100 / 5.0)) * 5
                cut = pct.get(f"q{max(5, min(95, k))}")
                if isinstance(cut, (int, float)):
                    level = "complex" if p < float(cut) else "simple"
            except (TypeError, ValueError):
                pass
        use_budget = budget if level == "simple" else max(budget, min_complex)
        plan = self._design_rule(question, hint, _Level(level, use_budget, p), use_budget)
        plan.reason = f"learned:p={p:.3f},{level}"
        return plan

    # ------------------------------------------------------------------ 规则版
    def _skip_writer(self, task_type) -> bool:
        """要不要跳过 Writer：大模型 + 答案可解析的题型。

        7B 在混合负载上的实测：跳过 Writer 后应用题 82%（正常），
        但代码/选择题都掉到 0%（答案没被整理成可解析格式）。
        """
        if not self._is_big_model():
            return False
        tt = str(task_type or "").lower()
        return tt in ("gsm8k", "qa", "answer_question", "general", "")

    def _plan_from_decision(self, question, hint, difficulty, dec) -> Plan:
        """把 Policy 的 Decision 变成具体 Plan（形状 → 步骤）。"""
        task_type = str((hint or {}).get("task_type") or (hint or {}).get("category") or "")
        q = question or ""
        topic = _topic(q)
        if dec.shape == "chain":
            steps = [
                StepSpec("main-1", "main", "solve",
                         "先求解题干中的问题，只给出最终数字", max_tokens=256,
                         est_tokens=SOLVE_TOKENS),
                StepSpec("main-2", "main", "solve",
                         "用上一步得到的数字完成后续计算", max_tokens=128,
                         est_tokens=SOLVE_TOKENS),
            ]
        elif dec.shape == "prep":
            steps = [
                StepSpec("main-1", "main", "lookup",
                         "先整理题干给出的每个数量与关系", max_tokens=96,
                         est_tokens=LOOKUP_TOKENS),
                StepSpec("main-2", "main", "solve", f"求解：{topic}",
                         max_tokens=256, est_tokens=SOLVE_TOKENS),
            ]
        else:
            tt = task_type.lower()
            max_out = 512 if tt in ("mbpp", "code") else (1024 if tt == "math" else 128)
            steps = [StepSpec("main-1", "main", "solve", "直接作答",
                              max_tokens=max_out, est_tokens=SOLVE_TOKENS)]
        plan = Plan({"main": steps}, difficulty.level, max(dec.budget, len(steps) + 1),
                    dec.reason, task_type)
        plan.skip_writer = dec.skip_writer
        return plan

    def _route_plan(self, question, hint, difficulty, budget):
        """按题型规划工作流。返回 None 表示"该题型不需要特殊规划"，交回默认逻辑。

        规则来自实测：
        - 代码/选择题/数学：1 步最优（多步只增时延，见 §5.13）；
        - 多跳（第二步依赖第一步）：必须 2 步链，实测准确率 11.2% → 27.5%；
        - 应用题：默认 1 步；出现"比较/倍数/先后"且题面较长时走 2 步 prep。
        """
        hint = hint or {}
        if str(hint.get("plan_shape") or "").strip():
            return None                      # 数据集逐题指定时，以指定为准
        tt = str(hint.get("task_type") or hint.get("category") or "").lower()
        q = question or ""

        def one_step(subgoal, max_tokens):
            return Plan({"main": [StepSpec("main-1", "main", "solve", subgoal,
                                           max_tokens=max_tokens,
                                           est_tokens=SOLVE_TOKENS)]},
                        difficulty.level, budget, f"route:{tt or 'unknown'},1step",
                        tt or "general")

        if tt in ("mbpp", "code", "humaneval"):
            return one_step("编写实现", 512)
        if tt == "mmlu":
            return one_step("选择答案", 96)
        if tt == "math":
            return one_step("求解", 1024)
        if tt in ("multihop", "multi-hop"):
            steps = [
                StepSpec("main-1", "main", "solve",
                         "先求解题干中的问题，只给出最终数字", max_tokens=256,
                         est_tokens=SOLVE_TOKENS),
                StepSpec("main-2", "main", "solve",
                         "用上一步得到的数字完成后续计算", max_tokens=128,
                         est_tokens=SOLVE_TOKENS),
            ]
            return Plan({"main": steps}, difficulty.level, max(budget, 3),
                        "route:multihop,chain", "multihop")
        if tt in ("gsm8k", "qa", "answer_question"):
            multi_hop = bool(re.search(
                r"(compare|difference|more than|less than|twice|half|after|before|then)",
                q, re.I)) and len(q) > 160
            if not multi_hop:
                return one_step("直接作答", 128)
            steps = [
                StepSpec("main-1", "main", "lookup",
                         "先整理题干给出的每个数量与关系", max_tokens=96,
                         est_tokens=LOOKUP_TOKENS),
                StepSpec("main-2", "main", "solve", "求解", max_tokens=256,
                         est_tokens=SOLVE_TOKENS),
            ]
            return Plan({"main": steps}, difficulty.level, max(budget, 3),
                        "route:qa,prep", "gsm8k")
        return None

    def _design_rule(self, question, hint, difficulty, budget) -> Plan:
        task_type = str(hint.get("task_type") or hint.get("category") or
                        ("math" if re.search(r"\b(calculate|solve|number|多少|计算)\b",
                                             question or "", re.I) else "history"))
        topic = _topic(question)
        shared_lookup = f"检索并整理题干背景资料：{task_type}"

        # 多跳题必须在"simple 短路"之前路由：这类题即使判为 simple 也必须有第二步
        if (os.environ.get("CERES_ROUTE_BY_TYPE", "0") == "1"
                and str(task_type or "").lower() in ("multihop", "multi-hop")):
            chain = [
                StepSpec("main-1", "main", "solve",
                         "先求解题干中的问题，只给出最终数字", max_tokens=256,
                         est_tokens=SOLVE_TOKENS),
                StepSpec("main-2", "main", "solve",
                         "用上一步得到的数字完成后续计算", max_tokens=128,
                         est_tokens=SOLVE_TOKENS),
            ]
            return Plan({"main": chain}, difficulty.level, max(budget, 3),
                        "route:multihop,chain", task_type)

        # 预算里要先给 Writer 留 1 次调用
        usable = max(1, budget - 1)
        n_branch = _hint_branch_count(hint, question)

        # 显式指定形状时（数据集逐题指定），不受"难度=simple"的短路影响
        forced_shape = str((hint or {}).get("plan_shape") or "").lower()
        if forced_shape in ("prep", "deep", "verify"):
            difficulty = _Level("complex", difficulty.budget, difficulty.score)

        if difficulty.level == "simple":
            steps = [StepSpec("main-1", "main", "solve", "直接作答",
                              max_tokens=128, est_tokens=SOLVE_TOKENS)]
            return Plan({"main": steps}, "simple", budget, "rule:simple", task_type)

        # 可选形状：solve → verify。给 ③ 的"读中间输出"一个真的能判断的中间步
        # （solve 输出里有没有可解析的答案），而不是靠"空/犹豫词"这种抓不到的信号。
        # 默认形状：由 CERES_PLAN_SHAPE 决定（不设则 lookup → analyze）。
        # 多步方案在 2 秒 SLO 下不划算，所以默认配置里问答一律 1 步；需要实验时才切形状。
        big = self._is_big_model()
        plan_mode = os.environ.get("CERES_PLAN_MODE", "").lower()
        default_shape = os.environ.get("CERES_PLAN_SHAPE", "")

        shape = str((hint or {}).get("plan_shape") or default_shape).lower()
        if shape == "verify":
            steps = [
                StepSpec("main-1", "main", "solve", f"求解：{topic}",
                         max_tokens=512, est_tokens=SOLVE_TOKENS),
                StepSpec("main-2", "main", "verify", f"核对答案：{topic}",
                         max_tokens=128, est_tokens=ANALYZE_TOKENS),
            ]
            return Plan({"main": steps[:max(1, usable)]}, difficulty.level, budget,
                        f"rule:{difficulty.level},shape=verify", task_type)

        # "先备料再作答"：lookup → solve。
        # 注意与默认（lookup → analyze）的区别：默认形状里**没有 solve 步**，
        # 最终答案完全由 Writer 从"分析笔记"里现编——这是 2 步掉点的真正原因。
        # 多跳链：先解第一问，再带着结果解第二问（第二步的 prompt 会带上第一步的笔记）
        if shape == "chain":
            steps = [
                StepSpec("main-1", "main", "solve",
                         "先求解题干中的问题，只给出最终数字", max_tokens=256,
                         est_tokens=SOLVE_TOKENS),
                StepSpec("main-2", "main", "solve",
                         "用上一步得到的数字完成后续计算", max_tokens=128,
                         est_tokens=SOLVE_TOKENS),
            ]
            return Plan({"main": steps[:max(2, usable)]}, difficulty.level,
                        max(budget, 3), f"rule:{difficulty.level},shape=chain", task_type)

        if shape == "prep":
            steps = [
                StepSpec("main-1", "main", "lookup", shared_lookup,
                         max_tokens=96, est_tokens=LOOKUP_TOKENS),
                StepSpec("main-2", "main", "solve", f"求解：{topic}",
                         max_tokens=512, est_tokens=SOLVE_TOKENS),
            ]
            return Plan({"main": steps[:max(2, usable)]}, difficulty.level,
                        max(budget, 3), f"rule:{difficulty.level},shape=prep", task_type)

        # 深链路形状：lookup → analyze → solve → verify（4 步）。
        # 用途：DyFlow 的"读中间输出"只有在 ≥4 步时才真的有意义——
        # 前两步是资料，第三步必须产出答案，第四步核对；Replanner 在第三步之后判断。
        if shape == "deep":
            depth = max(4, int(os.environ.get("CERES_DEEP_STEPS", "4")))
            base = [
                StepSpec("main-1", "main", "lookup", shared_lookup,
                         max_tokens=96, est_tokens=LOOKUP_TOKENS),
                StepSpec("main-2", "main", "analyze", f"综合分析：{topic}",
                         max_tokens=160, est_tokens=ANALYZE_TOKENS),
                StepSpec("main-3", "main", "solve", f"求解：{topic}",
                         max_tokens=512, est_tokens=SOLVE_TOKENS),
                StepSpec("main-4", "main", "verify", f"核对答案：{topic}",
                         max_tokens=128, est_tokens=ANALYZE_TOKENS),
            ]
            while len(base) < depth:
                k = len(base) + 1
                base.append(StepSpec(f"main-{k}", "main", "analyze",
                                     f"补充分析{k}：{topic}",
                                     max_tokens=160, est_tokens=ANALYZE_TOKENS))
            return Plan({"main": base[:max(4, usable)]}, difficulty.level,
                        max(budget, depth + 1), f"rule:{difficulty.level},shape=deep", task_type)

        # 复杂题：分支数受预算约束（每分支至少 2 步：lookup + analyze）
        max_by_budget = max(1, usable // 2)
        n_branch = max(1, min(n_branch, MAX_BRANCHES, max_by_budget))

        branches = {}
        if n_branch == 1:
            steps = [
                StepSpec("main-1", "main", "lookup", shared_lookup,
                         max_tokens=96, est_tokens=LOOKUP_TOKENS),
                StepSpec("main-2", "main", "analyze", f"综合分析：{topic}",
                         max_tokens=160, est_tokens=ANALYZE_TOKENS),
            ]
            branches["main"] = steps[:usable]
        else:
            facets = ["第一个方面", "第二个方面", "第三个方面"]
            for i in range(n_branch):
                bid = f"B{i + 1}"
                steps = [
                    # ⚠️ 关键：姐妹分支的 lookup **共用同一个 subgoal**
                    #    这样 ③ 的 L1 记忆键才会相同 -> 才有分支间命中可测。
                    StepSpec(f"{bid}-1", bid, "lookup", shared_lookup,
                             max_tokens=96, est_tokens=LOOKUP_TOKENS),
                    StepSpec(f"{bid}-2", bid, "analyze",
                             f"分析要点（{facets[i]}）：{topic}",
                             max_tokens=160, est_tokens=ANALYZE_TOKENS),
                ]
                branches[bid] = steps[:2]

        total = sum(len(v) for v in branches.values())
        # 可选：把复杂计划拉长到 CERES_RULE_DEPTH 步（默认 2）。
        # 用途：给 Replanner 的"读中间输出"（③）留出可观测的中间步。
        target_depth = max(1, int(os.environ.get("CERES_RULE_DEPTH", "2")))
        for bid, steps in branches.items():
            while len(steps) < target_depth and total < usable:
                k = len(steps) + 1
                steps.append(StepSpec(f"{bid}-{k}", bid, "analyze",
                                      f"复核与补算{k}：{topic}",
                                      max_tokens=160, est_tokens=ANALYZE_TOKENS))
                total += 1
        # 预算硬约束：先砍步数，再砍分支，最后截断
        while total > usable and any(len(v) > 1 for v in branches.values()):
            for v in branches.values():
                if len(v) > 1 and total > usable:
                    v.pop()
                    total -= 1
        while total > usable and len(branches) > 1:
            _, dropped = branches.popitem()
            total -= len(dropped)
        if total > usable:
            for k in list(branches.keys()):
                branches[k] = branches[k][:usable]
            total = sum(len(v) for v in branches.values())

        # 阶段子图：分支多于 1 时，追加一个"汇合"分支，依赖前面所有分支
        deps = {}
        if (os.environ.get("CERES_DAG_MERGE", "0") == "1"
                and len(branches) > 1 and total + 1 <= usable):
            merge_id = "M"
            branches[merge_id] = [
                StepSpec(f"{merge_id}-1", merge_id, "analyze",
                         f"综合各分支的要点，给出统一结论：{topic}",
                         max_tokens=192, est_tokens=ANALYZE_TOKENS),
            ]
            deps[merge_id] = [b for b in branches if b != merge_id]
            total += 1

        reason = (f"rule:{difficulty.level}, branches={len(branches)}, "
                  f"usable={usable}, dag={bool(deps)}")
        return Plan(branches, difficulty.level, budget, reason, task_type, deps=deps)

    # ------------------------------------------------------------------ LLM 版（可选）
    def _design_llm(self, question, hint, difficulty):
        """返回 None 表示"没有可用 LLM / 解析失败"，由调用方回退规则版。

        LLM 版由 agent 侧注入 `llm_call`（见 repro/struct_app/agents_struct.py），
        这样 Designer 本身不依赖任何 HTTP 细节，单测里可以注入假函数。
        """
        llm_call = (hint or {}).get("_llm_call")
        if llm_call is None:
            return None
        # 规划器只给"不确定带"用，因此必须限制它别把计划撑大（默认最多 2 分支 × 2 步）
        planner_branches = int(os.environ.get(
            "CERES_PLANNER_MAX_BRANCHES", str(min(2, MAX_BRANCHES))))
        prompt = (
            "You are a workflow planner. Split the user question into at most "
            f"{planner_branches} parallel branches, each with 1-2 steps. "
            "Return ONLY JSON: {\"branches\": [{\"branch_id\":\"B1\","
            "\"steps\":[{\"step_type\":\"lookup|analyze|solve\",\"subgoal\":\"...\"}]}]}\n"
            f"Question: {question}\nJSON:"
        )
        try:
            raw = llm_call(prompt, 320) or ""
            start, end = raw.find("{"), raw.rfind("}")
            data = json.loads(raw[start:end + 1])
            branches = {}
            for item in data.get("branches", [])[:planner_branches]:
                bid = str(item.get("branch_id") or f"B{len(branches) + 1}")
                steps = []
                for j, st in enumerate((item.get("steps") or [])[:2]):
                    stype = str(st.get("step_type", "analyze"))
                    if stype not in ("lookup", "analyze", "solve", "retrieve", "verify"):
                        stype = "analyze"
                    steps.append(StepSpec(f"{bid}-{j + 1}", bid, stype,
                                          str(st.get("subgoal", ""))[:120],
                                          max_tokens=160,
                                          est_tokens=ANALYZE_TOKENS if stype != "lookup" else LOOKUP_TOKENS))
                if steps:
                    branches[bid] = steps
            if not branches:
                return None
            # 保留预算约束
            usable = max(1, difficulty.budget - 1)
            total = sum(len(v) for v in branches.values())
            while total > usable and any(len(v) > 1 for v in branches.values()):
                for v in branches.values():
                    if len(v) > 1 and total > usable:
                        v.pop()
                        total -= 1
            return Plan(branches, difficulty.level, difficulty.budget, "llm", "")
        except Exception:
            return None


# ---------------------------------------------------------------------- _struct 组合
def struct_with_plan(ctx, plan) -> dict:
    data = ctx.to_dict()
    data["plan"] = plan.to_dict()
    return data


def plan_from_struct(raw: dict):
    if not raw:
        return None
    return Plan.from_dict(raw.get("plan"))


def hint_from_input(input_data: dict) -> dict:
    """从请求数据里取负载生成器给的旋钮提示（不是结构信号本身）。

    Ceres 的 dataset 返回的是 `{"question": [text]}` 这种"每个字段一个 list"的格式
    （为了支持 batch_size），所以这里要拆掉单元素 list。
    """
    data = input_data or {}
    out = {}
    for key in ("difficulty", "branch_hint", "dup_group", "task_type", "category",
                "plan_shape", "slo"):
        if key not in data:
            continue
        value = data[key]
        if isinstance(value, (list, tuple)):
            value = value[0] if value else None
        if value not in (None, ""):
            out[key] = value
    return out


def topic_key(question: str) -> str:
    """把题目归一化成"主题键"：给 L2 跨请求复用提供稳定的语义键。"""
    return normalize_text(question)[:120]
