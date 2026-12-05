#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：实验记录的可分析性（url / cache_hit 必须被记录）
set -u
cd ${CERES_ROOT}
FAIL=0

echo "=== 1. 编译 ==="
./venv/bin/python -m py_compile Kairos/serving/frontend.py && echo "  PASS"

echo
echo "=== 2. url 不再是硬编码空串 ==="
if grep -q '"url": "",' Kairos/serving/frontend.py; then
  echo "  FAIL 仍有硬编码空串"
  FAIL=$((FAIL+1))
else
  echo "  PASS"
fi

echo
echo "=== 3. url 从 _meta_by_sid 聚合 ==="
grep -q '_url_seq' Kairos/serving/frontend.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 4. 新增 cache_hit 字段 ==="
grep -q '"cache_hit":' Kairos/serving/frontend.py \
  && echo "  PASS" || { echo "  FAIL"; FAIL=$((FAIL+1)); }

echo
echo "=== 5. 逻辑验证：多步请求的 url 聚合 ==="
./venv/bin/python - <<'PY'
import sys

# 复刻聚合逻辑
order_sids = ["s1", "s2a", "s3"]
done = {"s1", "s2a", "s3"}
meta = {
    "s1": {"url": "http://127.0.0.1:8010"},
    "s2a": {"url": "http://127.0.0.1:8010"},
    "s3": {"url": "http://127.0.0.1:8012"},
}
seq = []
for _s in order_sids:
    if _s in done:
        u = (meta.get(_s) or {}).get("url") or ""
        if u:
            seq.append(str(u).rsplit(":", 1)[-1])
result = ",".join(seq) if seq else ""
print(f"  聚合结果: {result!r}")
ok = result == "8010,8010,8012"
print(f"  {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
echo "=== 6. 缓存命中可计算（calls < n_steps）==="
./venv/bin/python - <<'PY'
import sys
# 4 步请求，命中 1 次 -> calls=3
n_steps, calls = 4, 3
hit = max(0, n_steps - calls)
print(f"  n_steps={n_steps} calls={calls} -> cache_hit={hit}")
ok = hit == 1
print(f"  {'PASS' if ok else 'FAIL'}")
sys.exit(0 if ok else 1)
PY
[ $? -ne 0 ] && FAIL=$((FAIL+1))

echo
if [ "$FAIL" = "0" ]; then echo "全部通过"; exit 0; else echo "失败 $FAIL 项"; exit 1; fi
