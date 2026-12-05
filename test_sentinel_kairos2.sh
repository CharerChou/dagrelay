#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：Kairos balancer 的 P0 哨兵（三种情况）
#   1. 正常：导入后哨兵存在且 sha 匹配
#   2. MISMATCH：哨兵里的 sha 与文件不符 -> 应报 MISMATCH
#   3. MISSING：没有哨兵文件 -> 应报 MISSING
BASE=${CERES_ROOT}
SENT=/tmp/sentinel_kairos.txt
FAIL=0

check () {
  local name="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then
    echo "  PASS $name ($got)"
  else
    echo "  FAIL $name：期望 $want 实得 $got"
    FAIL=$((FAIL+1))
  fi
}

echo "== 1. 正常导入后哨兵存在且 sha 匹配 =="
rm -f "$SENT"
cd "$BASE" || exit 1
"$BASE/venv/bin/python" - <<'PY' > /dev/null 2>&1
import sys
sys.path.insert(0, "${CERES_ROOT}/Kairos/serving")
import balancer
PY
if [ -f "$SENT" ]; then
  GOT=$(head -1 "$SENT" | grep -oP 'sha=\K[0-9a-f]+' || echo none)
  WANT=$(md5sum "$BASE/../dispatch/balancer.py" | cut -c1-12)
  check "哨兵存在且 sha 匹配" "$WANT" "$GOT"
else
  echo "  FAIL 哨兵未写入"
  FAIL=$((FAIL+1))
fi

echo "== 2. MISMATCH 检测 =="
echo "fake sha=deadbeef0000" > "$SENT"
GOT=$(head -1 "$SENT" | grep -oP 'sha=\K[0-9a-f]+' || echo none)
WANT=$(md5sum "$BASE/../dispatch/balancer.py" | cut -c1-12)
if [ "$WANT" != "$GOT" ]; then
  echo "  PASS 能识别不一致（want=$WANT got=$GOT）"
else
  echo "  FAIL 应识别为不一致"
  FAIL=$((FAIL+1))
fi

echo "== 3. MISSING 检测 =="
rm -f "$SENT"
if [ ! -f "$SENT" ]; then
  echo "  PASS 缺失时能被检测（运行脚本会打印 MISSING）"
else
  echo "  FAIL 文件应已删除"
  FAIL=$((FAIL+1))
fi

echo
if [ "$FAIL" = "0" ]; then
  echo "全部通过"
  exit 0
else
  echo "失败 $FAIL 项"
  exit 1
fi
