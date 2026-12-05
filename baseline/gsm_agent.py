# -*- coding: utf-8 -*-
"""单 agent：拿题 → 调 vLLM → 返回 Frontend。"""
from framework.agent import BaseAgentV2

PROMPT = """You are an expert problem solver. Think step by step.

Question:
{input}

End with a line: Final answer: 42 (replace 42 with the real number)
"""


class GsmAgent(BaseAgentV2):
    def __init__(self, agent_name, *args, **kwargs):
        super().__init__(agent_name, *args, **kwargs)

    def _run_impl(self, input_data, llm_url, metadata):
        user_input = input_data.get("input") or input_data.get("question") or ""
        prompt = PROMPT.format(input=user_input)
        result = self.generate(prompt, llm_url, metadata)
        return {"result": result}, "Frontend"
