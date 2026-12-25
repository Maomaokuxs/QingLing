import 'package:flutter/services.dart';

/// 原生 MethodChannel 集中定义：按职责拆分，通道名只在这里出现。
///
/// 原生侧对应 `NativeChannels.kt` 的同名常量与各通道处理文件
/// （ScanChannel / DeleteChannel / UpdateChannel / ShareChannel /
/// SystemChannel）。方法名与参数不变，只是通道归属按职责收拢。

/// 扫描：歌曲/LRC 查询、文件哈希、音频元数据与声学分析、媒体库入庫通知。
/// 原生回调 `scanProgress` 也走这条通道。
abstract final class ScanChannel {
  static const name = 'song_dedup/scan';
  static const channel = MethodChannel(name);
}

/// 删除：歌曲删除（MediaStore 确认）与 LRC 文件删除。
abstract final class DeleteChannel {
  static const name = 'song_dedup/delete';
  static const channel = MethodChannel(name);
}

/// 更新：原生 HTTP GET、APK 下载（回调 `downloadProgress`）、
/// 取消下载与调系统安装器。
abstract final class UpdateChannel {
  static const name = 'song_dedup/update';
  static const channel = MethodChannel(name);
}

/// 分享：系统分享文本（ACTION_SEND）。
abstract final class ShareChannel {
  static const name = 'song_dedup/share';
  static const channel = MethodChannel(name);
}

/// 系统能力：数据目录读写与目录选择、打开链接、Lyrico 外部编辑，
/// 以及调试广播触发扫描的原生回调 `startScan`。
abstract final class SystemChannel {
  static const name = 'song_dedup/system';
  static const channel = MethodChannel(name);
}
