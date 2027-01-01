#!/usr/bin/env bash
# 装机前闸门（定版）：analyze -> 全量测试（含不变量）-> 链路探针。
# 任一红停下，不带红装机。用法 tools/gate.sh [--build]
# --build 时闸门全过才构建；构建脚本反过来也会调本闸门，
# 用 QINGLING_GATE_PASSED 防递归。
set -euo pipefail
cd "$(dirname "$0")/.."
FLUTTER="$HOME/sdk/flutter-3.50.4/flutter/bin/flutter"
[ -x "$FLUTTER" ] || FLUTTER="$(command -v flutter)"
[ -n "$FLUTTER" ] || { echo "闸门：找不到 flutter，停" >&2; exit 1; }

echo "闸门 1/3 analyze lib test"
out="$("$FLUTTER" analyze lib test 2>&1)" || true
echo "$out" | tail -1
if echo "$out" | grep -qE ' (error|warning) •'; then
  echo "$out" | grep -E ' (error|warning) •' >&2
  echo "闸门：analyze 有 error/warning，停" >&2; exit 1
fi

echo "闸门 2/3 全量测试（含不变量）"
"$FLUTTER" test 2>&1 | tail -1

echo "闸门 3/3 链路探针"
tools/probe.sh

echo "闸门通过"
if [ "${1:-}" = "--build" ]; then
  QINGLING_GATE_PASSED=1 tools/build_apk.sh
fi
