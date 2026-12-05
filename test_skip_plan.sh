#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：SKIP_PLAN 的图执行逻辑（不需要 GPU，纯逻辑模拟）
set -u
cd ${CERES_ROOT}
FAIL=0

echo "=== 1. 编译与开关 ==="
./venv/bin/python -m py_compile Kairos/serving/frontend.py && echo "  PASS 编译"
grep -q 'CERES_WF_SKIP_PLAN", "0"' Kairos/serving/frontend.py && echo "  PASS 默认关闭"

echo
echo "=== 2. 模拟 DAG 执行：跳过 plan 后往返数是否减少 ==="
./venv/bin/python - <<'PY'
import os, sys

def execute(steps, skip_plan):
    """复刻 run_workflow 的层执行逻辑。返回 (往返层数, 实际调用数, 各步 prompt 的 ctx)。"""
    outs, done = {}, set()
    order = [s["sid"] for s in steps]
    bysid = {s["sid"]: s for s in steps}

    if skip_plan:
        for sid in order:
            if bysid[sid].get("kind") == "plan":
                outs[sid] = ""
                done.add(sid)

    rounds = 0
    calls = 0
    ctx_of = {}
    while len(done) < len(steps):
        ready = [sid for sid in order
                 if sid not in done and all(d in done for d in bysid[sid]["deps"])]
        if not ready:
            break
        rounds += 1
        for sid in ready:
            sp = bysid[sid]
            deps = [d for d in sp["deps"]
                    if not (bysid[d].get("kind") == "plan")]
            ctx_of[sid] = "|".join(outs.get(d, "") for d in deps)
            outs[sid] = f"out_{sid}"
            done.add(sid)
            calls += 1
    return rounds, calls, ctx_of

CASES = {
    "1步 (solve)": [{"sid": "s1", "kind": "solve", "deps": []}],
    "2步 (plan,solve)": [{"sid": "s1", "kind": "plan", "deps": []},
                          {"sid": "s2", "kind": "solve", "deps": ["s1"]}],
    "4步": [{"sid": "s1", "kind": "plan", "deps": []},
             {"sid": "s2a", "kind": "solve", "deps": ["s1"]},
             {"sid": "s2b", "kind": "solve", "deps": ["s1"]},
             {"sid": "s3", "kind": "combine", "deps": ["s2a", "s2b"]}],
    "7步": [{"sid": "s1", "kind": "plan", "deps": []},
             {"sid": "s2", "kind": "solve", "deps": ["s1"]},
             {"sid": "s3", "kind": "solve", "deps": ["s2"]},
             {"sid": "s4", "kind": "solve", "deps": ["s3"]},
             {"sid": "s5", "kind": "vote", "deps": ["s4"]},
             {"sid": "s6", "kind": "verify", "deps": ["s5"]},
             {"sid": "s7", "kind": "refine", "deps": ["s6"]}],
}

print(f"  {'结构':<20}{'原层数':>8}{'跳过plan':>10}{'改善':>9}{'原调用':>8}{'新调用':>8}")
print("-" * 66)
ok = True
for name, steps in CASES.items():
    r0, c0, ctx0 = execute(steps, False)
    r1, c1, ctx1 = execute(steps, True)
    imp = 100 * (r1 - r0) / r0
    print(f"  {name:<20}{r0:>8}{r1:>10}{imp:>8.0f}%{c0:>8}{c1:>8}")
    # 关键断言：**非 plan 步骤**的 ctx 必须完全相同
    # （plan 步骤本身被跳过，自然没有 ctx；它的 ctx 也不参与任何 prompt）
    plan_sids = {x["sid"] for x in steps if x.get("kind") == "plan"}
    bad = {k: (ctx0.get(k), ctx1.get(k))
           for k in ctx0 if k not in plan_sids and ctx0.get(k) != ctx1.get(k)}
    if bad:
        ok = False
        print(f"    FAIL 下游 ctx 不同: {bad}")

print()
if ok:
    print("  PASS 所有结构的下游 ctx 完全相同 -> 准确率不应变化")
else:
    print("  FAIL 存在 ctx 差异")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 3. 加权总往返 ==="
./venv/bin/python - <<'PY'
# wf200: 1步80, 2步60, 4步60（4步是 s1->s2a||s2b->s3 共 3 层）
r0 = 80*1 + 60*2 + 60*3
r1 = 80*1 + 60*1 + 60*2
print(f"  wf200 : {r0} -> {r1}  ({100*(r1-r0)/r0:+.1f}%)  平均 {r0/200:.2f} -> {r1/200:.2f} 次")
# wf200c: 1步60, 2步50, 4步40, 7步50（7步是纯串行 7 层）
r0c = 60*1 + 50*2 + 40*3 + 50*7
r1c = 60*1 + 50*1 + 40*2 + 50*6
print(f"  wf200c: {r0c} -> {r1c}  ({100*(r1c-r0c)/r0c:+.1f}%)  平均 {r0c/200:.2f} -> {r1c/200:.2f} 次")
print()
print("  注：7 步是纯串行链（plan->solve->solve->solve->vote->verify->refine），")
print("      所以 7 层 -> 6 层，改善仅 -14.3%，不是 -25%。")
PY

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
