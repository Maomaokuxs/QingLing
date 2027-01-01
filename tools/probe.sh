#!/usr/bin/env bash
# 链路探针：跑浏览/竞速/歌词/排行相关测试组（同链路单测），
# 真实网络探针需同引擎脚本，见 docs/功能完整性与防回归.md。
set -eu
cd "$(dirname "$0")/.."
FLUTTER="$HOME/sdk/flutter-3.50.4/flutter/bin/flutter"
[ -x "$FLUTTER" ] || FLUTTER="$(command -v flutter)"
"$FLUTTER" test test/platform_search_test.dart test/rank_degrade_test.dart \
  test/online_test.dart test/invariants_test.dart 2>&1 | tail -1
echo "探针通过"
