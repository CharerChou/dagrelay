
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""用真实运行的 summary.txt 伪造 A/E 的目录，验证分析器能正确解析（不占 GPU）。

目的：如果 analyze_A.py 的正则和 runner 实际写出的格式不一致，
GPU 窗口一来就会白跑。这里用**真实 summary** 造样本，提前验证。
跑完自动清理，不留垃圾。
"""
import glob
import os
import shutil
import subprocess

BASE = f"{_BASE}"
E2E = os.path.join(BASE, "e2e")
PY = os.path.join(BASE, "venv", "bin", "python")

# 找几个有 summary.txt 的真实运行作模板
templates = [d for d in glob.glob(os.path.join(E2E, "*"))
             if os.path.exists(os.path.join(d, "summary.txt"))]
if not templates:
    raise SystemExit("没有可用的真实 summary")

print("模板运行:", [os.path.basename(t) for t in templates[:3]])

created = []
try:
    # 为 A 造：三臂 × 1 个速率，均值故意设成 Parrot 1.00 / Ayo 0.95 / 我们 0.80
    plan = [("A_parrot_r16_1", 1.00), ("A_ayo_r16_1", 0.95), ("A_ours_r16_1", 0.80)]
    for name, scale in plan:
        d = os.path.join(E2E, name + "_TEST")
        os.makedirs(d, exist_ok=True)
        src = open(os.path.join(templates[0], "summary.txt"), encoding="utf-8").read()
        # 只保留第一行 records=... 和重写第二行，避免分析器读到别的字段
        lines = src.strip().splitlines()
        head = lines[0] if lines and lines[0].startswith("records=") else "records=200 expected=200 done_ids=200"
        body = (f"mean={1.20*scale:.3f}s p50={1.10*scale:.3f}s "
                f"p90={2.10*scale:.3f}s p99={3.00*scale:.3f}s max={3.00*scale:.3f}s")
        open(os.path.join(d, "summary.txt"), "w", encoding="utf-8").write(head + "\n" + body + "\n")
        created.append(d)

    print("\n=== analyze_A.py 输出 ===")
    r = subprocess.run([PY, os.path.join(BASE, "analyze_A.py")],
                       capture_output=True, text=True, cwd=BASE)
    print(r.stdout[-1400:])
    if r.stderr.strip():
        print("[stderr]", r.stderr[-300:])

    # 为 E 造：full / no_prio，no_prio 故意比 full 慢 15%
    for name, scale in (("E_full_1", 1.00), ("E_no_prio_1", 1.15)):
        d = os.path.join(E2E, name + "_TEST")
        os.makedirs(d, exist_ok=True)
        body = (f"mean={1.00*scale:.3f}s p50={0.90*scale:.3f}s "
                f"p90={1.80*scale:.3f}s p99={2.50*scale:.3f}s max={2.50*scale:.3f}s")
        open(os.path.join(d, "summary.txt"), "w", encoding="utf-8").write(
            "records=200 expected=200 done_ids=200\n" + body + "\n")
        created.append(d)

    print("\n=== analyze_E.py 输出 ===")
    r = subprocess.run([PY, os.path.join(BASE, "analyze_E.py")],
                       capture_output=True, text=True, cwd=BASE)
    print(r.stdout[-1200:])
    if r.stderr.strip():
        print("[stderr]", r.stderr[-300:])
finally:
    for d in created:
        shutil.rmtree(d, ignore_errors=True)
    print(f"\n已清理 {len(created)} 个临时目录")
