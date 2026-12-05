#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：慢机探测函数能返回数字。
# 慢机跑在 node-1（8014）。本机若不是 node-1 且没有本地慢机，则 SKIP。
BASE=${CERES_ROOT}

# 找一个可达的慢机
URL=""
for u in "http://127.0.0.1:8014" "http://127.0.0.1:18010"; do
  if curl -s -m 3 "$u/health" > /dev/null 2>&1; then URL="$u"; break; fi
done

if [ -z "$URL" ]; then
  # 本机没有 -> 试着委托给 node-1 跑整个测试
  if ssh -o BatchMode=yes -o ConnectTimeout=5 <SERVER_IP> 'curl -s -m 3 http://127.0.0.1:8014/health' 2>/dev/null | grep -q ok; then
    echo "本机无慢机，改在 node-1 上验证"
    ssh -o BatchMode=yes <SERVER_IP> "bash $BASE/test_slow_probe.sh" 2>&1 | sed 's/^/  /'
    exit $?
  fi
  echo "SKIP 慢机不可达（本机与 node-1 都没有）"
  exit 0
fi

v=$("$BASE/venv/bin/python" - "$URL" <<'PYEOF' 2>/dev/null || echo "NA"
import json, sys, time, urllib.request
url = sys.argv[1]
body = json.dumps({"prompt": "Say OK", "max_tokens": 4, "temperature": 0}).encode()
req = urllib.request.Request(url.rstrip("/") + "/generate", data=body,
                             headers={"Content-Type": "application/json"})
t0 = time.time()
try:
    with urllib.request.urlopen(req, timeout=180) as r:
        r.read()
    print("%.2f" % (time.time() - t0))
except Exception:
    print("NA")
PYEOF
)

echo "探测结果: $v  ($URL)"

python3 - "$v" <<'PY'
import sys
v = sys.argv[1]
try:
    x = float(v)
except ValueError:
    print("FAIL 探测没返回数字:", v); sys.exit(1)
if 0.1 <= x <= 120:
    print("PASS 慢机耗时 %.2fs 在合理区间" % x)
else:
    print("WARN 慢机耗时 %.2fs 超出 0.1~120s" % x)
PY
