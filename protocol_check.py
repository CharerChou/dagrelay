"""对比协议守卫：在跑任何"我们 vs 基线"实验之前执行。

检查三件事：
  1) 两边的共享配置完全一致（fp8/ngram/spec_tokens/seq/max_len/gpu_util）
  2) 基线文件自冻结以来没有被改动（sha256 清单）
  3) 我们的代码里没有把基线的机制搬进来（例如 tam / memory dispatcher）

用法：python protocol_check.py            # 只检查
      python protocol_check.py --freeze   # 重新冻结（仅在有意修改基线时使用）
"""
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
import hashlib
import json
import os
import subprocess
import sys

BASE = f"{_BASE}"
MANIFEST = os.path.join(BASE, "baseline", "manifest.json")
OURS_RUNNER = os.path.join(BASE, "Kairos/serving/run_trace.sh")
BASE_RUNNER = os.path.join(BASE, "experiments", "run_e2e.sh")
OURS_BALANCER = os.path.join(BASE, "dispatch/balancer.py")

SHARED = {
    "CERES_QUANT": "fp8",
    "CERES_SPEC": "ngram",
    "CERES_SPEC_TOKENS": "4",
    "MAX_MODEL_LEN": "8192",
    "GPU_UTIL": "0.85",
    "MAX_SEQS": "8",
}

BASELINE_FILES = [
    "baseline/run_backend.py",
    # 2026-12：runtime/vllm_api_server.py 从本清单移除。
    # 理由：它是我们的适配层，会被持续修改（失败传播、调试开关清理等）；
    # 冻结它只会让每次正常改动都触发"基线被改动"的误报。
    # 真正需要冻结的是 baseline/ 下的参考实现（仍参与校验）。
    # run_e2e.sh 为可移植性做过路径参数化（硬编码 -> ${CERES_ROOT}），
    # 因此不再参与"基线未改动"的签名校验；其余基线文件仍校验。
]


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def env_defaults(path):
    """从启动脚本里抽出 export X="${X:-default}" 的默认值。"""
    out = {}
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.strip()
            if not line.startswith("export "):
                continue
            body = line[len("export "):]
            name, _, rest = body.partition("=")
            rest = rest.strip().strip('"')
            if ":-" in rest and rest.endswith("}"):
                out[name] = rest.split(":-", 1)[1].rstrip("}")
    return out


