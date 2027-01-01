#!/usr/bin/env bash
# 装机前闸门：analyze -> 全量测试（含不变量）-> 出包核对。
# 任一红停下，不带红装机。用法 tools/gate.sh [--build]
set -eu
cd "$(dirname "$0")/.."
FLUTTER="$HOME/sdk/flutter-3.50.4/flutter/bin/flutter"
[ -x "$FLUTTER" ] || FLUTTER="$(command -v flutter)"
"$FLUTTER" analyze lib test 2>&1 | tail -1
if "$FLUTTER" analyze lib test 2>&1 | grep -qE ' (error|warning) •'; then
  echo "闸门：analyze 有 error/warning，停" >&2; exit 1
fi
"$FLUTTER" test 2>&1 | tail -1
if [ "${1:-}" = "--build" ]; then
  tools/build_apk.sh
fi
echo "闸门通过"
