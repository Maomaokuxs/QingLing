#!/usr/bin/env bash
# 返回键测试脚本：全组合枚举五层开关，断言一次返回只退一层。
# 用法 tools/back_key_test.sh（真机点按的脚本替代，MIUI 拒绝 adb 点按）
set -euo pipefail
cd "$(dirname "$0")/.."
FLUTTER="$HOME/sdk/flutter-3.50.4/flutter/bin/flutter"
[ -x "$FLUTTER" ] || FLUTTER="$(command -v flutter)"
[ -n "$FLUTTER" ] || { echo "返回键测试：找不到 flutter，停" >&2; exit 1; }
"$FLUTTER" test test/back_key_arbitration_test.dart
echo "返回键测试通过：全组合只退一层"
