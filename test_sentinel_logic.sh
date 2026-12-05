#!/bin/bash
# 单测：哨兵判定逻辑（三种情况）
#   A) 有 route 哨兵                        -> OK
#   B) 无 route、有 import、LENIENT=1       -> OK(lenient)
#   C) 都没有且 LENIENT=1                   -> FAIL（不能放过）
pass=0; fail=0
check () {
  local name="$1" want="$2" got="$3"
  if [ "$got" = "$want" ]; then echo "PASS  $name"; pass=$((pass+1));
  else echo "FAIL  $name (want=$want got=$got)"; fail=$((fail+1)); fi
}

decide () {  # $1=lenient  $2=route存在  $3=import存在
  local _lenient=$1 route=$2 imp=$3
  if [ "$_lenient" = "1" ] && [ "$route" = "0" ] && [ "$imp" = "1" ]; then
    echo "OK_LENIENT"
  elif [ "$route" = "1" ]; then
    echo "OK"
  else
    echo "FAIL"
  fi
}

check "A 有 route 哨兵"            OK           "$(decide 0 1 0)"
check "A' 有 route + lenient"      OK           "$(decide 1 1 1)"
check "B 无route+有import+lenient" OK_LENIENT   "$(decide 1 0 1)"
check "C 都没有 + lenient"          FAIL         "$(decide 1 0 0)"
check "C' 都没有 + 非 lenient"      FAIL         "$(decide 0 0 1)"

echo
echo "结果：通过 $pass，失败 $fail"
[ "$fail" -eq 0 ]
