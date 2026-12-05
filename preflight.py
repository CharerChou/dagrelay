
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""开跑前预检矩阵：每个实验的真实配置下，协议检查是否仍然通过。

避免"窗口来了才发现协议不过"这种浪费。
"""
import os
import subprocess

BASE = f"{_BASE}"
PY = f"{BASE}/venv/bin/python"

CASES = [
    ("A（三方，λ=16）", {}),
    ("A + 老化 0.2", {"AGING": "0.2"}),
    ("E 完整（FREEONLY 默认 1）", {}),
    ("E full_nofree", {"CERES_DM_FREEONLY": "0"}),
    ("E full_lat", {"CERES_DM_LAT": "1"}),
    ("B 共置", {"COLO_SPECS": "qa=data/qa_60.jsonl:60:6;wf=data/wf200.jsonl:200:6"}),
    ("D 14B", {"CERES_MODEL": "<MODEL_DIR>"}),
    ("宿主 dm（Ceres_sw）", {"CERES_SENTINEL_LENIENT": "1"}),
]

print(f"{'实验配置':<26}{'协议':>6}")
fails = []
for name, env_extra in CASES:
    env = dict(os.environ)
    env.update(env_extra)
    r = subprocess.run([PY, f"{BASE}/protocol_check.py"],
                       capture_output=True, text=True, env=env, cwd=BASE)
    ok = "协议检查通过" in r.stdout
    print(f"{name:<26}{'OK' if ok else 'FAIL':>6}")
    if not ok:
        fails.append((name, r.stdout[-200:]))

print()
if fails:
    print(f"{len(fails)} 项未通过：")
    for n, out in fails:
        print(" ", n)
        print("   ", out.replace("\n", " ")[:160])
else:
    print("全部通过——窗口来了可以直接开跑")
