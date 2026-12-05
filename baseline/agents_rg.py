# -*- coding: utf-8 -*-
"""论文 Kairos 的 RG 工作流（顺序执行）：Researcher -> Writer -> Frontend。

依据论文 §2.1.2：给一个研究主题，research agent 先产出素材，writer agent 再写最终报告。
评测数据集是 TruthfulQA (TQ)。
"""
import framework.agent.base_agent_v2 as _bav2
from framework.agent import BaseAgentV2

RESEARCH_PROMPT = """You are a research assistant. Gather factual material for the topic below.
List 3-5 short bullet points with concrete facts. Do not write prose paragraphs.

Topic: {q}

Materials:"""

WRITE_PROMPT = """You are a writer. Using the materials below, write a short factual report
answering the topic. At most four sentences. Do not invent facts that are absent from the materials.

Topic: {q}

Materials:
{materials}

Report:"""


class Researcher(BaseAgentV2):
    MAX_TOKENS = 200

    def __init__(self, agent_name, *args, **kwargs):
        super().__init__(agent_name, *args, **kwargs)
        _bav2.default_max_tokens = self.MAX_TOKENS

    def _run_impl(self, input_data, llm_url, metadata):
        q = input_data.get("question") or input_data.get("input") or ""
        materials = self.generate(RESEARCH_PROMPT.format(q=q), llm_url, metadata) or ""
        return {"question": q, "materials": materials}, "Writer"


class Writer(BaseAgentV2):
    MAX_TOKENS = 256

    def __init__(self, agent_name, *args, **kwargs):
        super().__init__(agent_name, *args, **kwargs)
        _bav2.default_max_tokens = self.MAX_TOKENS

    def _run_impl(self, input_data, llm_url, metadata):
        q = input_data.get("question") or input_data.get("input") or ""
        materials = input_data.get("materials", "")
        out = self.generate(WRITE_PROMPT.format(q=q, materials=materials),
                            llm_url, metadata) or ""
        return {"question": q, "result": out}, "Frontend"
