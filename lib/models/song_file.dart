import 'dart:io';
import 'dart:math';

import '../services/spectral_analysis_service.dart';

/// 单个音频文件模型
class SongFile {
  final int id; // MediaStore id
  final String path; // data
  final String displayName;
  final String title;
  final String artist;
  final String album;
  final int durationMs;
  final int sizeBytes;
  final String extension; // mp3, flac...
  /// MediaStore DATE_MODIFIED（秒）。缓存有效性校验用：
  /// 直接 FileStat 走文件路径在 scoped storage 下可能无权限，
  /// 用 MediaStore 列代替。0 表示未知。
  final int dateModified;

  /// MediaStore 读到的真实码率（kbps），取不到时为 0
  final int realBitrateKbps;

  // ---- 在线歌曲（音源插件）----
  // 在线歌与本地歌共用同一模型进队列/歌单/收藏，靠 [isOnline]
  // 区分来源：path 用 online://<sourceId>/<onlineId> 作唯一键，
  // 播放前由音源解析出真实 URL 再交给引擎。本地歌这些字段全空。

  /// 音源 id（插件存储 id）；本地歌为空。
  final String? sourceId;

  /// 音源显示名（插件 platform）；本地歌为空。
  final String? sourceName;

  /// 歌曲在音源内的 id（插件媒体项 id 原样字符串化）。
  final String? onlineId;

  /// 在线封面图 URL；本地歌为空（封面走内嵌图）。
  final String? artworkUrl;

  /// 插件媒体项原始 JSON：后续 getMediaSource/getLyric 调用
  /// 必须把扩展字段原样传回插件，所以整项快照存这里。
  final String? rawJson;

  /// 已解析的播放 URL 缓存与请求头、解析时刻（毫秒）。
  /// URL 多数有时效，过期由播放层重新解析，不写进歌单快照。
  String? onlineUrl;
  Map<String, String>? onlineHeaders;
  int onlineUrlAtMs = 0;

  /// [onlineUrl] 是否由 http 直链升级 https 而来：升级后的
  /// 链接播放失败时，播放层可回退原 http 再试（明文兜底
  /// 已放行），而不是直接判死整首歌。
  bool onlineUrlUpgraded = false;

  bool get isOnline => sourceId != null && sourceId!.isNotEmpty;

  /// 在线歌唯一键 path 的拼法（队列/歌单/收藏共用）。
  static String onlinePath(String sourceId, String onlineId) =>
      'online://$sourceId/${Uri.encodeComponent(onlineId)}';

  // 计算得出
  late final int bitrateKbps; // 真实码率优先，取不到则按大小/时长估算
  late final int qualityScore; // 0-1000 分数越高音质越好
  late final String qualityLabel;

  /// 粗筛指纹：跳标签区后音频头/中/尾三段哈希（见 hash_worker_pool）。
  ///
  /// 注意：这是字节级哈希，不是声学指纹——转码或不同格式的同一首歌
  /// 哈希值完全不同。跨格式/不同语言同曲靠标题时长层与版本细分
  /// 声学指纹，不要把本指纹当作"声音相似"来用。
  String fingerprint = '';

  /// 全音频哈希：粗筛相同的候选才算，相同才判「文件内容一致」。
  String fullFingerprint = '';

  /// 是否无损（含 ALAC：m4a 容器但码率远超 AAC 上限时判定）。
  bool get isLosslessLike {
    final ext = extension.toLowerCase();
    if (const {'flac', 'wav', 'aiff', 'aif', 'alac', 'ape'}.contains(ext)) {
      return true;
    }
    // ALAC 在 .m4a 里：AAC 码率上限约 512kbps，超过即无损编码
    return ext == 'm4a' && bitrateKbps >= 512;
  }

  /// 频谱分析结果（假无损检测）：扫描后由 SimilarityService 填入，
  /// null = 未分析。只对无损格式分析。
  SpectralResult? spectral;

