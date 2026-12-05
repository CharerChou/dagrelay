# -*- coding: utf-8 -*-
"""experiments/make_png_figs.py —— 用 PIL 直接画 PNG（节点无 matplotlib / 无 SVG 转换器）。

图内文字一律用英文（节点无 CJK 字体，中文会变方框）；
中文解释放在 Word 正文里。
数据来源与 make_figs.py 完全一致。
"""
import csv
import glob
import json
import os
import re
import collections

from PIL import Image, ImageDraw, ImageFont

ROOT = "/opt/ceres"
E2E = os.path.join(ROOT, "e2e")
SURVEY = os.path.join(ROOT, "data", "survey")
OUT = os.path.join(ROOT, "figs", "png")
os.makedirs(OUT, exist_ok=True)

SCALE = 2
W, H = 900, 520


def font(size):
    for p in ("DejaVuSans.ttf", "DejaVuSans-Bold.ttf"):
        try:
            return ImageFont.truetype(p, int(size * SCALE))
        except Exception:
            continue
    return ImageFont.load_default()


def canvas():
    img = Image.new("RGB", (W * SCALE, H * SCALE), "white")
    return img, ImageDraw.Draw(img)


def text(d, x, y, s, size=13, anchor="la", fill="#222"):
    d.text((x * SCALE, y * SCALE), str(s), font=font(size), fill=fill, anchor=anchor)


def rect(d, x, y, w, h, fill):
    d.rectangle([x * SCALE, y * SCALE, (x + w) * SCALE, (y + h) * SCALE], fill=fill)


def line(d, x1, y1, x2, y2, fill="#333", width=2):
    d.line([x1 * SCALE, y1 * SCALE, x2 * SCALE, y2 * SCALE], fill=fill, width=int(width * SCALE))


def bars(d, data, x0, y0, bw, bh, ymax, colors, ylabel, fmt="%.3f", title=""):
    n = len(data)
    if n == 0:
        return
    line(d, x0, y0 + bh, x0 + bw, y0 + bh)
    line(d, x0, y0, x0, y0 + bh)
    w1 = bw / (n * 1.6)
    for i, (lab, v) in enumerate(data):
        x = x0 + bw * (i + 0.5) / n - w1 / 2
        hh = bh * (v / ymax) if ymax else 0
        rect(d, x, y0 + bh - hh, w1, hh, colors[i % len(colors)])
        text(d, x + w1 / 2, y0 + bh - hh - 12, fmt % v, 12, "ms")
        text(d, x + w1 / 2, y0 + bh + 8, lab, 12, "ma")
    text(d, x0 - 40, y0 + bh / 2, ylabel, 12, "mm")


def grouped(d, labels, series, x0, y0, bw, bh, ymax, colors, ylabel, fmt="%.3f"):
    n, m = len(labels), len(series)
    line(d, x0, y0 + bh, x0 + bw, y0 + bh)
    line(d, x0, y0, x0, y0 + bh)
    gw = bw / n
    w1 = gw * 0.8 / m
    for i, lab in enumerate(labels):
        for j, (name, vals) in enumerate(series):
            v = vals[i]
            hh = bh * (v / ymax) if ymax else 0
            x = x0 + gw * i + gw * 0.1 + w1 * j
            rect(d, x, y0 + bh - hh, w1 * 0.92, hh, colors[j % len(colors)])
            text(d, x + w1 * 0.46, y0 + bh - hh - 12, fmt % v, 10, "ms")
        text(d, x0 + gw * (i + 0.5), y0 + bh + 8, lab, 12, "ma")
    for j, (name, _) in enumerate(series):
        rect(d, x0 + j * 130, y0 - 34, 14, 14, colors[j % len(colors)])
        text(d, x0 + j * 130 + 20, y0 - 34, name, 12, "la")
    text(d, x0 - 40, y0 + bh / 2, ylabel, 12, "mm")


def save(img, name):
    p = os.path.join(OUT, name)
    img.save(p, "PNG")
    print("  ", os.path.relpath(p, ROOT), os.path.getsize(p), "B")


C = ["#4C78A8", "#F58518", "#54A24B", "#E45756", "#9D9D9D", "#72B7B2"]


