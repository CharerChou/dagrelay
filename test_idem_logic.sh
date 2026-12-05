#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 单测：幂等跳过的判定条件（不启动引擎）
BASE=${CERES_ROOT}
E2E=$BASE/e2e
pass=0; fail=0
check () { if [ "$2" = "$3" ]; then echo "PASS  $1"; pass=$((pass+1));
           else echo "FAIL  $1 (want=$3 got=$2)"; fail=$((fail+1)); fi; }

mk () {  # $1=tag  $2=summary 内容
  mkdir -p "$E2E/$1"
  printf "%b" "$2" > "$E2E/$1/summary.txt"
}

should_skip () {  # $1=tag
  local TAG=$1 _prev
  _prev=$(ls -dt $E2E/${TAG}_* 2>/dev/null | sed -n 1p)
  if [ -n "$_prev" ] && grep -q "records=200 expected=200 done_ids=200" "$_prev/summary.txt" 2>/dev/null; then
    echo SKIP
  else
    echo RUN
  fi
}

# 1) 完整结果 -> 跳过
mk "Amin_parrot_16_r9_AAA" "records=200 expected=200 done_ids=200\nmean=1.0s\n"
check "完整结果应跳过" "$(should_skip Amin_parrot_16_r9)" SKIP

# 2) 结果不完整（records 不足）-> 重跑
mk "Amin_ayo_16_r9_BBB" "records=37 expected=200 done_ids=37\nmean=1.0s\n"
check "不完整结果应重跑" "$(should_skip Amin_ayo_16_r9)" RUN

# 3) 目录存在但没有 summary -> 重跑
mkdir -p "$E2E/Amin_ours_16_r9_CCC"
check "无 summary 应重跑" "$(should_skip Amin_ours_16_r9)" RUN

# 4) 完全没有目录 -> 重跑
check "无目录应重跑" "$(should_skip Amin_none_16_r9)" RUN

rm -rf "$E2E/Amin_parrot_16_r9_AAA" "$E2E/Amin_ayo_16_r9_BBB" "$E2E/Amin_ours_16_r9_CCC"
echo
echo "结果：通过 $pass，失败 $fail"
[ "$fail" -eq 0 ]
