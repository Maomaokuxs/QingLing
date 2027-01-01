import 'app_log.dart';
import 'native_channels.dart';

/// 系统分享（ACTION_SEND），用于导出清理报告等文本分享。
class ShareService {

  /// 拉起系统分享面板。返回 true 只代表面板已成功拉起
  /// （原生侧 startActivity 成功）；用户在面板里取消无法
  /// 感知。拉起失败（无可用应用/通道异常）返回 false，
  /// 通道未回值（null）按已拉起计，显式 false 才算失败。
  /// 调用方必须据此提示，不得静默当成功。
  static Future<bool> shareText(String text, {String title = '分享'}) async {
    try {
      final ok = await ShareChannel.channel.invokeMethod<bool>(
        'shareText',
        {'text': text, 'title': title},
      );
      return ok ?? false;
    } catch (e) {
      AppLog.error('share_service error', e);
      return false;
    }
  }
}
