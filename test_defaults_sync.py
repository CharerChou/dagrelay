import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
import io
import os
import re

BASE = f"{_BASE}"

# 键 = 脚本路径（相对 BASE），值 = 允许的差异集合
ALLOWED = {
    "run_all_final.sh": {
        # CERES_AGING_MODE：R55 加的**命名消融开关**（默认 "load" = 老化随负载上升）。
        # 只有 E4 的 old 臂显式设成 "old" 以复现旧行为，属于允许列表。
        "CERES_AGING_MODE",
        # CERES_LAS_EXIT：P1 的 EXIT 动作（默认 1=开）。E7 的 off 臂显式设 0 作消融。
        "CERES_LAS_EXIT", "CERES_LAS_THETA",
        # CERES_STEP_KEY：P3 的结构键复用（默认 1）。E8 的 *_off 臂显式设 0 作消融。
            "CERES_LAS_PFXW",
    "CERES_LAS_PFX_ALPHA",
    "CERES_SHARED_PREAMBLE",
    "CERES_STEP_KEY",
        # CERES_LTS_MIN_SEEN：RecMem 式复发准入（默认 1）。E10 的 b_seen2 臂显式设 2。
        # 实测无收益（+4.3% 延迟、acc 不变），保留为工厂开关，不进主路径。
        "CERES_LTS_MIN_SEEN",
        # CERES_WF_SKEY：运行时产键（E14 验证等价于离线键）。E14 的 skey1 臂显式设 1。
        "CERES_WF_SKEY",
        # CERES_PREFIX_AFF：前缀亲和派发（默认 0，显式开启）。E18 的 on 臂设 1。
        "CERES_PREFIX_AFF",
        # CERES_DISPATCH_SCORE：派发打分维度（count/work/workrate，默认 count）。
        # E20 三臂显式设置，用于比较"按条数"与"按工作量/容量/速率"。
        "CERES_DISPATCH_SCORE",
        # CERES_PRIO_SCORE：R56 加的命名消融（默认 "float" = 连续排序键）。
        # 只有 E5 的 bucket 臂设成 "bucket" 以复现 9 档旧行为。
        "CERES_PRIO_SCORE",
        "CERES_DM_CHEAP", "CERES_DM_LAT", "CERES_DM_PREDICT",
        "CERES_LTS_MAX_ENTRIES", "CERES_PLAN_CACHE", "CERES_PREFER_FAST",
        "CERES_PRIO_MODE", "CERES_PRIO_WORKLOAD", "CERES_SCHED",
        "CERES_SIG_MODE", "CERES_TRANSPORT", "CERES_WF_CACHE",
        "CERES_WF_PLAN_INJECT", "CERES_WF_PLAN_MODE",
    },
    "Kairos/serving/run_trace.sh": set(),
    "Kairos/serving/run_trace_reuse.sh": set(),
}

# 默认值来源（含 run_trace.sh 自己的 ${VAR:-default}）
SRC = ["Kairos/serving/frontend.py", "../dispatch/balancer.py",
       "Kairos/framework/v2/scheduler.py", "Kairos/serving/run_trace.sh"]

defaults = {}
for fp in SRC:
    p = os.path.join(BASE, fp)
    try:
        s = io.open(p, encoding="utf-8", errors="replace").read()
    except Exception:
        continue
    for m in re.finditer(r'(CERES_[A-Z0-9_]+)",\s*"([^"]*)"', s):
        defaults.setdefault(m.group(1), m.group(2))
    for m in re.finditer(r'export\s+(CERES_[A-Z0-9_]+)="\$\{[^:}]+:-([^}]*)\}"', s):
        defaults.setdefault(m.group(1), m.group(2))

print("=" * 78)
print("正式实验脚本 × 默认值 一致性")
print("=" * 78)
print()

FAIL = 0
for rel, allowed in ALLOWED.items():
    p = os.path.join(BASE, rel)
    if not os.path.exists(p):
        print(f"  [skip] {rel} 不存在")
        continue
    lines = io.open(p, encoding="utf-8", errors="replace").read().splitlines()
    found = set()
    for ln in lines:
        st = ln.strip()
        if st.startswith("#"):
            continue
        code = ln.split("  #")[0]
        for m in re.finditer(
                r'(CERES_[A-Z0-9_]+)=("([^"]*)"|\'([^\']*)\'|([^\s"\'\\;)]+))', code):
            k = m.group(1)
            v = m.group(3) if m.group(3) is not None else (
                m.group(4) if m.group(4) is not None else m.group(5))
            if v is None or "$" in (v or ""):
                continue
            found.add((k, v))

    diffs = [(k, v, defaults.get(k)) for k, v in sorted(found)
             if k in defaults and v != defaults[k]]
    unexpected = [(k, v, d) for k, v, d in diffs if k not in allowed]

    short = os.path.basename(rel)
    if unexpected:
        print(f"  [FAIL] {short}: {len(unexpected)} 处意外差异")
        for k, v, d in unexpected:
            print(f"         {k}={v}（默认 {d}）")
        FAIL += 1
    else:
        print(f"  [ok ] {short}: {len(diffs)} 处差异，全部在允许列表内")

print()
if FAIL == 0:
    print("全部通过")
    raise SystemExit(0)
print(f"{FAIL} 个脚本有意外差异")
raise SystemExit(1)