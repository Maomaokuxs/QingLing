import 'package:permission_handler/permission_handler.dart';
import 'settings_service.dart';
import '../models/song_file.dart';
import 'data_dir.dart';
import 'app_log.dart';
import 'native_channels.dart';
import 'service_error.dart';

/// 一轮原生扫描的结果与完整性计数。
///
/// 盖完整章的判定在协调器：遍历走完、无目录读不了被跳过、
/// 每个发现文件都有结果（读到/明确过滤/失败计数）。
class ScanAllResult {
  final List<SongFile> songs;

  /// 遍历发现的音频文件总数。
  final int discovered;

  /// 读不了被跳过的目录数（隐藏/Android/.nomedia 明确跳过不计）。
  final int unreadableDirs;

  /// 读失败跳过的文件数（单个损坏可跳过计数，超阈值不盖章）。
  final int failedFiles;

  /// 明确过滤掉的文件数（无时长/短音频/扩展名/范围外）。
  final int filtered;

  const ScanAllResult(
    this.songs, {
    int? discovered,
    this.unreadableDirs = 0,
    this.failedFiles = 0,
    this.filtered = 0,
  }) : discovered = discovered ?? songs.length;

  /// 每个发现文件是否都有结果：读到 + 过滤 + 失败 = 发现总数。
  bool get accounted => songs.length + filtered + failedFiles == discovered;
}

/// 扫描范围为空（选了「以下目录」却没选任何目录）：
/// 入口直接拒绝，不扫成 0 首、不盖完整章。
class EmptyScanScopeError extends ServiceError {
  const EmptyScanScopeError() : super(ServiceErrorCode.scanScopeEmpty);
  @override
  String toString() => 'EmptyScanScopeError';
}

class AudioScanner {
  /// 范围是否为空：非全库且目录列表无一有效路径。
  static bool hasEmptyScope({
    required bool scanAllDirs,
    required List<String> scanDirs,
  }) => !scanAllDirs && scanDirs.every((d) => d.trim().isEmpty);

  /// 短音频纳入判定：无时长永不纳入；30 秒以下仅开关打开时纳入。
  static bool shouldIncludeDuration(int durationMs, bool includeShort) =>
      durationMs > 0 && (includeShort || durationMs >= 30000);

  /// 路径是否落在目录内（路径段边界，M16）：/Music 只命中
  /// /Music 与 /Music/...，不命中 /Music2/...。纯函数可测。
  static bool isPathInDir(String path, String dir) {
    var d = dir.trim();
    if (d.isEmpty) return false;
    while (d.length > 1 && d.endsWith('/')) {
      d = d.substring(0, d.length - 1);
    }
    if (d == '/') return path.startsWith('/');
    return path == d || path.startsWith('$d/');
  }

  static bool isPathInDirs(String path, List<String> dirs) =>
      dirs.any((d) => isPathInDir(path, d));

