import 'dart:io';

import 'app_log.dart';
import 'data_dir.dart';
import 'data_safety.dart';
import 'delete_service.dart';
import 'native_channels.dart';

/// LRC 歌词文件模型
class LrcFile {
  final int id;
  final String path;
  final String displayName;
  final int sizeBytes;
  String contentHash = '';

  /// 同目录下有同名歌曲文件（播放时实际会读到的那份歌词）。
  bool hasSameNameSong = false;

  LrcFile({
    required this.id,
    required this.path,
    required this.displayName,
    required this.sizeBytes,
  });

  String get formattedSize {
    if (sizeBytes < 1024) return '$sizeBytes B';
    if (sizeBytes < 1024 * 1024) {
      return '${(sizeBytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(sizeBytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
}

/// LRC 歌词扫描与去重
class LrcScanner {
  /// 查询所有 .lrc 文件
  static Future<List<LrcFile>> scanAll() async {
    final List<dynamic> raw = await ScanChannel.channel.invokeMethod(
      'queryLrcFiles',
    );
    return raw
        .map((item) {
          final m = Map<String, dynamic>.from(item as Map);
          return LrcFile(
            id: (m['id'] as int?) ?? 0,
            path: (m['path'] as String?) ?? '',
            displayName: (m['displayName'] as String?) ?? '',
            sizeBytes: ((m['size'] as num?) ?? 0).toInt(),
          );
        })
        .where((f) => f.path.isNotEmpty)
        .toList();
  }

  /// 计算文件内容 SHA-256
  static Future<String> contentHash(LrcFile f) async {
    try {
      final r = await ScanChannel.channel
          .invokeMethod('fileContentHash', {'id': f.id, 'path': f.path})
          .timeout(const Duration(seconds: 15));
      return r as String? ?? '';
    } catch (e) {
      AppLog.warn('lrc_scanner error', e);
      return '';
    }
  }

  /// 常见音频扩展名（同名歌曲判定用）。
  static const audioExtensions = [
    'mp3',
    'flac',
    'm4a',
    'aac',
    'ogg',
    'opus',
    'wav',
    'wma',
    'ape',
    'alac',
  ];

  static String _dirOf(String path) {
    final i = path.lastIndexOf('/');
    return i < 0 ? '' : path.substring(0, i);
  }

  static String _baseOf(String path) {
    final name = path.split('/').last;
    final i = name.lastIndexOf('.');
    return i <= 0 ? name : name.substring(0, i);
  }

  /// 歌词与歌曲是否同目录同名（目录精确、主名不分大小写）。
  static bool isSameNameSong(String lrcPath, String songPath) =>
      _dirOf(lrcPath) == _dirOf(songPath) &&
      _baseOf(lrcPath).toLowerCase() == _baseOf(songPath).toLowerCase();

  /// 默认勾选：优先保留与歌曲同目录同名的 .lrc（多份都匹配就都保留，
  /// 删任何一份都会让对应歌曲没歌词）；没有匹配时保留第一份。
  /// 其余全部勾选待清理。
  static Set<String> defaultSelection(List<LrcFile> group) {
    if (group.length < 2) return {};
    final matched = group.where((f) => f.hasSameNameSong).toList();
    final keep = matched.isNotEmpty ? matched : [group.first];
    final keepPaths = keep.map((f) => f.path).toSet();
    return group
        .where((f) => !keepPaths.contains(f.path))
        .map((f) => f.path)
        .toSet();
  }

  /// 标记每份歌词同目录下是否有同名歌曲：先查已知曲库路径，
  /// 再查文件系统同目录同名音频（曲库未扫描时也不漏）。
  static Future<void> markSameNameSongs(
    List<LrcFile> files, {
    Iterable<String> songPaths = const [],
  }) async {
    final keys = <String>{
      for (final p in songPaths) '${_dirOf(p)}/${_baseOf(p).toLowerCase()}',
    };
    for (final f in files) {
      if (keys.contains('${_dirOf(f.path)}/${_baseOf(f.path).toLowerCase()}')) {
        f.hasSameNameSong = true;
        continue;
      }
      final dir = _dirOf(f.path);
      final base = _baseOf(f.path);
      for (final ext in audioExtensions) {
        if (await File('$dir/$base.$ext').exists() ||
            await File('$dir/$base.${ext.toUpperCase()}').exists()) {
          f.hasSameNameSong = true;
          break;
        }
      }
    }
  }

  /// 按内容哈希分组，返回有重复的组（>=2 个）
  static Future<List<List<LrcFile>>> findDuplicates({
    void Function(int done, int total)? onProgress,
    Iterable<String> songPaths = const [],
  }) async {
    final all = await scanAll();
    await markSameNameSongs(all, songPaths: songPaths);
    // 先按大小分组，大小唯一的直接跳过
    final bySize = <int, List<LrcFile>>{};
    for (final f in all) {
      bySize.putIfAbsent(f.sizeBytes, () => []).add(f);
    }
    final candidates = bySize.values
        .where((v) => v.length > 1)
        .expand((v) => v)
        .toList();
    // 对候选计算内容哈希
    final byHash = <String, List<LrcFile>>{};
    var done = 0;
    for (final f in candidates) {
      f.contentHash = await contentHash(f);
      if (f.contentHash.isNotEmpty) {
        byHash.putIfAbsent(f.contentHash, () => []).add(f);
      }
      done++;
      onProgress?.call(done, candidates.length);
    }
    return byHash.values.where((v) => v.length > 1).toList();
  }

  /// 单元测试注入数据目录路径；生产保持 null。
  static List<String>? testDataDirs;

  /// 结构化删除 LRC 原文件（D4/D5）：删除前身份核对
  /// （路径+大小+mtime，拒目录/符号链接/数据目录内），
  /// 删后逐个复查分类。原生抛错时绝不把全部当没删——
  /// 直删部分可能已删，靠复查还原；查不清的归 unknown，
  /// 调用方绝不能回滚其回收站备份。
  /// 原生侧标注（DeleteChannel.kt）：同歌曲删除，
  /// 取消/失败不区分、单 pendingResult 槽位，靠全局
  /// 串行队列与复查兜底。
  static Future<DeleteResult> deleteTargets(List<DeleteTarget> targets) =>
      DataOpQueue.run('lrc.deleteTargets', () async {
        final List<String> dataDirs;
        if (testDataDirs != null) {
          dataDirs = testDataDirs!;
        } else {
          await DataDir.load();
          final display = DataDir.displayPath;
          dataDirs = display.startsWith('/')
              ? [display]
              : ['/storage/emulated/0/$display', display];
        }
        final alreadyGone = <String>{};
        final refused = <String>{};
        final undecidable = <String>{};
        final proceed = <DeleteTarget>[];
        final seen = <String>{};
        for (final t in targets) {
          if (!seen.add(t.path)) continue;
          if (dataDirs.any((d) => isPathInside(t.path, d))) {
            refused.add(t.path);
            continue;
          }
          final check = await verifyIdentity(
            t.path,
            expectedSize: t.size,
            expectedMtimeMs: t.mtimeMs,
          );
          switch (check) {
            case IdentityCheck.ok:
              proceed.add(t);
            case IdentityCheck.missing:
              alreadyGone.add(t.path);
            case IdentityCheck.changed:
            case IdentityCheck.notRegularFile:
              refused.add(t.path);
            case IdentityCheck.unknown:
              undecidable.add(t.path);
          }
        }
        if (proceed.isEmpty) {
          return DeleteResult(
            deleted: alreadyGone,
            failed: refused,
            unknown: undecidable,
          );
        }
        var reported = <String>{};
        var hadError = false;
        try {
          final r = await DeleteChannel.channel
              .invokeMethod<List<dynamic>>('deleteLrcFiles', {
            'ids': proceed.map((t) => t.id).toList(),
            'paths': proceed.map((t) => t.path).toList(),
          });
          reported = (r ?? []).cast<String>().toSet();
        } catch (e) {
          AppLog.warn('lrc delete native error, verify by existence', e);
          hadError = true;
        }
        final existsAfter = <String, bool?>{};
        for (final t in proceed) {
          final check = await verifyIdentity(
            t.path,
            expectedSize: t.size,
            expectedMtimeMs: t.mtimeMs,
          );
          existsAfter[t.path] = switch (check) {
            IdentityCheck.missing => false,
            IdentityCheck.ok => true,
            _ => null,
          };
        }
        final classified = classifyDelete(
          targets: proceed.map((t) => t.path).toList(),
          reported: reported,
          existsAfter: existsAfter,
          hadError: hadError,
          viaSystemConfirm:
              proceed.where((t) => t.id > 0).map((t) => t.path).toSet(),
        );
        return DeleteResult(
          deleted: {...alreadyGone, ...classified.deleted},
          failed: {...refused, ...classified.failed},
          cancelled: classified.cancelled,
          unknown: {...undecidable, ...classified.unknown},
        );
      });

  /// 兼容旧调用：只返回确认删掉的路径。
  static Future<List<String>> deleteFiles(List<LrcFile> files) async {
    final result = await deleteTargets([
      for (final f in files)
        DeleteTarget(path: f.path, id: f.id, size: f.sizeBytes),
    ]);
    return result.deleted.toList();
  }
}
