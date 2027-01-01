import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../models/duplicate_group.dart';
import '../models/song_file.dart';
import 'app_log.dart';
import 'data_dir.dart';
import 'data_safety.dart';

/// 一条导出的清单：导出当时重复组里的全部歌曲快照，
/// 或删除前自动保存的被删歌曲快照（[source] 为 'delete'）。
///
/// 用途是事后找回：删掉的歌进了回收站，还能从清单里按原路径恢复；
/// 回收站已清空的，提示无法恢复。只记录歌曲信息，不复制音频文件。
class ExportList {
  final String id;
  final DateTime savedAt;
  final List<SongFile> songs;

  /// 来源：'manual' 手动导出，'delete' 删除备份，
  /// 'delete-pending' 删除前先行保存、待删除结果定案。
  final String source;

  ExportList({
    required this.id,
    required this.savedAt,
    required this.songs,
    this.source = 'manual',
  });

  int get totalSize => songs.fold(0, (p, e) => p + e.sizeBytes);

  Map<String, dynamic> toJson() => {
    'id': id,
    'savedAt': savedAt.toIso8601String(),
    'songs': songs.map((s) => s.toJson()).toList(),
    'source': source,
  };

  factory ExportList.fromJson(Map<String, dynamic> j) => ExportList(
    id: j['id'] as String? ?? '',
    savedAt: DateTime.tryParse(j['savedAt'] as String? ?? '') ?? DateTime.now(),
    songs: (j['songs'] as List? ?? [])
        .map((e) {
          try {
            return SongFile.fromJson(Map<String, dynamic>.from(e as Map));
          } catch (e) { AppLog.warn('export_list_service error', e);
            return null;
          }
        })
        .whereType<SongFile>()
        .toList(),
    source: j['source'] as String? ?? 'manual',
  );
}

/// 清单列表服务：删除清单的统一入口（D7）。
///
/// 存在应用文档目录 export_lists.json，最新在前。只存歌曲信息
/// （路径、标题、歌手、大小、码率），不复制音频文件。
/// 删除流程必须先 [savePendingDelete] 并验证落盘，再删原文件，
/// 最后 [finalizePendingDelete] 按实际结果定案；文件损坏时
/// 保存抛错、拒绝覆盖历史，删除流程据此中止。
class ExportListService {
  static const _fileName = 'export_lists.json';
  static int _seq = 0;

  /// 单元测试覆盖存储目录的钩子；生产代码保持 null 走正常路径。
  static Future<Directory> Function()? testDir;

  static Future<File> _file() async {
    final dir = testDir != null
        ? await testDir!()
        : await getApplicationDocumentsDirectory();
    return File('${dir.path}/$_fileName');
  }

  static String _newId() =>
      '${DateTime.now().microsecondsSinceEpoch}_${_seq++}';

  /// 保存一条清单：取当前重复组里的全部歌曲。返回建好的记录。
  static Future<ExportList> save(List<DuplicateGroup> groups) {
    return saveSongs(groups.expand((g) => g.songs).toList());
  }

  /// 按歌曲列表保存一条清单。手动导出走 [save]；
  /// 删除备份请走 pending 两段式，不要删完才存。
  static Future<ExportList> saveSongs(
    List<SongFile> songs, {
    String source = 'manual',
  }) {
    return DataOpQueue.run('exportList.saveSongs', () async {
      final list = ExportList(
        id: _newId(),
        savedAt: DateTime.now(),
        songs: songs,
        source: source,
      );
      final all = await _readStrict();
      all.insert(0, list);
      await _write(all);
      return list;
    });
  }

  /// 手动导出记录保存（去重）：已有歌曲路径集合完全相同
  /// 的手动导出记录时直接复用、不再新增，分享取消后重试
  /// 或重复导出同一清单都不会堆重复记录。删除备份不参与
  /// 去重（来源不同、用途不同）。返回 (记录, 是否新建)。
  static Future<({ExportList list, bool created})> saveManualOnce(
    List<DuplicateGroup> groups,
  ) {
    return DataOpQueue.run('exportList.saveManualOnce', () async {
      final songs = groups.expand((g) => g.songs).toList();
      final key = (songs.map((s) => s.path).toList()..sort()).join('\n');
      final all = await _readStrict();
      for (final e in all) {
        if (e.source != 'manual') continue;
        final eKey = (e.songs.map((s) => s.path).toList()..sort()).join('\n');
        if (eKey == key) return (list: e, created: false);
      }
      final list = ExportList(
        id: _newId(),
        savedAt: DateTime.now(),
        songs: songs,
        source: 'manual',
      );
      all.insert(0, list);
      await _write(all);
      return (list: list, created: true);
    });
  }

