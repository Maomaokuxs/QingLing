import 'package:package_info_plus/package_info_plus.dart';

/// 应用版本与构建编号（提交短码，构建时 --dart-define=BUILD_ID=xxxx 注入）。
class AppVersion {
  static const buildId = String.fromEnvironment('BUILD_ID', defaultValue: 'dev');
  static Future<String>? _cached;
  static Future<String> get() {
    return _cached ??= PackageInfo.fromPlatform().then((i) => i.version);
  }
  static Future<String> display() async => '${await get()} ($buildId)';
}
