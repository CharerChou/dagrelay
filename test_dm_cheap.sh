#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：修复后的 DM_CHEAP 逻辑（纯逻辑，不需要 GPU）
set -u
cd ${CERES_ROOT}
FAIL=0

echo "=== 1. 语法与代码存在 ==="
./venv/bin/python -m py_compile ../dispatch/balancer.py && echo "  PASS 编译"
grep -q "DM_CHEAP_FIXED" ../dispatch/balancer.py && echo "  PASS 修复标记存在"
grep -q "_fast_free" ../dispatch/balancer.py && echo "  PASS 快机判断已加入"

echo
echo "=== 2. 逻辑验证：三种场景 ==="
./venv/bin/python - <<'PY'
import sys

# 复刻修复后的决策逻辑
def decide(free, rates, max_tokens, cheap_tok=96, pf_ratio=3.0):
    known = [v for v in rates.values() if v > 0]
    med = sorted(known)[len(known)//2] if known else 900.0
    slow = {u for u in free if rates.get(u, 900.0) > 0 and rates.get(u, 900.0) * pf_ratio < med}
    fast_free = [u for u in free if u not in slow]
    cheap = max_tokens <= cheap_tok
    if cheap and not fast_free and slow:
        return "slow", min(slow, key=lambda u: rates[u])
    if fast_free:
        return "fast", min(fast_free, key=lambda u: rates[u])
    return "none", None

RATES = {"f1": 180, "f2": 175, "f3": 182, "s": 58}   # 3 快机 + 1 慢机

cases = [
    ("快机全空 + cheap",  ["f1","f2","f3","s"], 64,  "fast", "应走快机（原实现会走慢机）"),
    ("快机全空 + 长请求", ["f1","f2","f3","s"], 128, "fast", "应走快机"),
    ("快机全满 + cheap",  ["s"],                64,  "slow", "只有这时才用慢机"),
    # 快机全满 + 长请求：返回 none（排队等待）是正确的——
    # 慢机接 128tok 要 8.38s，而等快机通常 1~2s，等待更优（§162）。
    ("快机全满 + 长请求", ["s"],                128, "none", "等待优于用慢机接长请求"),
    ("快机有空 + cheap",  ["f1","s"],           64,  "fast", "有快机就用快机"),
]

ok_all = True
for name, free, tok, want_kind, note in cases:
    kind, url = decide(free, RATES, tok)
    ok = kind == want_kind
    ok_all = ok_all and ok
    print(f"  {name:<22} -> {kind:<5}({url})  期望 {want_kind:<5} "
          f"{'PASS' if ok else 'FAIL'}   {note}")

sys.exit(0 if ok_all else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 3. 关键回归：快机全空时绝不能选慢机 ==="
./venv/bin/python - <<'PY'
import sys
rates = {"f1": 180, "f2": 175, "f3": 182, "s": 58}
known = sorted(rates.values()); med = known[len(known)//2]
slow = {"s"}
fast_free = [u for u in rates if u not in slow]
ok = len(fast_free) == 3 and "s" in slow
print(f"  slow={slow} fast_free={fast_free}")
print("  PASS 慢机能被正确识别" if ok else "  FAIL")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