  /// 删除前先行保存 pending 清单并回读验证：验证不过抛错，
  /// 调用方必须中止删除。返回的 id 供定案/取消。
  static Future<ExportList> savePendingDelete(List<SongFile> songs) async {
    final list = await saveSongs(songs, source: 'delete-pending');
    final back = await loadAll();
    if (!back.any((e) => e.id == list.id)) {
      throw StateError('pending delete list verify failed');
    }
    return list;
  }

  /// 删除定案：pending 只保留 [keepPaths]（确认删掉+未知），
  /// 来源转 'delete'；保留为空则整条移除（全取消/失败）。
  static Future<void> finalizePendingDelete(
      String id, Set<String> keepPaths) {
    return DataOpQueue.run('exportList.finalizePending', () async {
      final all = await _readStrict();
      final index = all.indexWhere((e) => e.id == id);
      if (index < 0) return;
      final pending = all[index];
      final kept =
          pending.songs.where((s) => keepPaths.contains(s.path)).toList();
      if (kept.isEmpty) {
        all.removeAt(index);
      } else {
        all[index] = ExportList(
          id: pending.id,
          savedAt: pending.savedAt,
          songs: kept,
          source: 'delete',
        );
      }
      await _write(all);
    });
  }

  /// 取消 pending 清单（删除未执行时）。
  static Future<void> cancelPendingDelete(String id) =>
      finalizePendingDelete(id, const {});

  /// 导出重复清单：文本格式
  static String buildText(List<DuplicateGroup> groups) {
    final buf = StringBuffer();
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    buf.writeln('清聆 重复清单');
    buf.writeln(
      '${now.year}-${two(now.month)}-${two(now.day)} ${two(now.hour)}:${two(now.minute)}',
    );
    buf.writeln('共 ${groups.length} 组重复');
    buf.writeln('---');
    for (final g in groups) {
      buf.writeln('[${g.reason}] ${g.songs.length} 个版本');
      for (final f in g.songs) {
        buf.writeln(
          '  ${f.displayName} | ${f.formattedBitrate} | ${f.formattedSize}',
        );
        buf.writeln('  ${f.path}');
      }
      buf.writeln('');
    }
    return buf.toString();
  }

  /// 导出重复清单：M3U 播放列表格式
  static String buildM3u(List<DuplicateGroup> groups) {
    final buf = StringBuffer();
    buf.writeln('#EXTM3U');
    for (final g in groups) {
      for (final f in g.songs) {
        final secs = (f.durationMs / 1000).round();
        buf.writeln('#EXTINF:$secs,${f.artist} - ${f.title}');
        buf.writeln(f.path);
      }
    }
    return buf.toString();
  }


  /// 全部清单，最新在前。文件不存在返回空；损坏时隔离副本
  /// 并返回空（备份等后台路径用），保存路径走严格读、
  /// 拒绝覆盖（D7）。界面展示请走 [loadAllStrict]，
  /// 免得把读取失败渲染成真空状态。
  static Future<List<ExportList>> loadAll() =>
      DataOpQueue.run('exportList.loadAll', () async {
        try {
          return await _readStrict();
        } on ExportListCorruptException {
          return <ExportList>[];
        }
      });

  /// 界面读：损坏抛 [ExportListCorruptException]（隔离副本
  /// 照常留存），调用方据此显示错误态+重试，不冒充空清单。
  static Future<List<ExportList>> loadAllStrict() =>
      DataOpQueue.run('exportList.loadAllStrict', _readStrict);

  /// [loadAllStrict] 的同义名：损坏/读取失败抛错，界面据此
  /// 显示错误态，不把失败装成「暂无记录」。
  static Future<List<ExportList>> loadAllOrThrow() =>
      DataOpQueue.run('exportList.loadAllOrThrow', _readStrict);

