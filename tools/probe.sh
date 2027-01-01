#!/usr/bin/env bash
# 链路探针：浏览/排行降级/解析竞速/歌词/不变量相关测试组。
# 真实网络探针需同引擎同链路脚本，见 docs/功能完整性与防回归.md。
set -euo pipefail
cd "$(dirname "$0")/.."
FLUTTER="$HOME/sdk/flutter-3.50.4/flutter/bin/flutter"
[ -x "$FLUTTER" ] || FLUTTER="$(command -v flutter)"
"$FLUTTER" test test/platform_search_test.dart test/rank_degrade_test.dart \
  test/online_test.dart test/invariants_test.dart 2>&1 | tail -1
echo "探针通过"