  /// 疑似假无损：无损格式 + 频谱截止明显低于奈奎斯特。
  /// 判定保守（比值 <0.85 才判假），边界不判。
  bool get isFakeLossless =>
      spectral != null &&
      SpectralAnalysisService.isLosslessExt(extension) &&
      spectral!.isFakeLossless;

  /// 有效音质分：假无损按估算的真实码率 + MP3 格式分重算，
  /// 不再享受无损格式加成；其余与 qualityScore 相同。
  /// 自动勾选与排序用这个分，qualityScore 只保留"标称"值。
  int get effectiveQualityScore {
    if (!isFakeLossless) return qualityScore;
    final est = spectral!.estimatedTrueBitrateKbps;
    final bitrateScore = min(400, (est / 320 * 400).round());
    return 200 + bitrateScore; // MP3 格式分 200
  }

  /// 有效音质标签：假无损按有效分重算标签。
  String get effectiveQualityLabel => _labelForScore(effectiveQualityScore);

  SongFile({
    required this.id,
    required this.path,
    required this.displayName,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationMs,
    required this.sizeBytes,
    required this.extension,
    this.realBitrateKbps = 0,
    this.dateModified = 0,
    this.sourceId,
    this.sourceName,
    this.onlineId,
    this.artworkUrl,
    this.rawJson,
    String? fingerprint,
    String? fullFingerprint,
  }) {
    bitrateKbps = realBitrateKbps > 0 ? realBitrateKbps : _estimateBitrate();
    final qs = _calcQualityScore();
    qualityScore = qs.score;
    qualityLabel = qs.label;
    if (fingerprint != null) this.fingerprint = fingerprint;
    if (fullFingerprint != null) this.fullFingerprint = fullFingerprint;
  }

  /// isolate 传输用：Dart isolate 消息不支持自定义对象，先转 Map
  Map<String, dynamic> toJson() => {
    'id': id,
    'path': path,
    'displayName': displayName,
    'title': title,
    'artist': artist,
    'album': album,
    'durationMs': durationMs,
    'sizeBytes': sizeBytes,
    'extension': extension,
    'realBitrateKbps': realBitrateKbps,
    'dateModified': dateModified,
    'fingerprint': fingerprint,
    'fullFingerprint': fullFingerprint,
    'spectralCutoffHz': spectral?.cutoffHz,
    'spectralSampleRate': spectral?.sampleRate,
    // 在线字段只在在线歌写出，旧版本读到多余键直接忽略，
    // 旧数据没有这些键也照常读（播放状态/备份双向兼容）。
    if (isOnline) ...{
      'sourceId': sourceId,
      'sourceName': sourceName,
      'onlineId': onlineId,
      'artworkUrl': artworkUrl,
      'rawJson': rawJson,
      'onlineUrl': onlineUrl,
      'onlineHeaders': onlineHeaders,
      'onlineUrlAtMs': onlineUrlAtMs,
      'onlineUrlUpgraded': onlineUrlUpgraded,
    },
  };

  factory SongFile.fromJson(Map<String, dynamic> j) {
    String str(String k) => j[k] is String ? j[k] as String : '';
    int num_(String k) => (j[k] as num?)?.toInt() ?? 0;
    final s = SongFile(
      id: num_('id'),
      path: str('path'),
      displayName: str('displayName'),
      title: str('title'),
      artist: str('artist'),
      album: str('album'),
      durationMs: num_('durationMs'),
      sizeBytes: num_('sizeBytes'),
      extension: str('extension'),
      realBitrateKbps: num_('realBitrateKbps'),
      dateModified: num_('dateModified'),
      sourceId: j['sourceId'] is String ? j['sourceId'] as String : null,
      sourceName: j['sourceName'] is String ? j['sourceName'] as String : null,
      onlineId: j['onlineId'] is String ? j['onlineId'] as String : null,
      artworkUrl: j['artworkUrl'] is String ? j['artworkUrl'] as String : null,
      rawJson: j['rawJson'] is String ? j['rawJson'] as String : null,
      fingerprint: j['fingerprint'] is String
          ? j['fingerprint'] as String
          : null,
      fullFingerprint: j['fullFingerprint'] is String
          ? j['fullFingerprint'] as String
          : null,
    );
    if (s.isOnline) {
      s.onlineUrl = j['onlineUrl'] is String ? j['onlineUrl'] as String : null;
      final headers = j['onlineHeaders'];
      if (headers is Map) {
        s.onlineHeaders = {
          for (final e in headers.entries)
            if (e.value is String) '${e.key}': e.value as String,
        };
      }
      s.onlineUrlAtMs = num_('onlineUrlAtMs');
      s.onlineUrlUpgraded = j['onlineUrlUpgraded'] == true;
    }
    final cutoff = (j['spectralCutoffHz'] as num?)?.toDouble();
    final sr = (j['spectralSampleRate'] as num?)?.toInt();
    if (cutoff != null && sr != null && cutoff > 0 && sr > 0) {
      s.spectral = SpectralResult(cutoffHz: cutoff, sampleRate: sr);
    }
    return s;
  }