  /// 严格读：损坏抛 [ExportListCorruptException] 并隔离副本，
  /// 调用方（删除流程）据此中止，绝不覆盖历史清单。
  static Future<List<ExportList>> _readStrict() async {
    final f = await _file();
    if (!await f.exists()) return [];
    final String raw;
    try {
      raw = await f.readAsString();
    } catch (e) {
      AppLog.error('export_list_service read failed', e);
      throw const ExportListCorruptException();
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (e) {
      AppLog.error('export_list_service corrupt', e);
      await _quarantine(f, raw);
      throw const ExportListCorruptException();
    }
    // 新格式 {version:1, lists:[...]}；旧格式纯数组兼容读取
    final List rawList;
    if (decoded is List) {
      rawList = decoded;
    } else if (decoded is Map && decoded['lists'] is List) {
      rawList = decoded['lists'] as List;
    } else {
      await _quarantine(f, raw);
      throw const ExportListCorruptException();
    }
    final lists = rawList
        .map((e) {
          try {
            return ExportList.fromJson(Map<String, dynamic>.from(e as Map));
          } catch (e) {
            AppLog.warn('export_list_service skip bad entry', e);
            return null;
          }
        })
        .whereType<ExportList>()
        .toList();
    lists.sort((a, b) => b.savedAt.compareTo(a.savedAt));
    return lists;
  }

  static Future<void> _quarantine(File f, String raw) async {
    try {
      final name =
          'export_lists.corrupt-${hashText(raw).substring(0, 8)}.json';
      final dest = File('${f.parent.path}/$name');
      if (!await dest.exists()) {
        await dest.writeAsString(raw, flush: true);
        AppLog.error('export lists corrupt, quarantined as $name');
      }
    } catch (e) {
      AppLog.error('export_list_service quarantine failed', e);
    }
  }

  /// 备份恢复：整表写入清单记录。现有文件损坏时拒绝覆盖，
  /// [force] 仅供导入回滚恢复快照时使用。
  static Future<void> writeAll(List<ExportList> lists,
          {bool force = false}) =>
      DataOpQueue.run('exportList.writeAll', () async {
        if (!force) await _readStrict();
        await _write(lists);
      });

  /// 删除一条清单。损坏时抛错拒绝覆盖。
  static Future<void> delete(String id) =>
      DataOpQueue.run('exportList.delete', () async {
        final all = await _readStrict();
        all.removeWhere((e) => e.id == id);
        await _write(all);
      });

  /// 原子写 + 回读校验：临时文件重命名覆盖，写后读回
  /// 核对条数与 id 集合；失败抛错，调用方不得假装已保存。
  static Future<void> _write(List<ExportList> lists) async {
    final f = await _file();
    await f.parent.create(recursive: true);
    final type = await FileSystemEntity.type(f.path, followLinks: false);
    if (type == FileSystemEntityType.link ||
        type == FileSystemEntityType.directory) {
      throw StateError('export_lists is not a regular file');
    }
    final content = jsonEncode({
      'version': 1,
      'lists': lists.map((e) => e.toJson()).toList(),
    });
    final tmp = File(
        '${f.path}.tmp-${DateTime.now().microsecondsSinceEpoch}');
    try {
      await tmp.writeAsString(content, flush: true);
      await tmp.rename(f.path);
    } finally {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (e) {
        AppLog.warn('export_list_service tmp cleanup failed', e);
      }
    }
    final back = await _readStrict();
    final backIds = back.map((e) => e.id).toSet();
    if (back.length != lists.length ||
        !lists.every((e) => backIds.contains(e.id))) {
      throw StateError('export_lists write verify failed');
    }
  }

  /// 删除清单文本导出（统一入口，D7）：写到 数据目录/清单/，
  /// 唯一文件名 + 校验写，返回展示路径，失败返回 null。
  static Future<String?> exportDeleteListText(
      List<({String name, int size, String originalPath})> entries) {
    return DataOpQueue.run('exportList.exportText', () async {
      try {
        await DataDir.load();
        final store =
            testDir != null ? LocalDataStore(await testDir!()) : DataDir.store;
        await store.ensureStructure();
        final stamp = DateTime.now().microsecondsSinceEpoch;
        final name = await nextAvailableNameAsync(
          '清单_$stamp.txt',
          (c) => store.exists(DataDir.listSub, c),
        );
        final buf = StringBuffer();
        buf.writeln('清聆 删除清单 ${DateTime.now()}');
        buf.writeln('共 ${entries.length} 个文件');
        buf.writeln('---');
        for (final r in entries) {
          buf.writeln('${r.name} | ${r.size}B | ${r.originalPath}');
        }
        final ok = await store.writeTextVerified(
            DataDir.listSub, name, buf.toString());
        if (!ok) return null;
        return '${DataDir.displayPath}/${DataDir.listSub}/$name';
      } catch (e) {
        AppLog.error('export_list_service export text failed', e);
        return null;
      }
    });
  }
}

/// 清单文件损坏：保存被拒绝，历史清单不被覆盖。
class ExportListCorruptException implements Exception {
  const ExportListCorruptException();
  @override
  String toString() => 'ExportListCorruptException';
}
