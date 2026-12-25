import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

import 'app_version.dart';
import 'data_dir_service.dart';
import 'export_list_service.dart';
import 'ignore_service.dart';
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

  static const _boolKeys = [
    'fingerprint_enabled',
    'crosslingual_enabled',
    'include_short_songs',
    'spectral_enabled',
    'scan_all_dirs',
    'auto_scan',
    'update_check_on_startup',
  ];
  static const _intKeys = [
    'keep_best',
    'auto_scan_days',
    'trash_retention_days',
  ];
  static const _stringKeys = ['theme_mode', 'keep_rule', 'keep_dir'];
  static const _stringListKeys = ['scan_dirs'];

  /// 全部设置键的默认值，与 main.dart 各 notifier 初值一致。
  /// 设置只在用户改动时才落盘，导出必须把默认值也写出，
  /// 否则恢复时无值可覆盖、开关变不回去。
  static const defaultSettings = <String, dynamic>{
    'fingerprint_enabled': true,
    'crosslingual_enabled': false,
    'include_short_songs': false,
    'spectral_enabled': false,
    'scan_all_dirs': true,
    'auto_scan': false,
    'update_check_on_startup': true,
    'keep_best': 1,
    'auto_scan_days': 7,
    'trash_retention_days': 30,
    'theme_mode': 'system',
    'keep_rule': 'quality',
    'keep_dir': '',
    'scan_dirs': <String>[],
  };

  static String fileNameFor(DateTime now) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '清聆备份_${now.year}-${two(now.month)}-${two(now.day)}_'
        '${two(now.hour)}${two(now.minute)}.json';
  }

  /// 组装备份内容（不落盘），便于测试。
  static Future<Map<String, dynamic>> buildBackup() async {
    final prefs = await SharedPreferences.getInstance();
    final settings = <String, dynamic>{};
    for (final k in _boolKeys) {
      settings[k] = prefs.getBool(k) ?? defaultSettings[k];
    }
    for (final k in _intKeys) {
      settings[k] = prefs.getInt(k) ?? defaultSettings[k];
    }
    for (final k in _stringKeys) {
      settings[k] = prefs.getString(k) ?? defaultSettings[k];
    }
    for (final k in _stringListKeys) {
      settings[k] = prefs.getStringList(k) ?? defaultSettings[k];
    }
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
    for (final k in _boolKeys) {
      if (settings.containsKey(k) && settings[k] is! bool) {
        throw BackupException('备份文件结构不正确');
      }
    }
    for (final k in _intKeys) {
      if (settings.containsKey(k) && settings[k] is! int) {
        throw BackupException('备份文件结构不正确');
      }
    }
    for (final k in _stringKeys) {
      if (settings.containsKey(k) && settings[k] is! String) {
        throw BackupException('备份文件结构不正确');
      }
    }
    for (final k in _stringListKeys) {
      final val = settings[k];
      if (settings.containsKey(k) &&
          (val is! List || val.any((e) => e is! String))) {
        throw BackupException('备份文件结构不正确');
      }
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
    final prefs = await SharedPreferences.getInstance();
    final settings = Map<String, dynamic>.from(map['settings'] as Map);
    var applied = 0;
    // 全覆盖恢复：备份里缺失的键按默认值写回，
    // 旧版导出的空 settings 导入后也能把开关恢复为默认。
    for (final k in _boolKeys) {
      final v = settings[k] is bool
          ? settings[k] as bool
          : defaultSettings[k] as bool;
      await prefs.setBool(k, v);
      applied++;
    }
    for (final k in _intKeys) {
      final v = settings[k] is int
          ? settings[k] as int
          : defaultSettings[k] as int;
      await prefs.setInt(k, v);
      applied++;
    }
    for (final k in _stringKeys) {
      final v = settings[k] is String
          ? settings[k] as String
          : defaultSettings[k] as String;
      await prefs.setString(k, v);
      applied++;
    }
    for (final k in _stringListKeys) {
      final v = settings[k] is List
          ? (settings[k] as List).cast<String>()
          : (defaultSettings[k] as List).cast<String>();
      await prefs.setStringList(k, v);
      applied++;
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
