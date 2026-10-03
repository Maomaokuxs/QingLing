import 'package:flutter/services.dart';

/// 音频指纹：基于声音内容的感知哈希（不是文件字节哈希）。
///
/// native 解码 3 段音频做分窗 FFT，提取 32 个对数频带的能量分布，
/// 每段 32 位、共 96 位，hex 编码（24 字符）。同一音频转不同格式/
/// 码率后频谱形状基本不变；不同歌曲的汉明距离接近随机（~48 位）。
class AcousticFingerprintService {
  static const _ch = MethodChannel('song_dedup/scanner');

  /// 计算音频指纹，失败返回 null。成功时为 24 位 hex（96 bit）。
  static Future<String?> fingerprint(int id, String path) async {
    try {
      final r =
          await _ch.invokeMethod('audioFingerprint', {'id': id, 'path': path});
      final m = Map<String, dynamic>.from(r as Map);
      final fp = m['fingerprint'] as String?;
      return (fp != null && fp.length == 24) ? fp : null;
    } catch (_) {
      return null;
    }
  }

  /// 两指纹的汉明距离（不同 bit 数）。输入非法返回 -1。
  static int hammingDistance(String a, String b) {
    if (a.length != 24 || b.length != 24) return -1;
    try {
      var x = BigInt.parse(a, radix: 16) ^ BigInt.parse(b, radix: 16);
      var n = 0;
      while (x != BigInt.zero) {
        if ((x & BigInt.one) == BigInt.one) n++;
        x = x >> 1;
      }
      return n;
    } catch (_) {
      return -1;
    }
  }

  /// 判同阈值：96 位中差异 <=10 位视为同一音频。
  static const int sameThreshold = 10;

  /// 稀疏阈值：两个指纹的并集置位 <12 位时（纯音/极简信号），
  /// 汉明距离天然偏小，改用严格阈值避免误判。
  static const int sparseThreshold = 2;
  static const int sparseUnionBits = 12;

  static bool isSameAudio(String a, String b) {
    final d = hammingDistance(a, b);
    if (d < 0) return false;
    // 并集置位数：稀疏信号用严格阈值
    BigInt? orValue;
    try {
      orValue = BigInt.parse(a, radix: 16) | BigInt.parse(b, radix: 16);
    } catch (_) {
      return false;
    }
    var unionBits = 0;
    var x = orValue;
    while (x != BigInt.zero) {
      if ((x & BigInt.one) == BigInt.one) unionBits++;
      x = x >> 1;
    }
    final threshold =
        unionBits < sparseUnionBits ? sparseThreshold : sameThreshold;
    return d <= threshold;
  }
}
