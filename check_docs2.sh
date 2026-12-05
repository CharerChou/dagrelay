#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 三份文档的一致性检查（修正版：避免 grep -c 返回多行的算术错误）
cd ${CERES_ROOT}

# SKIP_IF_MISSING：文档只在主开发节点维护。
# 实验节点（node-1）没有这些文档，检查应跳过而不是失败。
_have=0
for _f in TARGET_TABLE.md Kairos/docs/四模块机制与总贡献拆解.md \
          Kairos/docs/系统详解-四模块与数据流.md; do
  [ -f "$_f" ] && _have=$((_have+1))
done
if [ "$_have" -eq 0 ]; then
  echo "  SKIP 本节点未维护主文档（实验节点）"
  exit 0
fi

cnt () {  # $1=file $2=kw
  local f="$1" k="$2" n
  [ -f "$f" ] || { echo 0; return; }
  n=$(grep -c "$k" "$f" 2>/dev/null | head -1)
  echo "${n:-0}"
}

echo "======================================================================"
echo "三份主文档 × P1~P9 覆盖"
echo "======================================================================"
echo
printf "  %-40s %-8s\n" "文档" "行数"
printf "  %-40s %-8s\n" "----------------------------------------" "--------"
for f in TARGET_TABLE.md Kairos/docs/四模块机制与总贡献拆解.md \
         Kairos/docs/系统详解-四模块与数据流.md; do
  [ -f "$f" ] || continue
  printf "  %-40s %-8s\n" "$(basename "$f")" "$(wc -l < "$f")"
done

echo
echo "=== 关键概念覆盖（数字为出现次数）==="
printf "  %-24s %-7s %-7s %-7s\n" "概念" "TARGET" "拆解" "详解"
printf "  %-24s %-7s %-7s %-7s\n" "------------------------" "------" "------" "------"
T=TARGET_TABLE.md
D=Kairos/docs/四模块机制与总贡献拆解.md
S=Kairos/docs/系统详解-四模块与数据流.md
for kw in "ServiceModel" "有效工作量" "关键路径" "层宽" "单一" "置信度" "P1" "P9" "BASE" "待测"; do
  printf "  %-24s %-7s %-7s %-7s\n" "$kw" "$(cnt "$T" "$kw")" "$(cnt "$D" "$kw")" "$(cnt "$S" "$kw")"
done

echo
echo "=== 是否把"重构效果"写成"实测结果" ==="
bad=0
for f in "$T" "$S"; do
  m=$(grep -E 'P1[~-]P9.*(改善|提升)[0-9]' "$f" 2>/dev/null | wc -l)
  bad=$((bad + m))
done
if [ "$bad" -eq 0 ]; then
  echo "  PASS 未发现把重构效果写成具体数字"
else
  echo "  WARN 有 $bad 处可疑表述"
fi

echo
echo "=== 三份文档都声明了"未验证" ==="
for f in "$T" "$D" "$S"; do
  n=$(cnt "$f" "待测\|未验证\|未测")
  printf "  %-40s %s 处\n" "$(basename "$f")" "$n"
done
