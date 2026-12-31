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
  const BackupException(super.code);
}

class BackupImportResult {
  final int settingsApplied;
  final int ignoredCount;
  final int exportListsAdded;
  final int trashRecordsAdded;
  final int playlistsAdded;
  final int favoritesAdded;
  final ({String backupPath, String currentPath})? dataDirNote;
  BackupImportResult({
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
    final lists = await ExportListService.loadAll();
    await PlaylistService.load();
    final trash = await TrashService.loadLog();
    String version = '';
    try {
      version = await AppVersion.get();
    } catch (e) { AppLog.warn('backup_service ignored error', e); }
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
        final ok = await DataDir.store
            .writeTextVerified(DataDir.backupSub, name, content);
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
    if (raw == null) throw const BackupException(ServiceErrorCode.backupReadFailed);
    return raw;
  }

  static Future<String> readBackupFile(String path) async {
    try {
      return await File(path).readAsString();
    } catch (e) { AppLog.warn('backup_service error', e);
      throw const BackupException(ServiceErrorCode.backupReadFailed);
    }
  }

  /// 解析并校验备份内容。坏文件/版本过高抛 [BackupException]，不半导入。
  static Map<String, dynamic> parseBackup(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (e) { AppLog.warn('backup_service error', e);
      throw const BackupException(ServiceErrorCode.backupInvalid);
    }
    if (decoded is! Map) throw const BackupException(ServiceErrorCode.backupInvalid);
    final map = Map<String, dynamic>.from(decoded);
    if (map['app'] != 'qingling') throw const BackupException(ServiceErrorCode.backupNotQingLing);
    final v = map['formatVersion'];
    if (v is! int) throw const BackupException(ServiceErrorCode.backupMissingFormatVersion);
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
      if (val != null && (val is! List || val.any((e) => e is! Map))) {
        throw const BackupException(ServiceErrorCode.backupMalformed);
      }
    }
    // 清单与回收站记录逐条试解析，坏一条整份拒绝
    try {
      for (final e in (map['exportLists'] as List? ?? [])) {
        ExportList.fromJson(Map<String, dynamic>.from(e as Map));
      }
      for (final e in (map['trashRecords'] as List? ?? [])) {
        TrashRecord.fromJson(Map<String, dynamic>.from(e as Map));
      }
      for (final e in (map['playlists'] as List? ?? [])) {
        Playlist.fromJson(Map<String, dynamic>.from(e as Map));
      }
    } catch (e) { AppLog.warn('backup_service error', e);
      throw const BackupException(ServiceErrorCode.backupMalformed);
    }
    return map;
  }

  /// 导入已校验的备份：设置与忽略分组覆盖，清单与回收站记录合并去重。
  ///
  /// 原子性（D8）：导入前先给五处状态拍快照，逐步应用并
  /// 验证，任一步失败用快照整体回滚再抛错，绝不虚报成功、
  /// 不留半导入状态。全局串行，与回收站/搬移互斥。
  static Future<BackupImportResult> importBackup(
    Map<String, dynamic> map,
  ) =>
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
    final listsSnapshot = await ExportListService.loadAll();
    final trashSnapshot = await TrashService.snapshotLogRaw();
    if (trashSnapshot == null) {
      throw const BackupException(ServiceErrorCode.backupImportFailed);
    }
    final playlistsSnapshot = [...PlaylistService.playlists.value];

    Future<void> rollback() async {
      // 回滚尽力而为、逐项独立，单项失败不挡其余项。
      try {
        await SettingsService.applySettings(settingsSnapshot);
      } catch (e) {
        AppLog.warn('backup rollback settings failed', e);
      }
      try {
        await IgnoreService.replaceAll(ignoredSnapshot,
            nextLabels: labelsSnapshot);
      } catch (e) {
        AppLog.warn('backup rollback ignore failed', e);
      }
      try {
        await ExportListService.writeAll(listsSnapshot, force: true);
      } catch (e) {
        AppLog.warn('backup rollback lists failed', e);
      }
      try {
        await TrashService.restoreLogRaw(trashSnapshot);
      } catch (e) {
        AppLog.warn('backup rollback trash failed', e);
      }
      try {
        await PlaylistService.replaceAllForBackup(playlistsSnapshot);
      } catch (e) {
        AppLog.warn('backup rollback playlists failed', e);
      }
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
        final backIds =
            (await ExportListService.loadAll()).map((e) => e.id).toSet();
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
            .where((r) => isSafeStoreName(r.trashName))
            .toList();
        if (!validIncoming.every((r) =>
            backKeys.contains('${r.trashName}|${r.time.toIso8601String()}'))) {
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
      final backPlaylistIds =
          PlaylistService.playlists.value.map((e) => e.id).toSet();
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
        settingsApplied: applied,
        ignoredCount: ignored.length,
        exportListsAdded: newLists.length,
        trashRecordsAdded: trashAdded,
        playlistsAdded: playlistMerge.playlistsAdded,
        favoritesAdded: playlistMerge.favoritesAdded,
        dataDirNote: dataDirNote,
      );
    } catch (e) {
      AppLog.warn('backup import failed, rolling back', e);
      await rollback();
      if (e is BackupException) rethrow;
      throw const BackupException(ServiceErrorCode.backupImportFailed);
    }
  }
}
