import 'dart:convert';
import 'dart:io';

import 'app_version.dart';
import 'data_dir_service.dart';
import 'export_list_service.dart';
import 'ignore_service.dart';
import 'settings_service.dart';
import 'trash_service.dart';
import 'app_log.dart';

/// 标准备份：单 JSON 文件，含设置、忽略分组、导出清单、回收站记录。
/// 不含回收站音频、扫描缓存、扫描历史。
class BackupException implements Exception {
  final String message;
  BackupException(this.message);
  @override
  String toString() => message;
}

class BackupImportResult {
  final int settingsApplied;
  final int ignoredCount;
  final int exportListsAdded;
  final int trashRecordsAdded;
  final String? note;
  BackupImportResult({
    required this.settingsApplied,
    required this.ignoredCount,
    required this.exportListsAdded,
    required this.trashRecordsAdded,
    this.note,
  });
}

class BackupService {
  static const formatVersion = 1;

  static String fileNameFor(DateTime now) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '清聆备份_${now.year}-${two(now.month)}-${two(now.day)}_'
        '${two(now.hour)}${two(now.minute)}.json';
  }

  /// 组装备份内容（不落盘），便于测试。
  static Future<Map<String, dynamic>> buildBackup() async {
    final settings = await SettingsService.exportSettings();
    await IgnoreService.load();
    await DataDir.load();
    final lists = await ExportListService.loadAll();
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
    };
  }

  /// 导出到数据目录/备份/，返回实际保存路径（展示用）。
  static Future<String> exportBackup() async {
    await DataDir.load();
    await DataDir.ensureStructure();
    final data = await buildBackup();
    final name = fileNameFor(DateTime.now());
    final ok = await DataDir.store.writeText(
      DataDir.backupSub,
      name,
      jsonEncode(data),
    );
    if (!ok) throw BackupException('写入备份文件失败');
    final back = await DataDir.store.readText(DataDir.backupSub, name);
    if (back == null) throw BackupException('备份文件写入后校验失败');
    parseBackup(back);
    return '${DataDir.displayPath}/${DataDir.backupSub}/$name';
  }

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
    if (raw == null) throw BackupException('备份文件读取失败');
    return raw;
  }

  static Future<String> readBackupFile(String path) async {
    try {
      return await File(path).readAsString();
    } catch (e) { AppLog.warn('backup_service error', e);
      throw BackupException('备份文件读取失败');
    }
  }

  /// 解析并校验备份内容。坏文件/版本过高抛 [BackupException]，不半导入。
  static Map<String, dynamic> parseBackup(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (e) { AppLog.warn('backup_service error', e);
      throw BackupException('不是有效的备份文件');
    }
    if (decoded is! Map) throw BackupException('不是有效的备份文件');
    final map = Map<String, dynamic>.from(decoded);
    if (map['app'] != 'qingling') throw BackupException('不是清聆的备份文件');
    final v = map['formatVersion'];
    if (v is! int) throw BackupException('备份文件缺少格式版本号');
    if (v > formatVersion) {
      throw BackupException('备份文件版本过高，请先升级清聆');
    }
    final settings = map['settings'];
    if (settings is! Map) throw BackupException('备份文件结构不正确');
    if (!SettingsService.validateSettings(settings)) {
      throw BackupException('备份文件结构不正确');
    }
    final ignored = map['ignoredGroups'];
    if (ignored != null &&
        (ignored is! List || ignored.any((e) => e is! String))) {
      throw BackupException('备份文件结构不正确');
    }
    final ignoredLabels = map['ignoredGroupLabels'];
    if (ignoredLabels != null &&
        (ignoredLabels is! Map ||
            ignoredLabels.entries.any(
              (e) => e.key is! String || e.value is! String,
            ))) {
      throw BackupException('备份文件结构不正确');
    }
    for (final key in ['exportLists', 'trashRecords']) {
      final val = map[key];
      if (val != null && (val is! List || val.any((e) => e is! Map))) {
        throw BackupException('备份文件结构不正确');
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
    } catch (e) { AppLog.warn('backup_service error', e);
      throw BackupException('备份文件结构不正确');
    }
    return map;
  }

  /// 导入已校验的备份：设置与忽略分组覆盖，清单与回收站记录合并去重。
  static Future<BackupImportResult> importBackup(
    Map<String, dynamic> map,
  ) async {
    final settings = Map<String, dynamic>.from(map['settings'] as Map);
    final applied = await SettingsService.applySettings(settings);
    final ignored = ((map['ignoredGroups'] as List?) ?? [])
        .cast<String>()
        .toSet();
    final ignoredLabels = <String, String>{
      for (final e in ((map['ignoredGroupLabels'] as Map?) ?? {}).entries)
        if (e.key is String && e.value is String)
          e.key as String: e.value as String,
    };
    await IgnoreService.replaceAll(ignored, nextLabels: ignoredLabels);

    final incomingLists = ((map['exportLists'] as List?) ?? [])
        .map((e) => ExportList.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
    final existingLists = await ExportListService.loadAll();
    final knownIds = existingLists.map((e) => e.id).toSet();
    final newLists = incomingLists
        .where((e) => !knownIds.contains(e.id))
        .toList();
    if (newLists.isNotEmpty) {
      final merged = [...existingLists, ...newLists]
        ..sort((a, b) => b.savedAt.compareTo(a.savedAt));
      await ExportListService.writeAll(merged);
    }

    final incomingTrash = ((map['trashRecords'] as List?) ?? [])
        .map((e) => TrashRecord.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
    final trashAdded = await TrashService.mergeRecords(incomingTrash);

    String? note;
    final dataDir = map['dataDir'];
    await DataDir.load();
    if (dataDir is Map && dataDir['path'] is String) {
      final path = dataDir['path'] as String;
      if (path != DataDir.displayPath) {
        note = '备份中的数据目录为 $path，当前保持 ${DataDir.displayPath} 不变';
      }
    }
    return BackupImportResult(
      settingsApplied: applied,
      ignoredCount: ignored.length,
      exportListsAdded: newLists.length,
      trashRecordsAdded: trashAdded,
      note: note,
    );
  }
}
