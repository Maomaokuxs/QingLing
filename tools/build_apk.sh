#!/usr/bin/env bash
# 清聆 arm64 release 构建（防挂版）。
#
# 背景：flutter build 多次在 APK 已生成、日志已打印 Built 后
# 命令不退出（残留进程挂住），干等会拖到 SSH 超时（约 20 分钟）。
# 本脚本：timeout 包裹 + 后台运行 + 轮询 APK mtime 与日志 Built，
# 出包即核对哈希/构建号、杀残留进程组收尾，不等命令退出。
#
# 用法：tools/build_apk.sh [BUILD_ID]   # 缺省取 git 短提交号
# 退出码 0 = 产物核对通过；非 0 = 构建失败/超时，日志在
# /tmp/qingling-build.log。
set -u
cd "$(dirname "$0")/.." || exit 1

# 重构建必须过构建锁排队（同一时间只跑一个，防多聊天并行
# 编译吃满内存）。已在锁内（环境变量标记）则直接跑；
# 找不到构建锁直接失败，不静默裸跑。确需绕过时显式
# QINGLING_SKIP_BUILD_GUARD=1（仅限非用户电脑环境）。
if [ "${QINGLING_BUILD_GUARDED:-}" != "1" ] &&
   [ "${QINGLING_SKIP_BUILD_GUARD:-}" != "1" ]; then
  GUARD="$HOME/.local/bin/build-guard.sh"
  [ -x "$GUARD" ] || {
    echo "找不到构建锁 $GUARD，拒绝裸跑重构建" >&2
    echo "确需绕过：QINGLING_SKIP_BUILD_GUARD=1 $0 $*" >&2
    exit 1
  }
  QINGLING_BUILD_GUARDED=1 exec "$GUARD" qingling -- "$PWD/tools/build_apk.sh" "$@"
fi

# 装机前闸门：analyze+全量+探针全过才构建，失败拦装机。
# gate.sh --build 调用时已过闸门（QINGLING_GATE_PASSED=1）不重复跑；
# 确需绕过显式 QINGLING_SKIP_GATE=1（仅限排查构建本身）。
if [ "${QINGLING_GATE_PASSED:-}" != "1" ] &&
   [ "${QINGLING_SKIP_GATE:-}" != "1" ]; then
  tools/gate.sh || { echo "闸门未过，拒绝构建装机" >&2; exit 1; }
fi

BUILD_ID="${1:-$(git rev-parse --short HEAD)}"
APK="build/app/outputs/flutter-apk/app-release.apk"
LOG="/tmp/qingling-build.log"
FLUTTER="$HOME/sdk/flutter-3.50.4/flutter/bin/flutter"
[ -x "$FLUTTER" ] || FLUTTER="$(command -v flutter)"
[ -n "$FLUTTER" ] || { echo "找不到 flutter" >&2; exit 1; }

start=$(date +%s)
: >"$LOG"
echo "构建 BUILD_ID=$BUILD_ID 日志 $LOG"
# 不用 setsid：其父进程会先退出，轮询误判命令已结束，且子进程
# 继承 SSH 管道导致通道不关闭（挂住约 20 分钟的根因之一）。
# stdin 必须重定向，timeout 的 pid 即构建进程树根。
timeout --signal=TERM --kill-after=30 900 \
  "$FLUTTER" build apk --release --target-platform android-arm64 \
  --dart-define="BUILD_ID=$BUILD_ID" >"$LOG" 2>&1 </dev/null &
pid=$!

built=0
while :; do
  if [ -f "$APK" ] && [ "$(stat -c %Y "$APK")" -ge "$start" ] &&
     grep -q "Built $APK" "$LOG"; then
    built=1
    break
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    # 命令已退出：再确认一次产物（Built 可能刚落日志）。
    if [ -f "$APK" ] && [ "$(stat -c %Y "$APK")" -ge "$start" ] &&
       grep -q "Built $APK" "$LOG"; then
      built=1
    fi
    break
  fi
  if [ $(( $(date +%s) - start )) -gt 960 ]; then
    echo "构建超时（960s），杀残留进程" >&2
    break
  fi
  sleep 5
done

# 出包或超时都杀残留进程树，不等命令自己退出。
kill_tree() {
  local sig="$1" p="$2" c
  for c in $(pgrep -P "$p" 2>/dev/null); do kill_tree "$sig" "$c"; done
  kill -"$sig" "$p" 2>/dev/null
}
kill_tree TERM "$pid"
sleep 2
kill_tree KILL "$pid"

if [ "$built" != 1 ]; then
  echo "构建失败，日志尾部：" >&2
  tail -30 "$LOG" >&2
  exit 1
fi

# 核对产物：大小、SHA-256、包内构建号（BUILD_ID 编进 libapp.so）。
sha256sum "$APK"
stat -c 'APK %s 字节 mtime %y' "$APK"
python3 - "$APK" "$BUILD_ID" <<'PY'
import sys, zipfile
apk, build_id = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(apk) as z:
    names = [n for n in z.namelist() if n.endswith("libapp.so")]
    found = any(build_id.encode() in z.read(n) for n in names)
print(f"包内构建号 {build_id}: {'核对一致' if found else '未找到!'}")
sys.exit(0 if found else 1)
PY
