# 构建

arm64 release 测试包一律走防挂脚本，不要前台干等 `flutter build`：

```sh
tools/build_apk.sh          # BUILD_ID 缺省取 git 短提交号
tools/build_apk.sh f074797  # 或显式指定
```

原因：`flutter build` 多次在 APK 已生成、日志已打印
`Built build/app/outputs/flutter-apk/app-release.apk` 后命令不退出，
残留进程挂住，干等会拖到 SSH 约 20 分钟超时，看起来像构建卡死，
其实产物早已出好。

脚本做法：`timeout` 包裹构建并后台运行，每 5 秒轮询 APK 的
mtime 与日志里的 `Built` 行；出包即核对 SHA-256 与包内构建号
（`BUILD_ID` 编进 `libapp.so`），然后杀残留进程组收尾，
不等命令退出。构建失败或 960 秒超时则杀进程并打印日志尾部，
完整日志在 `/tmp/qingling-build.log`。

只打 arm64 单包（`--target-platform android-arm64`），
禁止 `--split-per-abi`（曾吃光内存）。装机前先确认手机解锁。
