# -*- coding: utf-8 -*-
"""论文 Kairos 的 QA 工作流（动态分支）：Router -> Math | History -> Frontend。

依据论文 §2.1.1：QA 应用由 Router（判类）、Humanities、Math 三类 agent 组成，
Router 先给出短回答决定走哪条分支，专家 agent 作答后回到前端。
各 agent 的 max_tokens 按其角色输出长度设置（论文 Fig.3/Fig.5：Router 极短、
Math 短、History 中等），避免所有 agent 都顶满 1024 造成与论文不同的负载量级。
"""
import os as _os

import framework.agent.base_agent_v2 as _bav2
from framework.agent import BaseAgentV2

ROUTER_PROMPT = """You are a router. Classify the question into exactly one category:
- math: arithmetic, algebra, geometry, counting, word problems that need calculation
- humanities: history, social studies, literature, geography, general knowledge

Question: {q}

Reply with exactly one word, either math or humanities.
Category:"""

HISTORY_PROMPT = """You are a history expert. Answer the question using historical knowledge.
Be accurate and concise: at most three sentences. Do not restate the question.

Question: {q}

Answer:"""

MATH_PROMPT = """You are a math expert. Solve the problem step by step.
Keep each step to one short line. Do not restate the question.

Question: {q}

Solution:"""


class Router(BaseAgentV2):
    MAX_TOKENS = 8

    def __init__(self, agent_name, *args, **kwargs):
        super().__init__(agent_name, *args, **kwargs)
        _bav2.default_max_tokens = self.MAX_TOKENS

    def _run_impl(self, input_data, llm_url, metadata):
        q = input_data.get("question") or input_data.get("input") or ""
        out = (self.generate(ROUTER_PROMPT.format(q=q), llm_url, metadata) or "").strip()
        low = out.lower()
        if "math" in low:
            target = "MathAgent"
        elif "human" in low or "history" in low:
            target = "HistoryAgent"
        else:
            target = "HistoryAgent"
        return {"question": q, "route": low[:32], "result": out}, target


class HistoryAgent(BaseAgentV2):
    # 上限可用环境变量覆盖，便于把两套系统的输出长度锁到同一个值再比时延
    MAX_TOKENS = int(_os.environ.get("CERES_HISTORY_MAX_TOKENS", "160"))

    def __init__(self, agent_name, *args, **kwargs):
        super().__init__(agent_name, *args, **kwargs)
        _bav2.default_max_tokens = self.MAX_TOKENS

    def _run_impl(self, input_data, llm_url, metadata):
        q = input_data.get("question") or input_data.get("input") or ""
        out = self.generate(HISTORY_PROMPT.format(q=q), llm_url, metadata) or ""
        return {"question": q, "result": out}, "Frontend"


class MathAgent(BaseAgentV2):
    MAX_TOKENS = int(_os.environ.get("CERES_MATH_MAX_TOKENS", "256"))

    def __init__(self, agent_name, *args, **kwargs):
        super().__init__(agent_name, *args, **kwargs)
        _bav2.default_max_tokens = self.MAX_TOKENS

    def _run_impl(self, input_data, llm_url, metadata):
        q = input_data.get("question") or input_data.get("input") or ""
        out = self.generate(MATH_PROMPT.format(q=q), llm_url, metadata) or ""
        return {"question": q, "result": out}, "Frontend"