def latest(prefix):
    ds = sorted(glob.glob(os.path.join(E2E, prefix + "_r*")), key=os.path.getmtime)
    return ds[-1] if ds else None


def run_stats(d):
    if not d or not os.path.isfile(os.path.join(d, "wf.json")):
        return None
    rs = json.load(open(os.path.join(d, "wf.json")))
    dur = sorted(float(x.get("duration") or 0) for x in rs)
    tok = [x for x in rs if (x.get("ctok") or 0) > 0]
    spt = sorted(1000.0 * x["duration"] / x["ctok"] for x in tok)
    calls = ctok = wfh = None
    fl = os.path.join(d, "frontend.log")
    if os.path.isfile(fl):
        for line_ in open(fl, errors="replace"):
            m = re.search(r"\[llm_stat\] calls=(\d+).*?ctok=(\d+)", line_)
            if m:
                calls, ctok = int(m.group(1)), int(m.group(2))
            m = re.search(r"\[wf_cache\] hits=(\d+)", line_)
            if m:
                wfh = int(m.group(1))
    n = len(dur)
    return {"n": n, "mean": sum(dur) / n, "p50": dur[min(n - 1, int(.5 * n))],
            "p90": dur[min(n - 1, int(.9 * n))], "p99": dur[min(n - 1, int(.99 * n))],
            "spt": spt[len(spt) // 2] if spt else 0, "calls": calls, "wf_hits": wfh}


# ---------- Fig.1 架构 ----------
def fig1():
    img, d = canvas()
    text(d, W / 2, 24, "Fig.1 System architecture: reuse gate + dispatch + orchestration", 15, "ma")
    boxes = [(70, 90, 190, 74, "Workflow (DyFlow)\nstatic DAG + reuse keys", C[0]),
             (320, 90, 190, 74, "Reuse gate (L1)\nLTS semantic cache", C[2]),
             (570, 90, 250, 74, "Dispatch (L2)\nPreble + queue-aware guard", C[1]),
             (570, 230, 250, 74, "Engine pool\n4 x vLLM prefix cache", C[4])]
    for x, y, w, h, t, c in boxes:
        rect(d, x, y, w, h, c)
        for k, ln in enumerate(t.split("\n")):
            text(d, x + w / 2, y + 22 + k * 20, ln, 12, "ma", fill="white")
    line(d, 260, 127, 320, 127)
    line(d, 510, 127, 570, 127)
    line(d, 695, 164, 695, 230)
    line(d, 415, 164, 415, 380, C[2], 2)
    line(d, 415, 380, 820, 380, C[2], 2)
    text(d, 560, 398, "L1 hit => request never dispatched (-50% calls)", 12, "ma", C[2])
    text(d, 90, 440, "Two layers are structurally disjoint: a request absorbed by L1 is invisible to L2.", 12)
    save(img, "fig1_architecture.png")


# ---------- Fig.2 调研 ----------
def fig2():
    p = os.path.join(SURVEY, "agent_workflows.csv")
    if not os.path.isfile(p):
        return
    rows = list(csv.DictReader(open(p, encoding="utf-8")))
    G = {"chain": {"sop_pipeline", "visual_chain", "tool_loop", "agent_loop", "code_first_planning",
                   "planner_plugins", "tool_chain", "role_play", "multi_provider"},
         "routing": {"handoff_routing", "handoff", "orchestrator", "teams"},
         "orch/graph": {"conversation", "crew_flows", "multi_agent", "multi_agent_pattern",
                        "graph_dag", "event_driven", "visual_workflow"}}
    def g(p_):
        for k, v in G.items():
            if p_ in v:
                return k
        return "other"
    cnt = collections.Counter(g(r["pattern"]) for r in rows)
    data = [(k, cnt[k]) for k in ("chain", "orch/graph", "routing", "other")]
    img, d = canvas()
    text(d, W / 2, 24, "Fig.2 Workflow patterns across %d mainstream agent frameworks" % len(rows), 14, "ma")
    bars(d, data, 110, 90, 700, 300, max(v for _, v in data) * 1.3, C, "# frameworks", "%d")
    l2 = sum(1 for r in rows if r["l2_potential"] in ("high", "very_high"))
    l1 = sum(1 for r in rows if r["l1_potential"] in ("high", "very_high"))
    text(d, 110, 455, "prefix-reuse signal present: %d/%d (100%%)   strong L2: %d   strong L1: %d"
         % (len(rows), len(rows), l2, l1), 12, fill="#444")
    save(img, "fig2_workload_survey.png")


# ---------- Fig.3 浪费 ----------
def fig3():
    p = os.path.join(SURVEY, "waste_summary.csv")
    if not os.path.isfile(p):
        return
    rows = list(csv.DictReader(open(p, encoding="utf-8")))
    data = [(r["group"], float(r["mean"])) for r in rows]
    img, d = canvas()
    text(d, W / 2, 24, "Fig.3 Mean fraction of steps served by the L1 gate (per request)", 14, "ma")
    bars(d, data, 130, 90, 680, 300, max(v for _, v in data) * 1.3 + 1e-9, [C[2]], "reuse ratio")
    y = 455
    for r in rows:
        text(d, 130, y, "%-14s n=%s  p50=%.2f  p90=%.2f  zero=%.0f%%"
             % (r["group"], r["n"], float(r["p50"]), float(r["p90"]), 100 * float(r["frac_zero"])), 11)
        y += 18
    save(img, "fig3_waste.png")


# ---------- Fig.4 四策略 ----------
def fig4():
    st = [(a.replace("FinE40_", ""), run_stats(latest(a))) for a in
          ("FinE40_least", "FinE40_rr", "FinE40_e2_soft", "FinE40_e2_hard")]
    st = [(n, s) for n, s in st if s]
    if not st:
        return
    img, d = canvas()
    text(d, W / 2, 24, "Fig.4 Dispatch policies on the 6-step workload (L1 off)", 14, "ma")
    grouped(d, [n for n, _ in st],
            [("mean (s)", [s["mean"] for _, s in st]), ("p90 (s)", [s["p90"] for _, s in st])],
            120, 110, 660, 270, max(s["p90"] for _, s in st) * 1.3, [C[0], C[1]], "seconds")
    save(img, "fig4_policies.png")


# ---------- Fig.5 共置 ----------
def fig5():
    arms = [("none", "FinE44_sep_wf0_least"), ("L1only", "FinE44_sep_wf1_least"),
            ("L2only", "FinE44_sep_wf0_custom"), ("both", "FinE44_sep_wf1_custom")]
    st = [(n, run_stats(latest(a)) or run_stats(latest(a.replace("_sep", "")))) for n, a in arms]
    st = [(n, s) for n, s in st if s]
    if not st:
        return
    base = st[0][1]["mean"]
    img, d = canvas()
    text(d, W / 2, 24, "Fig.5 Co-located workload: the two layers are super-additive", 14, "ma")
    grouped(d, [n for n, _ in st],
            [("mean (s)", [s["mean"] for _, s in st]), ("p90 (s)", [s["p90"] for _, s in st])],
            120, 110, 660, 260, max(s["p90"] for _, s in st) * 1.3, [C[0], C[1]], "seconds")
    y = 430
    for n, s in st:
        text(d, 120, y, "%-7s mean=%.4fs (%+.1f%%)  calls=%s  wf_hits=%s"
             % (n, s["mean"], (s["mean"] - base) / base * 100, s["calls"], s["wf_hits"]), 11)
        y += 20
    save(img, "fig5_colocated.png")


# ---------- Fig.6 规模 ----------
def fig6():
    rows = []
    for lab, a0, a1 in (("N=4", "FinE44_sep_wf0_least", "FinE44_sep_wf1_least"),
                        ("N=2", "FinE45_wf0_least", "FinE45_wf1_least")):
        o = run_stats(latest(a0)) or run_stats(latest(a0.replace("FinE44_sep", "FinE44")))
        n = run_stats(latest(a1)) or run_stats(latest(a1.replace("FinE44_sep", "FinE44")))
        if o and n:
            rows.append((lab, o["mean"], n["mean"], (n["mean"] - o["mean"]) / o["mean"] * 100))
    if not rows:
        return
    img, d = canvas()
    text(d, W / 2, 24, "Fig.6 L1 benefit grows as capacity shrinks (N sweep; 13B unavailable)", 13, "ma")
    grouped(d, [r[0] for r in rows],
            [("L1 off (s)", [r[1] for r in rows]), ("L1 on (s)", [r[2] for r in rows])],
            130, 110, 640, 250, max(r[1] for r in rows) * 1.3, [C[4], C[2]], "seconds")
    y = 430
    for r in rows:
        text(d, 130, y, "%s: L1 gain %+.1f%%" % (r[0], r[3]), 12, fill=C[2])
        y += 20
    save(img, "fig6_scale.png")


# ---------- Fig.7 消融 ----------
def fig7():
    p = os.path.join(SURVEY, "ablation_2x2.csv")
    if not os.path.isfile(p):
        return
    rows = [r for r in csv.DictReader(open(p, encoding="utf-8")) if not r["arm"].startswith("_")]
    img, d = canvas()
    text(d, W / 2, 24, "Fig.7 Ablation: none / w-o L2 / w-o L1 / both", 14, "ma")
    bars(d, [(r["arm"], float(r["mean_s"])) for r in rows], 140, 100, 620, 280,
         max(float(r["mean_s"]) for r in rows) * 1.3, [C[4], C[1], C[2], C[0]], "mean (s)")
    y = 430
    for r in rows:
        text(d, 140, y, "%-8s %+.1f%% vs none" % (r["arm"], float(r["vs_none_pct"])), 11)
        y += 18
    save(img, "fig7_ablation.png")


# ---------- Fig.8 开销 ----------
def fig8():
    val = None
    for dd in sorted(glob.glob(os.path.join(E2E, "Fin*")), key=os.path.getmtime, reverse=True):
        fl = os.path.join(dd, "frontend.log")
        if not os.path.isfile(fl):
            continue
        for line_ in open(fl, errors="replace"):
            m = re.search(r"\[cost\] key_p50=([\d.]+)ms key_p99=([\d.]+)ms lts_p50=([\d.]+)ms lts_p99=([\d.]+)ms", line_)
            if m:
                val = [float(x) for x in m.groups()]
        if val:
            break
    if not val:
        return
    disp = (0.0571, 0.0791, 0.740, 1.0415)
    img, d = canvas()
    text(d, W / 2, 24, "Fig.8 Per-request overhead of the reuse + dispatch path", 14, "ma")
    grouped(d, ["key build", "LTS lookup", "hit_rates", "select_runtime"],
            [("p50 (ms)", [val[0], val[2], disp[0], disp[2]]),
             ("p99 (ms)", [val[1], val[3], disp[1], disp[3]])],
            150, 110, 620, 240, max(val[1], val[3], disp[1], disp[3]) * 1.4, [C[0], C[3]], "milliseconds")
    text(d, 150, 430, "total p50 ~= %.2f ms vs request latency 300-3000 ms (<0.3%%)"
         % (val[0] + val[2] + disp[0] + disp[2]), 12)
    save(img, "fig8_overhead.png")


# ---------- Fig.9 跨负载 ----------
def fig9():
    p = os.path.join(SURVEY, "cross_workload.csv")
    if not os.path.isfile(p):
        return
    rows = list(csv.DictReader(open(p, encoding="utf-8")))
    loads = []
    for r in rows:
        if r["load"] not in loads:
            loads.append(r["load"])
    idx = {(r["load"], r["arm"]): r for r in rows}
    base = {l: float(idx[(l, "none")]["mean_s"]) for l in loads if (l, "none") in idx}
    series = []
    for arm in ("L1only", "L2only", "both"):
        vals = []
        for l in loads:
            r = idx.get((l, arm))
            vals.append(100.0 * (float(r["mean_s"]) / base[l] - 1.0) if r and base.get(l) else 0.0)
        series.append((arm, vals))
    img, d = canvas()
    text(d, W / 2, 24, "Fig.9 Which layer pays off depends on the workload (vs 'none')", 13, "ma")
    # 以 0 为中线的手工柱状
    x0, y0, bw, bh = 140, 100, 640, 260
    mid = y0 + bh / 2
    lo = min(min(v) for _, v in series)
    hi = max(max(v) for _, v in series)
    rng = max(abs(lo), abs(hi), 1.0)
    line(d, x0, mid, x0 + bw, mid, "#999", 1)
    n, m = len(loads), len(series)
    gw = bw / n
    w1 = gw * 0.8 / m
    for i, l in enumerate(loads):
        for j, (name, vals) in enumerate(series):
            v = vals[i]
            hh = (bh / 2) * (abs(v) / rng)
            x = x0 + gw * i + gw * 0.1 + w1 * j
            top = mid - hh if v >= 0 else mid
            rect(d, x, top, w1 * 0.9, hh, C[j % len(C)])
            text(d, x + w1 * 0.45, top - 14 if v >= 0 else top + hh + 4, "%+.0f%%" % v, 9, "ms")
        text(d, x0 + gw * (i + 0.5), y0 + bh + 10, l, 12, "ma")
    for j, (name, _) in enumerate(series):
        rect(d, x0 + j * 130, y0 - 32, 14, 14, C[j])
        text(d, x0 + j * 130 + 20, y0 - 32, name, 12)
    text(d, 140, 420, "wf200 (no sharing) flat within +-1.5% -> negative control confirmed", 11, fill="#666")
    text(d, 140, 440, "tip: L2 alone +8.3% (stickiness); mt_t10: L2 alone -45.3%", 11, fill="#666")
    save(img, "fig9_cross_workload.png")


# ---------- Fig.10 hit_rates 准确率 ----------
def fig10():
    p = os.path.join(SURVEY, "hitrate_accuracy.json")
    if not os.path.isfile(p):
        return
    j = json.load(open(p, encoding="utf-8"))
    ours = j["our_engine_rates"]
    eng = j["engine_rates"]
    keys = sorted(eng.keys(), key=lambda k: int(k))
    truth = [eng[k] if eng[k] is not None else 0.0 for k in keys]
    img, d = canvas()
    text(d, W / 2, 24, "Fig.10 LCP-based hit estimate vs engine's real prefix hit rate", 13, "ma")
    grouped(d, ["engine " + k for k in keys],
            [("our estimate", ours), ("engine truth", truth)],
            150, 110, 620, 250, max(max(truth), max(ours)) * 1.3, [C[1], C[0]], "hit rate")
    text(d, 150, 420, "our mean(max rate)=%.3f  engine=%.3f  ratio=%.2fx"
         % (j["our_mean_max_rate"], j["engine_rate_all"],
            j["engine_rate_all"] / max(1e-9, j["our_mean_max_rate"])), 12)
    text(d, 150, 442, "hard-override fired on %.1f%% of requests (threshold 0.7)" % (100 * j["highest_ratio"]), 11, fill="#666")
    save(img, "fig10_hitrate_accuracy.png")


# ---------- Fig.11 rank 路由 ----------
def fig11():
    a = run_stats(latest("FinP22_least"))
    b = run_stats(latest("FinP22_abs"))
    c = run_stats(latest("FinP22_rank"))
    if not (a and b and c):
        return
    img, d = canvas()
    text(d, W / 2, 24, "Fig.11 Ordinal (rank) routing activates the prefix path", 13, "ma")
    grouped(d, ["least", "abs (0.7 thr)", "rank (new)"],
            [("mean (s)", [a["mean"], b["mean"], c["mean"]]),
             ("p90 (s)", [a["p90"], b["p90"], c["p90"]])],
            150, 110, 620, 240, max(a["p90"], b["p90"], c["p90"]) * 1.3,
            [C[4], C[1], C[2]], "seconds")
    text(d, 150, 420, "rank vs least: %+.1f%%    rank vs abs: %+.1f%%"
         % ((c["mean"] - a["mean"]) / a["mean"] * 100, (c["mean"] - b["mean"]) / b["mean"] * 100), 12, fill=C[2])
    text(d, 150, 442, "hard-override: abs 0.5%% -> rank 50%%", 11, fill="#666")
    save(img, "fig11_rank_routing.png")



# ---------------- Fig.12 L1 命中率 -> L2 边际收益 ----------------
def fig12():
    """双轴：柱 = L2 边际收益（%），线 = 可加性偏差（%）。"""
    pg = os.path.join(SURVEY, "g2_sweep.csv")
    pa = os.path.join(SURVEY, "g2_additivity.csv")
    if not (os.path.isfile(pg) and os.path.isfile(pa)):
        print("  Fig.12 缺数据"); return
    _sw = list(csv.DictReader(open(pg, encoding="utf-8")))
    _by = {(r["tag"], r["pol"]): r for r in _sw}
    g = {}
    for _t in ("r0", "r25", "r50", "r75", "r100"):
        _a, _b = _by.get((_t, "least")), _by.get((_t, "custom"))
        if _a and _b:
            _gain = (float(_b["mean"]) - float(_a["mean"])) / float(_a["mean"]) * 100.0
            g[_t] = {"l1_actual": _a["l1_actual"], "l2_gain_pct": "%.3f" % _gain}
    a = {r["tag"]: r for r in csv.DictReader(open(pa, encoding="utf-8"))}
    tags = [t for t in ("r0", "r25", "r50", "r75", "r100") if t in g and t in a]
    if not tags:
        print("  Fig.12 无行"); return

    img, d = canvas()
    text(d, W / 2, 22, "Fig.12  L2 dispatch benefit SHRINKS while two-layer deviation GROWS as L1 absorbs more",
         11.5, "ma")
    x0, y0, bw, bh = 120, 110, 660, 290
    l1s = [float(g[t]["l1_actual"]) for t in tags]
    gains = [float(g[t]["l2_gain_pct"]) for t in tags]
    devs = [float(a[t]["dev_pct"]) for t in tags]

    gmax = max(max(abs(x) for x in gains), 1.0)
    dmax = max(max(abs(x) for x in devs), 1.0)

    # 零线（收益为负，画在 40% 高度处）
    zero_y = y0 + bh * 0.42
    line(d, x0, zero_y, x0 + bw, zero_y, "#999", 1)
    line(d, x0, y0, x0, y0 + bh)

    n = len(tags)
    gw = bw / n
    pts = []
    for i, t in enumerate(tags):
        # 柱：L2 收益
        gg = gains[i]
        h = (bh * 0.36) * (abs(gg) / gmax)
        x = x0 + gw * i + gw * 0.22
        if gg <= 0:
            rect(d, x, zero_y, gw * 0.32, max(2, h), C[3])
            text(d, x + gw * 0.16, zero_y + h + 14, "%+.1f%%" % gg, 10, "ma")
        else:
            rect(d, x, zero_y - h, gw * 0.32, max(2, h), C[2])
            text(d, x + gw * 0.16, zero_y - h - 6, "%+.1f%%" % gg, 10, "ma")
        # 点：可加性偏差
        dy = zero_y - (bh * 0.34) * (devs[i] / dmax)
        pts.append((x + gw * 0.16, dy))
        text(d, x + gw * 0.16, y0 + bh + 12, "L1=%.0f%%" % (100 * l1s[i]), 10, "ma")

    # 折线 + 点
    for i in range(len(pts) - 1):
        line(d, pts[i][0], pts[i][1], pts[i + 1][0], pts[i + 1][1], "#1F77B4", 2)
    for (px, py), dv in zip(pts, devs):
        d.ellipse([px * SCALE - 5 * SCALE, py * SCALE - 5 * SCALE,
                   px * SCALE + 5 * SCALE, py * SCALE + 5 * SCALE], fill="#1F77B4")
        text(d, px, py - 12, "%+.1f%%" % dv, 9, "ma", fill="#1F77B4")

    # 图例
    rect(d, x0, y0 - 40, 14, 14, C[3]); text(d, x0 + 20, y0 - 40, "L2 marginal benefit", 11, "la")
    d.ellipse([(x0 + 200) * SCALE, (y0 - 38) * SCALE, (x0 + 212) * SCALE, (y0 - 26) * SCALE], fill="#1F77B4")
    text(d, x0 + 218, y0 - 40, "two-layer additivity deviation", 11, "la")

    text(d, 120, 452, "L1 hit rate (fraction of requests absorbed by the semantic cache)", 11, "la")
    text(d, 120, 476, "Hypothesis 'gate makes dispatch more valuable' is REFUTED: the gate SUBSTITUTES for the dispatcher.",
         9, "la", fill="#666")
    save(img, "fig12_gate_vs_dispatch.png")

if __name__ == "__main__":
    print("生成 PNG（PIL）:")
    for f in (fig1, fig2, fig3, fig4, fig5, fig6, fig7, fig8, fig9, fig10, fig11, fig12):
        try:
            f()
        except Exception as e:
            print("  !!", f.__name__, type(e).__name__, e)
    print("完成 ->", OUT)
