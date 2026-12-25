import 'package:package_info_plus/package_info_plus.dart';

/// 应用版本与构建编号。
///
/// 构建编号（提交短码，构建时 --dart-define=BUILD_ID=xxxx 注入）只在
/// 内部用于同版本热修复比对，界面只显示版本号，不显示构建编号。
class AppVersion {
  static const buildId = String.fromEnvironment(
    'BUILD_ID',
    defaultValue: 'dev',
  );
  static Future<String>? _cached;
  static Future<String> get() {
    return _cached ??= PackageInfo.fromPlatform().then((i) => i.version);
  }

  /// 界面显示用：只有版本号。
  static Future<String> display() => get();
}