  /// 原生原始记录逐文件解析（M16）：一条脏记录（类型错、
  /// 缺路径、负数）只计 failed 跳过，绝不拖垮整轮；重复
  /// path 只留第一份、其余计 filtered；时长 0 明确过滤
  /// （M13）。返回 (歌曲, filtered 增量, failed 增量)。
  static ({List<SongFile> songs, int filtered, int failed}) parseNativeSongs(
    List<dynamic> raw, {
    Map<String, SongFile>? cachedSongs,
    bool includeShort = false,
  }) {
    const audioExts = {
      'mp3',
      'flac',
      'wav',
      'm4a',
      'aac',
      'ogg',
      'wma',
      'opus',
      'aiff',
      'mp2',
    };
    final result = <SongFile>[];
    final seenPaths = <String>{};
    var filtered = 0;
    var failed = 0;
    for (final item in raw) {
      try {
        if (item is! Map) {
          failed++;
          continue;
        }
        final m = Map<String, dynamic>.from(item);
        final path = m['path'];
        if (path is! String || path.isEmpty) {
          failed++;
          continue;
        }
        if (!seenPaths.add(path)) {
          filtered++; // 重复 path：只留第一份
          continue;
        }
        if (m['cached'] == true) {
          final cachedSong = cachedSongs?[path];
          if (cachedSong == null) {
            failed++;
          } else if (!shouldIncludeDuration(
            cachedSong.durationMs,
            includeShort,
          )) {
            filtered++;
          } else {
            result.add(cachedSong);
          }
          continue;
        }
        // 数值字段类型/范围校验：脏记录逐文件兜底。
        int? intField(String k) {
          final v = m[k];
          if (v == null) return 0;
          return v is num ? v.toInt() : null;
        }

        String? strField(String k) {
          final v = m[k];
          if (v == null) return '';
          return v is String ? v : null;
        }

        final duration = intField('duration');
        final size = intField('size');
        final bitrate = intField('bitrate');
        final dateModified = intField('dateModified');
        final id = intField('id');
        final title = strField('title');
        final artist = strField('artist');
        final album = strField('album');
        final displayNameRaw = strField('displayName');
        if (duration == null ||
            size == null ||
            bitrate == null ||
            dateModified == null ||
            id == null ||
            title == null ||
            artist == null ||
            album == null ||
            displayNameRaw == null ||
            size < 0 ||
            bitrate < 0) {
          failed++;
          continue;
        }
        if (!shouldIncludeDuration(duration, includeShort)) {
          filtered++;
          continue;
        }
        final displayName = displayNameRaw.isNotEmpty ? displayNameRaw : title;
        final ext = displayName.contains('.')
            ? displayName.split('.').last.toLowerCase()
            : (path.contains('.') ? path.split('.').last.toLowerCase() : 'mp3');
        if (!audioExts.contains(ext)) {
          filtered++;
          continue;
        }
        result.add(
          SongFile(
            id: id,
            path: path,
            displayName: displayName,
            title: title.trim(),
            artist: (artist.isEmpty ? '<unknown>' : artist).trim(),
            album: album.trim(),
            durationMs: duration,
            sizeBytes: size,
            extension: ext,
            realBitrateKbps: bitrate ~/ 1000,
            dateModified: dateModified,
          ),
        );
      } catch (e) {
        AppLog.warn('audio_scanner skip dirty record', e);
        failed++;
      }
    }
    return (songs: result, filtered: filtered, failed: failed);
  }

