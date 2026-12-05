# -*- coding: utf-8 -*-
"""论文 Kairos 的 CG 工作流（动态反馈）：PM -> Architect -> PMgr -> Engineer -> QA -> (Engineer 回炉)。

依据论文 §2.1.2：产品经理、架构师、项目经理、工程师、QA 五角色协作；
代码评审不通过则回退给工程师重写，形成动态迭代反馈回路。

与论文的差异（明确记录）：论文用真实沙箱执行 HumanEval 单测来判定成败，
这里为了共享集群安全**不执行模型生成的代码**，改由 QA agent 做静态评审
（LLM 判断代码是否满足任务并给出 PASS/FAIL）。反馈回路的拓扑与论文一致。
"""
import framework.agent.base_agent_v2 as _bav2
from framework.agent import BaseAgentV2

PM_PROMPT = """You are a product manager. Turn the programming task below into a short spec:
inputs, outputs, and the edge cases that must be handled. At most five short lines.

Task: {q}

Spec:"""

ARCH_PROMPT = """You are a software architect. Given the spec, describe the function signature
and a step-by-step algorithm. At most six short lines.

Spec:
{spec}

Design:"""

PMGR_PROMPT = """You are a project manager. Break the design into an ordered checklist for the
engineer. At most five short lines.

Design:
{design}

Plan:"""

ENGINEER_PROMPT = """You are a Python engineer. Write the complete solution for the task below.
Output only Python code inside one code block. Define the required function.

Task: {q}

Spec:
{spec}

Design:
{design}

Plan:
{plan}
{feedback}
Code:"""

QA_PROMPT = """You are a QA engineer. Review the code against the task.
Reply on the first line with exactly PASS or FAIL. Then give one short reason if FAIL.

Task: {q}

Code:
{code}

Verdict:"""


class ProductManager(BaseAgentV2):
    MAX_TOKENS = 120

    def __init__(self, agent_name, *args, **kwargs):
        super().__init__(agent_name, *args, **kwargs)
        _bav2.default_max_tokens = self.MAX_TOKENS

    def _run_impl(self, input_data, llm_url, metadata):
        q = input_data.get("question") or input_data.get("input") or ""
        spec = self.generate(PM_PROMPT.format(q=q), llm_url, metadata) or ""
        return {"question": q, "spec": spec}, "Architect"


class Architect(BaseAgentV2):
    MAX_TOKENS = 150

    def __init__(self, agent_name, *args, **kwargs):
        super().__init__(agent_name, *args, **kwargs)
        _bav2.default_max_tokens = self.MAX_TOKENS

    def _run_impl(self, input_data, llm_url, metadata):
        q = input_data.get("question") or ""
        design = self.generate(ARCH_PROMPT.format(spec=input_data.get("spec", "")),
                               llm_url, metadata) or ""
        return {"question": q, "spec": input_data.get("spec", ""), "design": design}, "ProjectManager"


class ProjectManager(BaseAgentV2):
    MAX_TOKENS = 120

    def __init__(self, agent_name, *args, **kwargs):
        super().__init__(agent_name, *args, **kwargs)
        _bav2.default_max_tokens = self.MAX_TOKENS

    def _run_impl(self, input_data, llm_url, metadata):
        q = input_data.get("question") or ""
        plan = self.generate(PMGR_PROMPT.format(design=input_data.get("design", "")),
                             llm_url, metadata) or ""
        out = dict(input_data)
        out["plan"] = plan
        return out, "Engineer"


class Engineer(BaseAgentV2):
    MAX_TOKENS = 320

    def __init__(self, agent_name, *args, **kwargs):
        super().__init__(agent_name, *args, **kwargs)
        _bav2.default_max_tokens = self.MAX_TOKENS

    def _run_impl(self, input_data, llm_url, metadata):
        q = input_data.get("question") or ""
        fb = input_data.get("feedback") or ""
        feedback = f"\nThe previous attempt failed review: {fb}\nFix it.\n" if fb else "\n"
        code = self.generate(
            ENGINEER_PROMPT.format(q=q, spec=input_data.get("spec", ""),
                                   design=input_data.get("design", ""),
                                   plan=input_data.get("plan", ""), feedback=feedback),
            llm_url, metadata) or ""
        out = dict(input_data)
        out["code"] = code
        out["attempt"] = int(input_data.get("attempt") or 0) + 1
        out.pop("feedback", None)
        return out, "QAEngineer"


def _static_review(code, question):
    """可执行性检查：代码能不能 parse、题目要求的函数有没有定义。

    论文用真实沙箱跑单测；共享集群上不执行生成的代码，这里退一步只做静态检查。
    它能把"根本没写出函数""语法就错了"这类失败抓出来，让反馈回路真的会触发。
    """
    import ast
    import re

    m = re.search(r"```(?:python)?\s*(.*?)```", code, re.S)
    body = m.group(1) if m else code
    try:
        tree = ast.parse(body)
    except SyntaxError as e:
        return False, f"code does not parse: {e.msg} (line {e.lineno})"
    defined = {n.name for n in ast.walk(tree)
               if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef))}
    wanted = re.findall(r"def\s+([A-Za-z_]\w*)\s*\(", question)
    for w in wanted:
        if w not in defined:
            return False, f"required function '{w}' is not defined"
    return True, ""


class QAEngineer(BaseAgentV2):
    MAX_TOKENS = 64

    def __init__(self, agent_name, *args, **kwargs):
        super().__init__(agent_name, *args, **kwargs)
        _bav2.default_max_tokens = self.MAX_TOKENS

    def _run_impl(self, input_data, llm_url, metadata):
        q = input_data.get("question") or ""
        code = input_data.get("code", "")
        verdict = self.generate(QA_PROMPT.format(q=q, code=code), llm_url, metadata) or ""
        first = (verdict.strip().splitlines() or [""])[0].upper()

        ok, why = _static_review(code, q)
        attempt = int(input_data.get("attempt") or 1)
        passed = ok and "PASS" in first
        if passed or attempt >= 2:
            return {"question": q, "code": code,
                    "verdict": ("PASS" if passed else f"FAIL: {why or verdict[:120]}")}, "Frontend"
        out = dict(input_data)
        out["feedback"] = why or verdict[-300:]
        return out, "Engineer"
