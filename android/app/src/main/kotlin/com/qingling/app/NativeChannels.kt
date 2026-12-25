package com.qingling.app

/// 原生 MethodChannel 名集中定义：按职责拆分，通道名只在这里出现。
/// Dart 侧对应 lib/services/native_channels.dart 的同名类。
object NativeChannels {
    const val SCAN = "song_dedup/scan"
    const val DELETE = "song_dedup/delete"
    const val UPDATE = "song_dedup/update"
    const val SHARE = "song_dedup/share"
    const val SYSTEM = "song_dedup/system"
}