  /// [includeShort]：是否包含 30 秒以下的短音频（游戏 BGM、片段等）。
  /// 默认 false：短于 30 秒的不扫；扫描时弹框询问用户，选了才包含。
  ///
  /// [cachedSongs]：上次扫描缓存的全部文件（path → SongFile）。
  /// 传了它，原生层对 mtime+size 未变的文件跳过读元数据、只回 path
  /// （带 cached: true），这里直接用缓存的 SongFile，省掉十几秒。
  /// [onMediaProgress]：原生媒体扫描进度回调（阶段，0~1 的媒体扫描进度，
  /// 已处理数，总数）。阶段 walk=遍历目录（占大头），meta=读元数据。
  Future<ScanAllResult> scanAll({
    bool includeShort = false,
    // 扫描设置快照（M10）：调用方在扫描开始时捕获，全程用
    // 快照不读实时设置；null 时回退实时设置（旧调用兼容）。
    bool? scanAllDirs,
    List<String>? scanDirs,
    Map<String, SongFile>? cachedSongs,
    void Function(String stage, double fraction, int processed, int total)?
    onMediaProgress,
  }) async {
    // 空范围守卫（#13）：在请求权限/遍历之前拒绝，
    // 绝不把「没选目录」扫成 0 首完整结果。
    final effectiveAllDirs =
        scanAllDirs ?? SettingsService.scanAllDirsNotifier.value;
    final effectiveDirs = scanDirs ?? SettingsService.scanDirsNotifier.value;
    if (hasEmptyScope(scanAllDirs: effectiveAllDirs, scanDirs: effectiveDirs)) {
      throw const EmptyScanScopeError();
    }
    // 1. 请求权限 - 适配 Android 13+ READ_MEDIA_AUDIO 与旧版 READ_EXTERNAL_STORAGE
    Permission perm = Permission.audio;
    // permission_handler 的 Permission.audio 在 Android 13+ 对应 READ_MEDIA_AUDIO
    // 在旧版本自动映射到 READ_EXTERNAL_STORAGE
    var status = await perm.status;
    if (!status.isGranted) {
      status = await perm.request();
      // 部分ROM上 audio 权限被拒，尝试 storage
      if (!status.isGranted) {
        var s2 = await Permission.storage.request();
        if (!s2.isGranted && !status.isGranted) {
          throw const ServiceError(ServiceErrorCode.audioPermissionDenied);
        }
      }
    }

    // 权限已授予：重试旧回收站迁移（首次启动未授权时可能延后，
    // 授权后不必等下次启动）。旧目录为空时只是一次 list。
    await DataDir.migrateLegacyTrash();

    // 原生进度回调：querySongsFromFs 在后台线程处理文件时定期上报。
    if (onMediaProgress != null) {
      ScanChannel.channel.setMethodCallHandler((call) async {
        if (call.method == 'scanProgress') {
          if (call.arguments is! Map) return null;
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final stage = (args['stage'] as String?) ?? 'meta';
          final processed = (args['processed'] as num?)?.toInt() ?? 0;
          final total = (args['total'] as num?)?.toInt() ?? 0;
          final fraction = total <= 0
              ? 0.0
              : (processed / total).clamp(0.0, 1.0);
          onMediaProgress(stage, fraction, processed, total);
        }
        return null;
      });
    }

    // 2. 文件系统直扫（主路径）：对选中目录递归列文件，不依赖 MediaStore 枚举。
    // MediaStore 经常漏索引文件（经 MTP/adb 拷入的 (1)~(5) 副本），文件在磁盘上
    // 就一定能扫到。失败时回退到 MediaStore 查询。
    late final List<dynamic> raw;
    var discovered = 0;
    var unreadableDirs = 0;
    var failedFiles = 0;
    try {
      final allDirs = scanAllDirs ?? SettingsService.scanAllDirsNotifier.value;
      final dirs = allDirs
          ? <String>[]
          : List<String>.from(
              scanDirs ?? SettingsService.scanDirsNotifier.value,
            );
      // 缓存的 path → [dateModified, sizeBytes]，供原生跳过未变文件；
      // expectedTotal=上次扫描总数，供原生遍历时估算进度分母
      final cached = <String, List<int>>{};
      if (cachedSongs != null) {
        for (final e in cachedSongs.entries) {
          // mtime/size 未知的不给原生跳读：0 值会永久误命中（M15）。
          if (e.value.dateModified > 0 && e.value.sizeBytes > 0) {
            cached[e.key] = [e.value.dateModified, e.value.sizeBytes];
          }
        }
      }
      final res = await ScanChannel.channel.invokeMethod('querySongsFromFs', {
        'dirs': dirs,
        'cached': cached,
        'expectedTotal': cachedSongs?.length ?? 0,
      });
      if (res is! Map) throw const FormatException('scan result malformed');
      final m = Map<String, dynamic>.from(res);
      raw = (m['songs'] as List?) ?? const [];
      discovered = (m['discovered'] as num?)?.toInt() ?? raw.length;
      unreadableDirs = (m['unreadableDirs'] as num?)?.toInt() ?? 0;
      failedFiles = (m['failedFiles'] as num?)?.toInt() ?? 0;
    } catch (e) {
      AppLog.warn('audio_scanner error', e);
      // 回退：MediaStore 查询。回退路径无法证明遍历完整，
      // 记一个不可读目录使本轮不盖章、不覆盖上次完整结果。
      final fallback = await ScanChannel.channel.invokeMethod('querySongs');
      raw = fallback is List ? fallback : const [];
      discovered = raw.length;
      unreadableDirs = 1;
    } finally {
      // 进度回调只在本次扫描内有效，避免旧 handler 残留
      if (onMediaProgress != null) {
        ScanChannel.channel.setMethodCallHandler(null);
      }
    }
    final parsed = parseNativeSongs(
      raw,
      cachedSongs: cachedSongs,
      includeShort: includeShort,
    );
    failedFiles += parsed.failed;
    var filtered = parsed.filtered;
    var songs = parsed.songs;
    // 扫描范围过滤：全部目录 或 仅扫描勾选的目录（路径段
    // 边界匹配，M16）。文件系统直扫已按目录过滤，这里是
    // MediaStore 回退路径的保障。用扫描开始时的设置快照。
    final allDirs = scanAllDirs ?? SettingsService.scanAllDirsNotifier.value;
    if (!allDirs) {
      final dirs = scanDirs ?? SettingsService.scanDirsNotifier.value;
      final before = songs.length;
      songs = songs.where((s) => isPathInDirs(s.path, dirs)).toList();
      filtered += before - songs.length;
    }
    return ScanAllResult(
      songs,
      discovered: discovered,
      unreadableDirs: unreadableDirs,
      failedFiles: failedFiles,
      filtered: filtered,
    );
  }
}
