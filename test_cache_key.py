import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
"""M1 单元测试：验证结构化缓存键的三种行为。"""
import sys

sys.path.insert(0, f"{_BASE}/Kairos")

from serving.cache_key import make_key  # noqa: E402

Q = "Natalia sold clips to 48 of her friends in April."
Q_variant_ws = "  Natalia   sold clips to 48 of her friends   in April.  "
Q_other = "Weng earns $12 an hour for babysitting."
Q_choice_a = "Which is correct? A. x B. y"
Q_choice_b = "Which is correct? A. y B. x"

fails = []


def check(name, cond):
    print(f"{'PASS' if cond else 'FAIL'}  {name}")
    if not cond:
        fails.append(name)


# ① 同题、不同空白/大小写/人格 → 必须命中
k1 = make_key("struct", question=Q, expert="math", fmt="numeric", kind="solve", step_id="s1",
              dep_answers=["", ""])
k2 = make_key("struct", question=Q_variant_ws.upper(), expert="math", fmt="numeric",
              kind="solve", step_id="s1", dep_answers=["", ""])
check("① 同题不同空白/大小写 命中", k1 == k2)

# ② 不同题 → 不得命中
k3 = make_key("struct", question=Q_other, expert="math", fmt="numeric", kind="solve",
              step_id="s1", dep_answers=["", ""])
check("② 不同题不命中", k1 != k3)

# ③ 同题但选项顺序不同 → 不得命中（L2 要求键包含选项/格式上下文）
ka = make_key("struct", question=Q_choice_a, expert="general", fmt="choice", kind="solve",
              step_id="s1", dep_answers=["", ""])
kb = make_key("struct", question=Q_choice_b, expert="general", fmt="choice", kind="solve",
              step_id="s1", dep_answers=["", ""])
check("③ 同题不同选项顺序不命中", ka != kb)

# ④ 换专家 → 不得命中（答案可能不同）
k4 = make_key("struct", question=Q, expert="medicine", fmt="numeric", kind="solve",
              step_id="s1", dep_answers=["", ""])
check("④ 换专家不命中", k1 != k4)

# ⑤ 上游中间答案一致、但推理文本不同 → 应当命中（这是 L2 的收益点）
k5 = make_key("struct", question=Q, expert="math", fmt="numeric", kind="solve", step_id="s1",
              dep_answers=["#### 72", "The answer is 72."])
k6 = make_key("struct", question=Q, expert="math", fmt="numeric", kind="solve", step_id="s1",
              dep_answers=["72", "72"])
check("⑤ 中间答案一致即命中", k5 == k6)

# ⑥ 默认模式完全保持旧行为
check("⑥ 默认 prompt 模式不变",
      make_key("prompt", prompt="abc") == "abc" and
      make_key("prompt", prompt="  abc  ") == "  abc  ")

print("\n结果:", "全部通过" if not fails else f"{len(fails)} 项失败: {fails}")
sys.exit(1 if fails else 0)
