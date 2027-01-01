import 'dart:convert';
import 'dart:io';

import 'app_version.dart';
import 'data_dir.dart';
import 'data_safety.dart';
import 'export_list_service.dart';
import 'ignore_service.dart';
import 'playlist_service.dart';
import 'settings_service.dart';
import 'trash_service.dart';
import 'app_log.dart';
import 'service_error.dart';

/// 标准备份：单 JSON 文件，含设置、忽略分组、导出清单、回收站记录、
/// 收藏与自建歌单（旧备份没有歌单字段，导入时按无歌单兼容）。
/// 不含回收站音频、扫描缓存、扫描历史。
/// 备份错误：只带错误码，文案由界面层映射。
class BackupException extends ServiceError {
  const BackupException(super.code, {this.rollbackComplete});

  /// 恢复失败时回滚是否完整：true=已还原到恢复前（或尚未做任何
  /// 更改），false=有部分未能还原，null=与恢复回滚无关。
  /// 界面据此如实提示，不得无条件声称已还原。
  final bool? rollbackComplete;
}

class BackupImportResult {
  /// 导入时逐条隔离丢弃的坏记录数（M19），界面可如实提示。
  final int droppedRecords;
  final int settingsApplied;
  final int ignoredCount;
  final int exportListsAdded;
  final int trashRecordsAdded;
  final int playlistsAdded;
  final int favoritesAdded;
  final ({String backupPath, String currentPath})? dataDirNote;
  BackupImportResult({
    this.droppedRecords = 0,
    required this.settingsApplied,
    required this.ignoredCount,
    required this.exportListsAdded,
    required this.trashRecordsAdded,
    this.playlistsAdded = 0,
    this.favoritesAdded = 0,
    this.dataDirNote,
  });
}

class BackupService {
  static const formatVersion = 1;