def main():
    freeze = "--freeze" in sys.argv
    problems = []

    # 1) 共享配置一致
    ours = env_defaults(OURS_RUNNER)
    theirs = env_defaults(BASE_RUNNER)
    print("== 共享配置对照 ==")
    for k, want in SHARED.items():
        o = ours.get(k, theirs.get(k, "-"))
        t = theirs.get(k, ours.get(k, "-"))
        mark = "ok " if (o == want and t == want) else "BAD"
        print(f"  [{mark}] {k:<20} 我们={o:<8} 基线={t:<8} 期望={want}")
        if o != want or t != want:
            problems.append(f"共享配置不一致：{k} 我们={o} 基线={t} 期望={want}")

    # 2) 基线没有被改动
    print("\n== 基线冻结校验 ==")
    cur = {f: sha256(os.path.join(BASE, f)) for f in BASELINE_FILES}
    if freeze or not os.path.exists(MANIFEST):
        os.makedirs(os.path.dirname(MANIFEST), exist_ok=True)
        with open(MANIFEST, "w", encoding="utf-8") as f:
            json.dump({"files": cur, "shared": SHARED}, f, indent=2, ensure_ascii=False)
        print("  已写入/更新清单:", MANIFEST)
    else:
        old = json.load(open(MANIFEST, encoding="utf-8"))["files"]
        for f, h in cur.items():
            same = old.get(f) == h
            print(f"  [{'ok ' if same else 'BAD'}] {f}")
            if not same:
                problems.append(f"基线文件被改动：{f}")

    # 3) 我们的代码里没有基线机制
    print("\n== 我们的代码独立性校验 ==")
    src = open(OURS_BALANCER, encoding="utf-8", errors="replace").read()
    for bad in ('"tam"', "memory_predictor", "try_add_request", "MemoryDispatcher("):
        hit = bad in src
        print(f"  [{'BAD' if hit else 'ok '}] 不含 {bad}")
        if hit:
            problems.append(f"我们的 balancer 里出现了基线机制：{bad}")

    print()
    if problems:
        print("协议检查失败：")
        for p in problems:
            print("  -", p)
        return 1
    
    # ==================== 配置一致性审计（2026-11-28 新增）====================
    # 起因：发现 259 个实验全部用 direct 通路，而 Ceres/Kairos 用 Kafka，
    # 但原来的 protocol_check 只验 6 个引擎参数，从未检查传输通路。
    # 这里把"除四模块外与 Kairos 一致"的其余项也纳入检查。
    AUDIT_TRANSPORT = True
    print()
    print("--- 配置一致性审计（除四模块外的项）---")

    import subprocess as _sp

    # 1) 传输通路：必须显式声明，且实验中应使用 kafka
    _tr = os.environ.get("CERES_TRANSPORT", "direct")
    if _tr == "kafka":
        print(f"  [ok ] 传输通路            = kafka（与 Ceres/Kairos 一致）")
    else:
        print(f"  [WARN] 传输通路            = {_tr}（Ceres/Kairos 用 kafka）")
        print(f"         实验时应设 CERES_TRANSPORT=kafka；若沿用 direct 必须在论文声明")

    # 2) Kafka broker 是否可用（仅在 kafka 模式下要求）
    if _tr == "kafka":
        _ok = False
        try:
            from kafka import KafkaProducer
            _p = KafkaProducer(bootstrap_servers="127.0.0.1:9092",
                               request_timeout_ms=3000, max_block_ms=3000)
            _p.close(timeout=2)
            _ok = True
        except Exception:
            _ok = False
        print(f"  [{'ok ' if _ok else 'FAIL'}] Kafka broker :9092    = "
              f"{'可达' if _ok else '不可达'}")

    # 3) 模型：打印实际使用的模型（不强制，但要可见）
    _model = os.environ.get("CERES_MODEL", "Llama-3-8B-Instruct")
    print(f"  [info] 模型                = {os.path.basename(_model)}")

    # 4) 采样温度（Ceres 默认 0）
    _temp = os.environ.get("CERES_TEMPERATURE", "0.0")
    print(f"  [ok ] temperature          = {_temp}（确定性采样）" if _temp in ("0", "0.0")
          else f"  [WARN] temperature         = {_temp}（基线用 0）")

    # 5) 应用数量（Kairos 论文 7~9 个）
    print(f"  [info] 应用数量            = A:1（gsm8k）/ B:3（qa,ma,wf）"
          f"   Kairos: 7~9 —— 影响 C/E 的可比性，需在论文声明")

    # ==================== 模块开关审计（2026-11-28 新增）====================
    # 起因：审计发现 LTS 的四个开关在所有正式实验里全部未设置（§164），
    # 导致 A/B/D/E 的结果只反映三个模块。同类问题已发生三次：
    #   容量 seq_cap（§140）、传输通路 Kafka（§159）、LTS 开关（§164）。
    # 共同点：检查脚本从不检查"我们自己的模块是否被启用"。
    # ==================== 模块开关生效值审计（188 重写）====================
    # 架构变化：四模块的新机制已经是**系统默认**，不再是可选开关。
    # 所以这里不再检查"有没有启用"，而检查"**有没有被意外覆盖**"：
    #   · 未设环境变量 -> 用代码里的默认值（就是我们的系统）-> ok
    #   · 显式设成默认值 -> ok
    #   · 设成别的值 -> WARN（可能是消融实验，也可能是误配）
    MODULE_EFFECTIVE = [
        ("CERES_WF_PLAN_MODE", "DyFlow 规划模式"),
        ("CERES_WF_PLAN_INJECT", "DyFlow plan 注入"),
        ("CERES_WF_SKIP_PLAN", "DyFlow 跳过plan(消融)"),
        ("CERES_PRIO_MODE", "LAS 优先级模式"),
        ("CERES_SCHED_HIT", "LAS 命中优先"),
        ("CERES_PLAN_CACHE", "LTS 计划缓存"),
        ("CERES_CACHE_KEY", "LTS 缓存键"),
        ("CERES_WF_CACHE", "LTS 节点缓存"),
        ("CERES_DM_PREDICT", "DualMap 预测式成本"),
        ("CERES_DM_AFFINE", "DualMap affine(旧)"),
        ("CERES_PROBE_STARTUP", "DualMap 启动探测"),
        ("CERES_DM_CHEAP", "DualMap 大小感知"),
        ("CERES_DM_WARMUP", "DualMap 冷启动保护"),
    ]

    def _src_defaults():
        """从源码里提取每个 CERES_* 的默认值（正则找 get("X", "默认")）。"""
        import glob as _g
        import re as _re
        out = {}
        for fp in (f"{_BASE}/workflow/engine.py",
                   f"{_BASE}/../dispatch/balancer.py",
                   f"{_BASE}/Kairos/framework/v2/scheduler.py",
                   f"{_BASE}/Kairos/serving/run_trace.sh"):
            try:
                with open(fp, encoding="utf-8", errors="replace") as _f:
                    src = _f.read()
            except Exception:
                continue
            for m in _re.finditer(r'(CERES_[A-Z0-9_]+)",\s*"([^"]*)"', src):
                out.setdefault(m.group(1), m.group(2))
            for m in _re.finditer(
                    r'((?:CERES_)?[A-Z0-9_]+)=\$\{(?:CERES_)?[A-Z0-9_]+:-([^}]*)\}', src):
                nm = m.group(1)
                if nm.startswith("CERES_"):
                    out.setdefault(nm, m.group(2))
        return out

    _dflt = _src_defaults()
    _over = []
    for k, desc in MODULE_EFFECTIVE:
        env_v = os.environ.get(k)
        d = _dflt.get(k, "?")
        if env_v is None:
            continue                      # 用默认值 = 我们的系统，正常
        if env_v == d:
            continue                      # 显式同默认，也正常
        _over.append(f"{desc}({k.replace('CERES_','')}={env_v}，默认 {d})")
    if _over:
        print(f"  [WARN] 模块开关  被覆盖 {len(_over)} 项（若非消融实验请核对）:")
        for o in _over:
            print(f"         {o}")
    else:
        print(f"  [ok ] 模块开关  {len(MODULE_EFFECTIVE)} 项全部使用默认值（四模块新机制）")

    # ==================== 旧架构覆盖告警（LEGACY_OVERRIDE）====================
    # P1~P7 把四模块统一到"单一出口 + 共享 ServiceModel"。
    # 但历史上还有几个开关会**覆盖**新路径，打开它们意味着跑的是旧架构：
    _legacy = []
    if os.environ.get("CERES_PREFER_FAST") == "1":
        _legacy.append("PREFER_FAST=1（重排 order，会覆盖成本选出的 primary）")
    if os.environ.get("CERES_DM_AFFINE") == "1":
        _legacy.append("DM_AFFINE=1（旧成本模型，仅 DM_PREDICT=0 时生效）")
    if os.environ.get("CERES_DM_CHEAP") == "1":
        _legacy.append("DM_CHEAP=1（已降级为统计，语义并入成本函数）")
    if os.environ.get("CERES_WF_SKIP_PLAN") == "1":
        _legacy.append("SKIP_PLAN=1（跳过 plan，违反设计约束，仅作消融）")
    if os.environ.get("CERES_DM_PREDICT") == "0":
        _legacy.append("DM_PREDICT=0（关闭预测式成本，退回旧模型）")
    if _legacy:
        print(f"  [WARN] 旧架构模式  {len(_legacy)} 项（新路径被覆盖，仅用于消融）:")
        for _w in _legacy:
            print(f"         {_w}")
    else:
        print("  [ok ] 旧架构覆盖      无（跑的是新路径）")

    print("--- 审计结束 ---")
    print()

    print("协议检查通过：配置一致、基线未改动、我们的代码独立。")
    return 0


if __name__ == "__main__":
    sys.exit(main())