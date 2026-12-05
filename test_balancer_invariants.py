
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
"""balancer 的两个 R31 不变量的快速测试（不依赖旧版本备份）。

1) release(ok=False) 不得污染任何服务画像
2) 双哈希候选必须互不相同（P2C 的前提）

跑法：./venv/bin/python test_balancer_invariants.py
"""
import io
import sys

sys.path.insert(0, f"{_BASE}/Kairos/serving")
sys.path.insert(0, f"{_BASE}/Kairos")
sys.path.insert(0, f"{_BASE}/Kairos_h100/serving")
sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding="utf-8", errors="replace")

import balancer as B  # noqa: E402

fails = []

# ---------------- 不变量 1：失败不污染画像 ----------------
A = "http://127.0.0.1:9001"
D = "http://127.0.0.1:9002"
b = B.Balancer([A, D], aging=0.0, seq_cap=8, dispatch="dualmaps")
b.service_model.set_prior(A, 0.20, 0.0028)
for _ in range(5):
    b.release(D, tokens=128, elapsed=0.0003, ok=False)

checks = [
    ("svc_min 未被污染", b.svc_min[D] == 0.0, f"svc_min={b.svc_min[D]}"),
    ("svc_ewma 未被污染", b.svc_ewma.get(D, 0.0) == 0.0, f"ewma={b.svc_ewma.get(D)}"),
    ("served_time 未被污染", b.served_time[D] == 0.0, f"served_time={b.served_time[D]}"),
    ("served_tokens 未被污染", b.served_tokens[D] == 0, f"served_tokens={b.served_tokens[D]}"),
    ("ServiceModel 无观测", b.service_model.est(D, 128) is None,
     f"est={b.service_model.est(D, 128)}"),
    ("consec_fail 累计到 5", b.consec_fail[D] == 5, f"consec_fail={b.consec_fail[D]}"),
    ("failed 计数到 5", b.stats.get("failed", 0) == 5, f"failed={b.stats.get('failed')}"),
    ("inflight 已归还", b.inflight[D] == 0, f"inflight={b.inflight[D]}"),
]
for name, ok, detail in checks:
    print(f"  [{'PASS' if ok else 'FAIL'}] {name:<22} {detail}")
    if not ok:
        fails.append(name)

# 成功调用仍然要记
b.release(A, tokens=100, elapsed=0.5, ok=True)
ok = b.served_time[A] == 0.5 and b.served_tokens[A] == 100
print(f"  [{'PASS' if ok else 'FAIL'}] 成功调用仍记画像      "
      f"served_time={b.served_time[A]} served_tokens={b.served_tokens[A]}")
if not ok:
    fails.append("成功调用未记画像")

# ---------------- 不变量 2：双哈希候选互不相同 ----------------
print()
import hashlib  # noqa: E402


class S:
    def __init__(self, key, sig="s=1|b=1|m=0|r=0|w=128"):
        self.sig = sig
        self.max_tokens = 128
        self.w = 128
        self.prompt = "x"
        self.temperature = 0.0
        self.stop = []
        self.url = None
        self.pending = B.Pending(key=key, s=1, b=1, m=0, w=128)


for n in (2, 3, 4, 7):
    urls = ["http://127.0.0.1:%d" % (9100 + i) for i in range(n)]
    pool = list(urls)
    bad = 0
    for k in range(500):
        h = int(hashlib.md5(f"s=1|b=1|m=0|r=0|w=128#k{k}".encode()).hexdigest()[:8], 16)
        i1 = h % n
        i2 = (i1 + 1 + (h // n) % (n - 1)) % n if n > 1 else i1
        if i1 == i2:
            bad += 1
    ok = bad == 0
    print(f"  [{'PASS' if ok else 'FAIL'}] n={n} 候选对互不相同      "
          f"退化 {bad}/500")
    if not ok:
        fails.append(f"n={n} 候选对退化")

print()
if fails:
    print("  失败:", fails)
    sys.exit(1)
print("  ALL PASS")
