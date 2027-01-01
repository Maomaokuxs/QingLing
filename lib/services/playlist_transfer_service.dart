import 'dart:convert';
import 'dart:io';

import '../models/song_file.dart';
import 'playlist_service.dart';

/// 歌单导入结果：解析出的歌单（已与曲库对齐）与跳过数。
class PlaylistImportResult {
  const PlaylistImportResult({required this.playlists, required this.skipped});
  final List<Playlist> playlists;
  final int skipped;
  int get songCount => playlists.fold(0, (sum, p) => sum + p.entries.length);
}

/// M3U8 导出结果：内容 + 实际导出数 + 跳过计数（M25：
/// 非本地条目 M3U8 无法表达，跳过必须计数告知，不静默丢歌）。
class PlaylistExportResult {
  const PlaylistExportResult({
    required this.content,
    required this.exported,
    required this.skippedNonLocal,
    required this.skippedInvalidPath,
  });
  final String content;
  final int exported;
  final int skippedNonLocal;
  final int skippedInvalidPath;
  int get skipped => skippedNonLocal + skippedInvalidPath;
}

/// 歌单导入导出：清聆 JSON（全部歌单往返）与 M3U8（单歌单通用）。
/// 导入时按路径、文件名、歌名+歌手依次与曲库对齐，换设备
/// 路径变了也能找回；对不齐且文件不存在的条目跳过并计数。
class PlaylistTransferService {
  static const formatTag = 'qingling-playlists';

  /// 全部歌单导出为清聆 JSON（含我喜欢）。
  static String exportJson(List<Playlist> playlists) =>
      const JsonEncoder.withIndent('  ').convert({
        'format': formatTag,
        'version': 1,
        'exportedAt': DateTime.now().toIso8601String(),
        'playlists': playlists.map((p) => p.toJson()).toList(),
      });

  /// 标签清洗（M25）：换行/控制字符替换为空格，避免歌单名、
  /// 歌手、标题里的换行拆出假条目/假指令行。
  static String sanitizeM3uLabel(String s) =>
      s.replaceAll(RegExp(r'[\u0000-\u001F\u007F]'), ' ').trim();

  /// 路径能否在 M3U8 中如实表达：含换行/控制字符或以 #
  /// 开头（会被解析成指令行）的路径无法表达，跳过计数。
  static bool isM3uPathRepresentable(String path) =>
      path.isNotEmpty &&
      !path.startsWith('#') &&
      !RegExp(r'[\u0000-\u001F\u007F]').hasMatch(path);

  /// 单个歌单导出为 M3U8：EXTINF 带时长与歌手-歌名，
  /// 路径写绝对路径，其他播放器也能认。非本地条目与
  /// 无法表达的路径跳过并计数。
  static PlaylistExportResult exportM3u8Detailed(Playlist playlist) {
    final b = StringBuffer()
      ..writeln('#EXTM3U')
      ..writeln('#PLAYLIST:${sanitizeM3uLabel(playlist.name)}');
    var exported = 0;
    var skippedNonLocal = 0;
    var skippedInvalidPath = 0;
    for (final e in playlist.entries) {
      if (e.isOnline) {
        skippedNonLocal++;
        continue;
      }
      if (!isM3uPathRepresentable(e.path)) {
        skippedInvalidPath++;
        continue;
      }
      final seconds = (e.durationMs / 1000).round();
      final label = sanitizeM3uLabel(
        [if (e.artist.isNotEmpty) e.artist, e.displayTitle].join(' - '),
      );
      b
        ..writeln('#EXTINF:$seconds,$label')
        ..writeln(e.path);
      exported++;
    }
    return PlaylistExportResult(
      content: b.toString(),
      exported: exported,
      skippedNonLocal: skippedNonLocal,
      skippedInvalidPath: skippedInvalidPath,
    );
  }

  static String exportM3u8(Playlist playlist) =>
      exportM3u8Detailed(playlist).content;