  /// 唯一文件名：精确到毫秒，同分钟连导不覆盖唯一旧备份（D8）；
  /// 落盘前还会按已存在文件再加序号兜底。
  static String fileNameFor(DateTime now) {
    String two(int v) => v.toString().padLeft(2, '0');
    final ms = now.millisecond.toString().padLeft(3, '0');
    return '清聆备份_${now.year}-${two(now.month)}-${two(now.day)}_'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}_$ms.json';
  }

  /// 组装备份内容（不落盘），便于测试。
  static Future<Map<String, dynamic>> buildBackup() async {
    final settings = await SettingsService.exportSettings();
    await IgnoreService.load();
    await DataDir.load();
    // 严格读（#5）：任一节损坏/加载失败就拒绝组装备份，
    // 不把缺节的备份冒充完整备份导出。
    if (IgnoreService.loadFailed) {
      throw const BackupException(ServiceErrorCode.backupReadFailed);
    }
    final List<ExportList> lists;
    try {
      lists = await ExportListService.loadAllStrict();
    } catch (e) {
      AppLog.error('backup build lists strict read failed', e);
      throw const BackupException(ServiceErrorCode.backupReadFailed);
    }
    await PlaylistService.load();
    if (PlaylistService.lastDecodeHadBad) {
      throw const BackupException(ServiceErrorCode.backupReadFailed);
    }
    final List<TrashRecord> trash;
    try {
      trash = await TrashService.loadLogStrict();
    } catch (e) {
      AppLog.error('backup build trash strict read failed', e);
      throw const BackupException(ServiceErrorCode.backupReadFailed);
    }
    String version = '';
    try {
      version = await AppVersion.get();
    } catch (e) {
      AppLog.warn('backup_service ignored error', e);
    }
    return {
      'app': 'qingling',
      'formatVersion': formatVersion,
      'exportedAt': DateTime.now().toIso8601String(),
      'appVersion': version,
      // 明示范围（D8）：只含记录与设置，不含回收站音频文件，
      // 换机恢复后回收站记录对应的音频不在新机上。
      'includesTrashAudio': false,
      'note': '本备份不含回收站音频文件，只含设置、歌单与各类记录',
      'settings': settings,
      'ignoredGroups': IgnoreService.ignored.value.toList(),
      'ignoredGroupLabels': {
        for (final e in IgnoreService.labels.value.entries)
          if (IgnoreService.ignored.value.contains(e.key)) e.key: e.value,
      },
      'dataDir': {
        'mode': DataDir.isCustom ? 'custom' : 'default',
        'path': DataDir.displayPath,
      },
      'exportLists': lists.map((e) => e.toJson()).toList(),
      'trashRecords': trash.map((e) => e.toJson()).toList(),
      'playlists': PlaylistService.playlists.value
          .map((e) => e.toJson())
          .toList(),
    };
  }

  /// 导出到数据目录/备份/，返回实际保存路径（展示用）。
  /// 唯一文件名不覆盖旧备份，校验写+回读哈希比对（D8）。
  static Future<String> exportBackup() =>
      DataOpQueue.run('backup.export', () async {
        await DataDir.load();
        await DataDir.ensureStructure();
        final data = await buildBackup();
        final content = jsonEncode(data);
        final name = await nextAvailableNameAsync(
          fileNameFor(DateTime.now()),
          (c) => DataDir.store.exists(DataDir.backupSub, c),
        );
        final ok = await DataDir.store.writeTextVerified(
          DataDir.backupSub,
          name,
          content,
        );
        if (!ok) {
          throw const BackupException(ServiceErrorCode.backupWriteFailed);
        }
        final back = await DataDir.store.readText(DataDir.backupSub, name);
        if (back == null || hashText(back) != hashText(content)) {
          throw const BackupException(ServiceErrorCode.backupVerifyFailed);
        }
        parseBackup(back);
        return '${DataDir.displayPath}/${DataDir.backupSub}/$name';
      });

  /// 数据目录/备份/ 下的备份文件名，新的在前。
  static Future<List<String>> listBackups() async {
    await DataDir.load();
    final entries = await DataDir.store.list(DataDir.backupSub);
    final names =
        entries.map((e) => e.name).where((n) => n.endsWith('.json')).toList()
          ..sort((a, b) => b.compareTo(a));
    return names;
  }

  static Future<String> readBackup(String name) async {
    final raw = await DataDir.store.readText(DataDir.backupSub, name);
    if (raw == null)
      throw const BackupException(ServiceErrorCode.backupReadFailed);
    return raw;
  }

  static Future<String> readBackupFile(String path) async {
    try {
      return await File(path).readAsString();
    } catch (e) {
      AppLog.error('backup_service read failed', e);
      throw const BackupException(ServiceErrorCode.backupReadFailed);
    }
  }

  /// 解析并校验备份内容。坏文件/版本过高抛 [BackupException]，不半导入。
  static Map<String, dynamic> parseBackup(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (e) {
      AppLog.warn('backup_service error', e);
      throw const BackupException(ServiceErrorCode.backupInvalid);
    }
    if (decoded is! Map)
      throw const BackupException(ServiceErrorCode.backupInvalid);
    final map = Map<String, dynamic>.from(decoded);
    if (map['app'] != 'qingling')
      throw const BackupException(ServiceErrorCode.backupNotQingLing);
    final v = map['formatVersion'];
    if (v is! int)
      throw const BackupException(ServiceErrorCode.backupMissingFormatVersion);
    if (v > formatVersion) {
      throw const BackupException(ServiceErrorCode.backupVersionTooHigh);
    }
    final settings = map['settings'];
    if (settings is! Map)
      throw const BackupException(ServiceErrorCode.backupMalformed);
    if (!SettingsService.validateSettings(settings)) {
      throw const BackupException(ServiceErrorCode.backupMalformed);
    }
    final ignored = map['ignoredGroups'];
    if (ignored != null &&
        (ignored is! List || ignored.any((e) => e is! String))) {
      throw const BackupException(ServiceErrorCode.backupMalformed);
    }
    final ignoredLabels = map['ignoredGroupLabels'];
    if (ignoredLabels != null &&
        (ignoredLabels is! Map ||
            ignoredLabels.entries.any(
              (e) => e.key is! String || e.value is! String,
            ))) {
      throw const BackupException(ServiceErrorCode.backupMalformed);
    }
    for (final key in ['exportLists', 'trashRecords', 'playlists']) {
      final val = map[key];
      if (val != null && val is! List) {
        throw const BackupException(ServiceErrorCode.backupMalformed);
      }
    }
    // 逐条隔离 + 语义校验（M19）：一条坏记录只丢那一条，
    // 不拖垮整份备份；丢弃数记入 _droppedRecords 透传界面。
    // 设置/忽略分组是整表语义，类型坏仍整份拒绝（上方已查）。
    var dropped = 0;
    if (ignored is List) {
      final deduped = ignored.cast<String>().toSet().toList();
      dropped += ignored.length - deduped.length;
      map['ignoredGroups'] = deduped;
    }
    // 回收站记录：语义校验（路径穿越/范围）+ trashName 唯一。
    final trashRaw = (map['trashRecords'] as List?) ?? [];
    final trashKept = <Map<String, dynamic>>[];
    final seenTrash = <String>{};
    for (final e in trashRaw) {
      if (e is! Map) {
        dropped++;
        continue;
      }
      final m = Map<String, dynamic>.from(e);
      if (!isValidTrashRecordMap(m)) {
        dropped++;
        continue;
      }
      final name = (m['trashPath'] as String).split('/').last;
      if (!seenTrash.add(name)) {
        dropped++;
        continue;
      }
      trashKept.add(m);
    }
    map['trashRecords'] = trashKept;
    // 导出清单：id 非空唯一、savedAt 可解析、歌曲路径合法。
    final listsRaw = (map['exportLists'] as List?) ?? [];
    final listsKept = <Map<String, dynamic>>[];
    final seenListIds = <String>{};
    for (final e in listsRaw) {
      if (e is! Map) {
        dropped++;
        continue;
      }
      final m = Map<String, dynamic>.from(e);
      final id = m['id'];
      final savedAt = m['savedAt'];
      if (id is! String ||
          id.isEmpty ||
          !seenListIds.add(id) ||
          savedAt is! String ||
          DateTime.tryParse(savedAt) == null ||
          (m['songs'] != null && m['songs'] is! List)) {
        dropped++;
        continue;
      }
      final songs = <Map<String, dynamic>>[];
      final seenSongPaths = <String>{};
      for (final se in (m['songs'] as List? ?? [])) {
        if (se is! Map) {
          dropped++;
          continue;
        }
        final sm = Map<String, dynamic>.from(se);
        final path = sm['path'];
        final dur = sm['durationMs'];
        final size = sm['sizeBytes'];
        if (path is! String ||
            path.isEmpty ||
            path.split('/').contains('..') ||
            (dur != null && (dur is! num || dur < 0)) ||
            (size != null && (size is! num || size < 0)) ||
            !seenSongPaths.add(path)) {
          dropped++;
          continue;
        }
        songs.add(sm);
      }
      m['songs'] = songs;
      listsKept.add(m);
    }
    map['exportLists'] = listsKept;
    // 歌单：id 非空唯一、条目路径非空去重、时长范围。
    final playlistsRaw = (map['playlists'] as List?) ?? [];
    final playlistsKept = <Map<String, dynamic>>[];
    final seenPlaylistIds = <String>{};
    for (final e in playlistsRaw) {
      if (e is! Map) {
        dropped++;
        continue;
      }
      final m = Map<String, dynamic>.from(e);
      final id = m['id'];
      if (id is! String ||
          id.isEmpty ||
          m['name'] is! String ||
          !seenPlaylistIds.add(id) ||
          (m['entries'] != null && m['entries'] is! List)) {
        dropped++;
        continue;
      }
      final entries = <Map<String, dynamic>>[];
      final seenEntryPaths = <String>{};
      for (final ee in (m['entries'] as List? ?? [])) {
        if (ee is! Map) {
          dropped++;
          continue;
        }
        final em = Map<String, dynamic>.from(ee);
        final path = em['path'];
        final dur = em['durationMs'];
        if (path is! String ||
            path.isEmpty ||
            (dur != null &&
                (dur is! num || dur < 0 || dur > 24 * 3600 * 1000)) ||
            !seenEntryPaths.add(path)) {
          dropped++;
          continue;
        }
        entries.add(em);
      }
      m['entries'] = entries;
      playlistsKept.add(m);
    }
    map['playlists'] = playlistsKept;
    map['_droppedRecords'] = dropped;
    return map;
  }

  /// 导入已校验的备份：设置与忽略分组覆盖，清单与回收站记录合并去重。
  ///
  /// 原子性（D8）：导入前先给五处状态拍快照，逐步应用并
  /// 验证，任一步失败用快照整体回滚再抛错，绝不虚报成功、
  /// 不留半导入状态。全局串行，与回收站/搬移互斥。
  static Future<BackupImportResult> importBackup(Map<String, dynamic> map) =>
      DataOpQueue.run('backup.import', () => _importBackup(map));

  static Future<BackupImportResult> _importBackup(
    Map<String, dynamic> map,
  ) async {
    // ---- 快照（任一快照失败在改动前中止）----
    await IgnoreService.load();
    await PlaylistService.load();
    final settingsSnapshot = await SettingsService.exportSettings();
    final ignoredSnapshot = {...IgnoreService.ignored.value};
    final labelsSnapshot = {...IgnoreService.labels.value};
    final List<ExportList> listsSnapshot;
    try {
      listsSnapshot = await ExportListService.loadAllStrict();
    } catch (e) {
      AppLog.error('backup import lists snapshot failed', e);
      throw const BackupException(
        ServiceErrorCode.backupImportFailed,
        rollbackComplete: true,
      );
    }
    final trashSnapshot = await TrashService.snapshotLogRaw();
    if (trashSnapshot == null) {
      // 快照阶段失败、尚未做任何更改。
      throw const BackupException(
        ServiceErrorCode.backupImportFailed,
        rollbackComplete: true,
      );
    }
    final playlistsSnapshot = [...PlaylistService.playlists.value];

    Future<bool> rollback() async {
      // 回滚尽力而为、逐项独立，单项失败不挡其余项；
      // 返回是否全部回滚成功，界面据此如实提示。
      var complete = true;
      try {
        await SettingsService.applySettings(settingsSnapshot);
      } catch (e) {
        complete = false;
        AppLog.error('backup rollback settings failed', e);
      }
      try {
        await IgnoreService.replaceAll(
          ignoredSnapshot,
          nextLabels: labelsSnapshot,
        );
      } catch (e) {
        complete = false;
        AppLog.error('backup rollback ignore failed', e);
      }
      try {
        await ExportListService.writeAll(listsSnapshot, force: true);
      } catch (e) {
        complete = false;
        AppLog.error('backup rollback lists failed', e);
      }
      try {
        if (!await TrashService.restoreLogRaw(trashSnapshot)) {
          complete = false;
          AppLog.error('backup rollback trash returned false');
        }
      } catch (e) {
        complete = false;
        AppLog.error('backup rollback trash failed', e);
      }
      try {
        await PlaylistService.replaceAllForBackup(playlistsSnapshot);
      } catch (e) {
        complete = false;
        AppLog.error('backup rollback playlists failed', e);
      }
      return complete;
    }

    try {
      final settings = Map<String, dynamic>.from(map['settings'] as Map);
      final applied = await SettingsService.applySettings(settings);
      final settingsBack = await SettingsService.exportSettings();
      for (final e in settings.entries) {
        if ('${settingsBack[e.key]}' != '${e.value}') {
          throw StateError('settings verify failed at ${e.key}');
        }
      }
      final ignored = ((map['ignoredGroups'] as List?) ?? [])
          .cast<String>()
          .toSet();
      final ignoredLabels = <String, String>{
        for (final e in ((map['ignoredGroupLabels'] as Map?) ?? {}).entries)
          if (e.key is String && e.value is String)
            e.key as String: e.value as String,
      };
      await IgnoreService.replaceAll(ignored, nextLabels: ignoredLabels);
      if (IgnoreService.ignored.value.length != ignored.length ||
          !IgnoreService.ignored.value.containsAll(ignored)) {
        throw StateError('ignored verify failed');
      }

      final incomingLists = ((map['exportLists'] as List?) ?? [])
          .map((e) => ExportList.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList();
      final knownIds = listsSnapshot.map((e) => e.id).toSet();
      final newLists = incomingLists
          .where((e) => !knownIds.contains(e.id))
          .toList();
      if (newLists.isNotEmpty) {
        final merged = [...listsSnapshot, ...newLists]
          ..sort((a, b) => b.savedAt.compareTo(a.savedAt));
        await ExportListService.writeAll(merged);
        final backIds = (await ExportListService.loadAll())
            .map((e) => e.id)
            .toSet();
        if (!newLists.every((e) => backIds.contains(e.id))) {
          throw StateError('export lists verify failed');
        }
      }

      final incomingTrash = ((map['trashRecords'] as List?) ?? [])
          .map((e) => TrashRecord.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList();
      final trashAdded = await TrashService.mergeRecords(incomingTrash);
      if (incomingTrash.isNotEmpty) {
        final backKeys = (await TrashService.loadLog())
            .map((r) => '${r.trashName}|${r.time.toIso8601String()}')
            .toSet();
        final validIncoming = incomingTrash
            .where((r) => isValidTrashRecordMap(r.toJson()))
            .toList();
        if (!validIncoming.every(
          (r) =>
              backKeys.contains('${r.trashName}|${r.time.toIso8601String()}'),
        )) {
          throw StateError('trash records verify failed');
        }
      }

      // 歌单合并：自建按 id 去重新增，我喜欢按路径并集；旧备份无此字段跳过。
      final incomingPlaylists = ((map['playlists'] as List?) ?? [])
          .map((e) => Playlist.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList();
      final playlistMerge = await PlaylistService.mergeImported(
        incomingPlaylists,
      );
      final backPlaylistIds = PlaylistService.playlists.value
          .map((e) => e.id)
          .toSet();
      if (!incomingPlaylists
          .where((e) => !e.isFavorites)
          .every((e) => backPlaylistIds.contains(e.id))) {
        throw StateError('playlists verify failed');
      }

      ({String backupPath, String currentPath})? dataDirNote;
      final dataDir = map['dataDir'];
      await DataDir.load();
      if (dataDir is Map && dataDir['path'] is String) {
        final path = dataDir['path'] as String;
        if (path != DataDir.displayPath) {
          dataDirNote = (backupPath: path, currentPath: DataDir.displayPath);
        }
      }
      return BackupImportResult(
        droppedRecords: (map['_droppedRecords'] as int?) ?? 0,
        settingsApplied: applied,
        ignoredCount: ignored.length,
        exportListsAdded: newLists.length,
        trashRecordsAdded: trashAdded,
        playlistsAdded: playlistMerge.playlistsAdded,
        favoritesAdded: playlistMerge.favoritesAdded,
        dataDirNote: dataDirNote,
      );
    } catch (e) {
      AppLog.error('backup import failed, rolling back', e);
      final complete = await rollback();
      throw BackupException(
        ServiceErrorCode.backupImportFailed,
        rollbackComplete: complete,
      );
    }
  }
}
