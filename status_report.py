
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""总状态报告：六个实验的"目标线 vs 实测"一屏看完。

用法：python status_report.py
"""
import glob
import json
import os
import re
import statistics

BASE = f"{_BASE}"
E2E = os.path.join(BASE, "e2e")


def jload(p, default=None):
    try:
        return json.load(open(p, encoding="utf-8"))
    except Exception:
        return default


def summaries(prefix, reps=3):
    """读 e2e/<prefix>_r*_<rep> 的 summary，返回 {rep: metrics}。"""
    out = {}
    for d in glob.glob(os.path.join(E2E, prefix + "*")):
        sp = os.path.join(d, "summary.txt")
        if not os.path.exists(sp):
            continue
        txt = open(sp, encoding="utf-8").read()
        m = re.search(r"mean=([\d.]+)s p50=([\d.]+)s p90=([\d.]+)s p99=([\d.]+)s", txt)
        if m:
            out[os.path.basename(d)] = tuple(float(x) for x in m.groups())
    return out


def med(vals):
    return statistics.median(vals) if vals else None


def line(title, target, measured, ok=None):
    tgt = f"{target}" if target is not None else "—"
    mea = f"{measured}" if measured is not None else "待测"
    flag = "" if ok is None else ("  ✅" if ok else "  ❌")
    print(f"  {title:<30}{mea:<16}目标 {tgt}{flag}")


print("=" * 78)
print("Kairos Evaluation 对照总表")
print("=" * 78)

# ---------- C ----------
C = jload(os.path.join(BASE, "results_C.json"), {})
print("\n【C】优先级排序准确率（不需要 GPU）")
if C:
    for k, label in (("on_fcfs_run", "FCFS 运行数据"), ("on_srpt_run", "SRPT 运行数据")):
        d = C.get(k, {})
        print(f"  {label}: 我们 {d.get('ours_struct')}% | AYO {d.get('ayo')}% | "
              f"FCFS {d.get('fcfs')}% | ORACLE {d.get('oracle')}%")
    print(f"  目标线：Kairos {C['kairos_paper']['kairos']}% / AYO {C['kairos_paper']['ayo']}% / "
          f"FCFS {C['kairos_paper']['parrot_fcfs']}%")
else:
    print("  无数据")

# ---------- F ----------
F = jload(os.path.join(BASE, "results_F.json"), {})
print("\n【F】决策开销（不需要 GPU）")
if F:
    print(f"  签名 {F['signature_us']}µs | 排序(100) {F['order_us_queue100']}µs | "
          f"派发 {F['pick_us_4engines']}µs | 表更新 0")
    kp = F["kairos_paper"]
    print(f"  目标线：优先级 {kp['priority_ms']}ms / 派发 {kp['dispatch_ms']}ms / "
          f"表更新 {kp['table_update_s']}s")
    print(f"  → 优先级快 {kp['priority_ms']*1000/F['order_us_queue100']:.0f}×，"
          f"派发快 {kp['dispatch_ms']*1000/F['pick_us_4engines']:.0f}×")
else:
    print("  无数据")

# ---------- A ----------
print("\n【A】单应用端到端（需要 GPU）")
a = {}
for arm in ("parrot", "ayo", "ours"):
    d = {}
    for p in glob.glob(os.path.join(E2E, f"Amin_{arm}_16_*")):
        sp = os.path.join(p, "summary.txt")
        if not os.path.exists(sp):
            continue
        txt = open(sp, encoding="utf-8").read()
        m = re.search(r"mean=([\d.]+)s p50=([\d.]+)s p90=([\d.]+)s p99=([\d.]+)s", txt)
        if m:
            slow = None
            fp = os.path.join(p, "slow_probe.txt")
            if os.path.exists(fp):
                try:
                    slow = float(open(fp, encoding="utf-8").read().strip())
                except ValueError:
                    pass
            d[os.path.basename(p)] = tuple(float(x) for x in m.groups()) + (slow,)
    a[arm] = d
if any(a.values()):
    # 按慢机实测值分组：只有同组（同一 slow_probe）才可比
    for arm, d in a.items():
        if not d:
            continue
        groups = {}
        for name, v in d.items():
            key = v[4]
            groups.setdefault(key, []).append(v[0])
        for slow, means in sorted(groups.items(), key=lambda kv: (kv[0] is None, kv[0])):
            tag = f"慢机={slow}s" if slow else "慢机未记录(不可比)"
            print(f"  {arm:<8}[{tag}] n={len(means)} "
                  f"均值中位 {med(means):.3f}s 极差 [{min(means):.3f},{max(means):.3f}]")
    # 只在"慢机已记录"的一组里做对比
    probed = {}
    for arm, d in a.items():
        vals = [v for v in d.values() if v[4]]
        if vals:
            probed[arm] = med([v[0] for v in vals])
    if "ours" in probed and "parrot" in probed:
        _d = 100 * (probed["ours"] - probed["parrot"]) / probed["parrot"]
        print(f"  → 仅限\"已记录慢机\"的运行：我们 vs Parrot {_d:+.1f}%")
    elif probed:
        print("  → 已记录的运行不足以做三方对比（需要 parrot 与 ours 都有 probe）")

print("\n【E】消融（需要 GPU）")
e = {}
for arm in ("full", "full_nofree", "full_lat", "no_prio", "no_disp", "none"):
    d = {}
    for p in glob.glob(os.path.join(E2E, f"E_{arm}_[0-9]*")):
        sp = os.path.join(p, "summary.txt")
        if not os.path.exists(sp):
            continue
        txt = open(sp, encoding="utf-8").read()
        m = re.search(r"mean=([\d.]+)s p50=([\d.]+)s p90=([\d.]+)s p99=([\d.]+)s", txt)
        if m:
            d[os.path.basename(p)] = tuple(float(x) for x in m.groups())
    e[arm] = d
if any(e.values()) and e.get("full"):
    full = med([v[0] for v in e["full"].values()])
    for arm, tgt in (("no_prio", 38.8), ("no_disp", 10.6)):
        if e.get(arm):
            m = med([v[0] for v in e[arm].values()])
            up = 100 * (m - full) / full
            line(f"去掉{arm}", f"+{tgt}%", f"+{up:.1f}%", up >= tgt * 0.8)
else:
    print("  待测（run_E.sh）")

# ---------- D ----------
print("\n【D】更大模型 Qwen2.5-14B（需要 GPU）")
d_ = {arm: summaries(f"D_{arm}") for arm in ("parrot", "ayo", "ours")}
if any(d_.values()):
    for arm, dd in d_.items():
        if dd:
            ms = [v[0] for v in dd.values()]
            print(f"  {arm:<8}n={len(ms)} 均值中位 {med(ms):.3f}s")
else:
    print("  待测（run_D.sh）")

# ---------- B ----------
print("\n【B】多应用共置（需要 GPU）")
colo = glob.glob(os.path.join(E2E, "colo_*", "summary.txt"))
if colo:
    for sp in sorted(colo)[-3:]:
        txt = open(sp, encoding="utf-8").read().strip().splitlines()
        print(f"  {os.path.basename(os.path.dirname(sp))}: {txt[-1] if txt else '?'}")
else:
    print("  待测（run_colo.sh）")

# ---------- 守候器 ----------
print("\n" + "=" * 78)
wlog = os.path.join(BASE, "gpu_watch.log")
if os.path.exists(wlog):
    tail = open(wlog, encoding="utf-8").read().strip().splitlines()[-2:]
    for l in tail:
        print("  守候器:", l[:110])
print("=" * 78)
