#!/bin/bash
CERES_ROOT="${CERES_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
# 自检：项目根目录不得有与 Python 标准库同名的 .py
# 起因：2026-11-30 我上传了 ast.py，导致引擎启动时 import ast 加载到它而崩溃
set -u
cd ${CERES_ROOT}

PY=./venv/bin/python
[ -x "$PY" ] || PY=$(command -v python3)

BAD=$($PY - <<'PYEOF'
import os
import sys
std = set(sys.stdlib_module_names)
bad = []
for f in os.listdir("."):
    if f.endswith(".py") and f[:-3] in std:
        bad.append(f)
print(" ".join(sorted(bad)))
PYEOF
)

if [ -z "$BAD" ]; then
  echo "  PASS（无重名）"
  exit 0
else
  echo "  FAIL 发现与标准库重名的脚本: $BAD"
  echo "       这些文件会让 import 加载到错误模块（引擎启动会崩）"
  exit 1
fi