  int _estimateBitrate() {
    if (durationMs <= 0 || sizeBytes <= 0) return 0;
    // bitrate (kbps) = size*8 / duration(s) /1000
    return (sizeBytes * 8 / (durationMs / 1000) / 1000).round();
  }

  ({int score, String label}) _calcQualityScore() {
    final ext = extension.toLowerCase();
    // 格式权重：无损 > opus（高效编码，128k 约当 MP3 256k）> aac/m4a
    // > mp3 > ogg/vorbis > wma。opus 不再垫底。
    int formatScore = switch (ext) {
      'flac' || 'alac' => 400,
      'wav' || 'aiff' || 'aif' => 390,
      'ape' => 380,
      'opus' => 270,
      'm4a' || 'aac' => 250,
      'mp3' => 200,
      'ogg' => 210,
      'wma' => 120,
      _ => 100,
    };
    if (isLosslessLike && formatScore < 400) formatScore = 400;

    // 码率权重 0-400：按编码效率折算满分码率——opus 192k、aac 256k、
    // mp3 320k 各自封顶；无损按码率线性给分但不盲目拉满：
    // 假无损（低码率源转 FLAC）文件码率通常 300-500k，得分压在
    // 真 320k MP3（600 分）上下，不再无条件压过真高码率；
    // 真无损 800k+ 仍明显领先。频谱检测开启时假无损另行降权
    // （effectiveQualityScore）。
    int br = bitrateKbps.clamp(0, 2000);
    int bitrateScore;
    if (isLosslessLike) {
      bitrateScore = min(400, (br * 0.45).round());
      formatScore = 380;
    } else {
      final fullAt = switch (ext) {
        'opus' => 192,
        'm4a' || 'aac' || 'ogg' => 256,
        _ => 320,
      };
      bitrateScore = min(400, (br / fullAt * 400).round());
    }

    int total = formatScore + bitrateScore; // 0 ~ 800

    return (score: total, label: _labelForScore(total));
  }

  static String _labelForScore(int total) {
    if (total >= 700) {
      return '无损';
    } else if (total >= 500) {
      return '高音质';
    } else if (total >= 350) {
      return '标准';
    } else {
      return '较差';
    }
  }

  String get formattedSize {
    if (sizeBytes < 1024) return '$sizeBytes B';
    if (sizeBytes < 1024 * 1024) {
      return '${(sizeBytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(sizeBytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  String get formattedDuration {
    final s = (durationMs / 1000).round();
    final m = s ~/ 60;
    final sec = s % 60;
    return '$m:${sec.toString().padLeft(2, '0')}';
  }

  String get formattedBitrate => bitrateKbps > 0 ? '${bitrateKbps}kbps' : '未知';

  /// 在线歌不查本地文件（path 是 online:// 键），视为存在；
  /// 是否还能播由音源解析结果决定，解析失败播放层跳过不崩。
  bool existsSync() => isOnline || File(path).existsSync();
}
