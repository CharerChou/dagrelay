#!/bin/bash
# 单测：run_trace_reuse.sh 里的引擎列表拼接（含空列表时不产生前导逗号）
fail=0
check () {
  local name="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then
    echo "PASS  $name"
  else
    echo "FAIL  $name"
    echo "      got : $got"
    echo "      want: $want"
    fail=$((fail+1))
  fi
}

build () {  # $1=N  $2=EXTRA
  local N=$1 EXTRA=$2 ENGINES=""
  ENGINES=$(for j in $(seq 0 $((N-1))); do printf "http://127.0.0.1:%d," $((8010+j)); done | sed 's/,$//')
  if [ -n "$EXTRA" ]; then
    if [ -n "$ENGINES" ]; then
      ENGINES="$ENGINES,$EXTRA"
    else
      ENGINES="$EXTRA"
    fi
  fi
  echo "$ENGINES"
}

check "N=4 + 隧道 → 5 个" \
  "$(build 4 http://127.0.0.1:18010)" \
  "http://127.0.0.1:8010,http://127.0.0.1:8011,http://127.0.0.1:8012,http://127.0.0.1:8013,http://127.0.0.1:18010"

check "N=0 + 隧道 → 只有隧道（无前导逗号）" \
  "$(build 0 http://127.0.0.1:18010)" \
  "http://127.0.0.1:18010"

check "N=2 + 隧道 → 3 个" \
  "$(build 2 http://127.0.0.1:18010)" \
  "http://127.0.0.1:8010,http://127.0.0.1:8011,http://127.0.0.1:18010"

check "N=4 无隧道 → 4 个" \
  "$(build 4 "")" \
  "http://127.0.0.1:8010,http://127.0.0.1:8011,http://127.0.0.1:8012,http://127.0.0.1:8013"

echo
if [ "$fail" -eq 0 ]; then echo "全部通过"; else echo "$fail 项失败"; fi
exit $fail