  static String _basename(String path) =>
      path.replaceAll('\\', '/').split('/').last;

  static String _stem(String name) {
    final dot = name.lastIndexOf('.');
    return (dot > 0 ? name.substring(0, dot) : name).toLowerCase().trim();
  }

  /// 条目与曲库对齐：精确路径 → 唯一文件名 → 歌名+歌手 →
  /// 文件名主干唯一匹配。返回对齐后的条目，对不齐返回原条目
  /// 由调用方按文件存在性决定去留。
  static PlaylistEntry? _align(
    PlaylistEntry entry,
    Map<String, SongFile> byPath,
    Map<String, List<SongFile>> byName,
    Map<String, List<SongFile>> byStem,
    Map<String, List<SongFile>> byTitleArtist,
  ) {
    final exact = byPath[entry.path];
    if (exact != null) return PlaylistEntry.fromSong(exact);
    final name = _basename(entry.path).toLowerCase();
    final sameName = byName[name] ?? const [];
    if (sameName.length == 1) return PlaylistEntry.fromSong(sameName.single);
    if (entry.title.isNotEmpty) {
      final key =
          '${entry.title.toLowerCase().trim()}|${entry.artist.toLowerCase().trim()}';
      final sameTitle = byTitleArtist[key] ?? const [];
      if (sameTitle.length == 1) {
        return PlaylistEntry.fromSong(sameTitle.single);
      }
      if (sameTitle.length > 1 && sameName.isNotEmpty) {
        for (final s in sameTitle) {
          if (_basename(s.path).toLowerCase() == name) {
            return PlaylistEntry.fromSong(s);
          }
        }
      }
    }
    final sameStem = byStem[_stem(name)] ?? const [];
    if (sameStem.length == 1) return PlaylistEntry.fromSong(sameStem.single);
    return null;
  }

  static Future<PlaylistImportResult> _alignAll(
    List<Playlist> incoming,
    List<SongFile> library,
  ) async {
    final byPath = {for (final s in library) s.path: s};
    final byName = <String, List<SongFile>>{};
    final byStem = <String, List<SongFile>>{};
    final byTitleArtist = <String, List<SongFile>>{};
    for (final s in library) {
      byName.putIfAbsent(_basename(s.path).toLowerCase(), () => []).add(s);
      byStem.putIfAbsent(_stem(_basename(s.path)), () => []).add(s);
      final title = (s.title.isEmpty ? s.displayName : s.title)
          .toLowerCase()
          .trim();
      byTitleArtist
          .putIfAbsent('$title|${s.artist.toLowerCase().trim()}', () => [])
          .add(s);
    }
    var skipped = 0;
    final playlists = <Playlist>[];
    for (final p in incoming) {
      final seen = <String>{};
      final entries = <PlaylistEntry>[];
      for (final e in p.entries) {
        // 在线歌不与曲库对齐、不查文件，原样保留快照往返。
        var aligned = e.isOnline
            ? e
            : _align(e, byPath, byName, byStem, byTitleArtist);
        if (aligned == null && e.path.startsWith('/')) {
          // 曲库没扫到但文件还在：保留原条目，播放走快照兜底。
          if (await File(e.path).exists()) aligned = e;
        }
        if (aligned == null) {
          skipped++;
          continue;
        }
        if (seen.add(aligned.path)) entries.add(aligned);
      }
      playlists.add(p.copyWith(entries: entries));
    }
    return PlaylistImportResult(playlists: playlists, skipped: skipped);
  }

