#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
cd ${CERES_ROOT}
./venv/bin/python add_preflight.py
echo
echo "=== 测试：GPU 不足时应立刻退出（不等 90 分钟）==="
start=$(date +%s)
timeout 40 bash experiments/run_all_final.sh A > /tmp/_pf.log 2>&1
code=$?
end=$(date +%s)
echo "  exit=$code  耗时=$((end-start))s"
echo "  输出:"
head -6 /tmp/_pf.log | sed 's/^/    /'
echo
if [ "$code" = "4" ] && [ $((end-start)) -lt 20 ]; then
  echo "  PASS（立刻退出，code=4）"
else
  echo "  FAIL（code=$code，耗时 $((end-start))s）"
fi
