import 'app_log.dart';
import 'native_channels.dart';

/// 系统分享（ACTION_SEND），用于导出清理报告等文本分享。
class ShareService {

  static Future<void> shareText(String text, {String title = '分享'}) async {
    try {
      await ShareChannel.channel.invokeMethod('shareText', {'text': text, 'title': title});
    } catch (e) { AppLog.warn('share_service error', e);
      // 分享失败静默忽略
    }
  }
}