  /// 解析清聆 JSON / 标准备份 JSON 里的歌单并与曲库对齐。
  /// 格式不对抛 [FormatException]。
  static Future<PlaylistImportResult> parseJson(
    String raw,
    List<SongFile> library,
  ) async {
    final decoded = jsonDecode(raw);
    final List rawList;
    if (decoded is Map && decoded['playlists'] is List) {
      rawList = decoded['playlists'] as List;
    } else if (decoded is List) {
      rawList = decoded;
    } else {
      throw const FormatException('不是歌单文件');
    }
    final playlists = <Playlist>[];
    for (final e in rawList) {
      if (e is! Map) throw const FormatException('歌单格式损坏');
      playlists.add(
        Playlist.fromJson(Map<String, dynamic>.from(e), tolerantEntries: true),
      );
    }
    if (playlists.isEmpty) throw const FormatException('文件里没有歌单');
    return _alignAll(playlists, library);
  }

  /// 解析 M3U/M3U8：#PLAYLIST 定歌单名（缺失用文件名），
  /// #EXTINF 取时长与歌手-歌名，相对路径按导入文件目录解析。
  static Future<PlaylistImportResult> parseM3u8(
    String raw,
    List<SongFile> library, {
    required String fallbackName,
    String? baseDir,
  }) async {
    var name = fallbackName;
    final entries = <PlaylistEntry>[];
    var pendingTitle = '';
    var pendingArtist = '';
    var pendingSeconds = 0;
    for (final line in raw.split(RegExp(r'\r?\n'))) {
      final text = line.trim();
      if (text.isEmpty) continue;
      if (text.startsWith('#PLAYLIST:')) {
        final n = text.substring(10).trim();
        if (n.isNotEmpty) name = n;
        continue;
      }
      if (text.startsWith('#EXTINF:')) {
        final body = text.substring(8);
        final comma = body.indexOf(',');
        pendingSeconds =
            int.tryParse(
              (comma >= 0 ? body.substring(0, comma) : body).trim(),
            ) ??
            0;
        final label = comma >= 0 ? body.substring(comma + 1).trim() : '';
        final dash = label.indexOf(' - ');
        if (dash > 0) {
          pendingArtist = label.substring(0, dash).trim();
          pendingTitle = label.substring(dash + 3).trim();
        } else {
          pendingArtist = '';
          pendingTitle = label;
        }
        continue;
      }
      if (text.startsWith('#')) continue;
      var path = text;
      if (path.startsWith('file://')) {
        path = Uri.tryParse(path)?.toFilePath() ?? path;
      } else if (!path.startsWith('/') &&
          !RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path) &&
          baseDir != null &&
          baseDir.isNotEmpty) {
        path = '$baseDir/$path';
      }
      entries.add(
        PlaylistEntry(
          path: path,
          title: pendingTitle,
          artist: pendingArtist,
          displayName: _basename(path),
          durationMs: pendingSeconds > 0 ? pendingSeconds * 1000 : 0,
          extension: _basename(path).contains('.')
              ? _basename(path).split('.').last.toLowerCase()
              : '',
        ),
      );
      pendingTitle = '';
      pendingArtist = '';
      pendingSeconds = 0;
    }
    if (entries.isEmpty) throw const FormatException('文件里没有歌曲');
    final playlist = Playlist(
      id: 'import_${DateTime.now().microsecondsSinceEpoch}',
      name: name,
      createdAt: DateTime.now(),
      entries: entries,
    );
    return _alignAll([playlist], library);
  }

  /// 按扩展名/内容分发解析。
  static Future<PlaylistImportResult> parseFile(
    String path,
    List<SongFile> library,
  ) async {
    final raw = await File(path).readAsString();
    final name = _basename(path);
    final lower = name.toLowerCase();
    if (lower.endsWith('.json') || raw.trimLeft().startsWith('{')) {
      return parseJson(raw, library);
    }
    final dir = path.contains('/')
        ? path.substring(0, path.lastIndexOf('/'))
        : null;
    return parseM3u8(
      raw,
      library,
      fallbackName: _stem(name).isEmpty
          ? '导入歌单'
          : name.substring(0, name.lastIndexOf('.')),
      baseDir: dir,
    );
  }
}
