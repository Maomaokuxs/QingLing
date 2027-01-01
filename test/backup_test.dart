import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/services/backup_service.dart';
import 'package:song_dedup/services/data_dir.dart';
import 'package:song_dedup/services/export_list_service.dart';
import 'package:song_dedup/services/ignore_service.dart';
import 'package:song_dedup/services/settings_service.dart';
import 'package:song_dedup/services/trash_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ql_backup_test');
    DataDir.testRoot = Directory('${tmp.path}/data');
    ExportListService.testDir = () async => Directory('${tmp.path}/docs');
    TrashService.testTrashDir = () async => Directory('${tmp.path}/data');
    SharedPreferences.setMockInitialValues({
      'fingerprint_enabled': false,
      'keep_best': 2,
      'theme_mode': 'dark',
      'scan_all_dirs': false,
      'scan_dirs': ['/storage/emulated/0/Music'],
      'keep_dir': '/不存在的目录',
      'ignored_groups': ['group-a', 'group-b'],
      'ignored_group_labels': jsonEncode({'group-a': '歌手甲 - 歌曲甲'}),
      'last_scan_time': 123,
    });
    await IgnoreService.load();
  });

  tearDown(() async {
    DataDir.testRoot = null;
    ExportListService.testDir = null;
    TrashService.testTrashDir = null;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('导出结构含版本与设置，不含缓存与 last_scan_time', () async {
    final data = await BackupService.buildBackup();
    expect(data['app'], 'qingling');
    expect(data['formatVersion'], BackupService.formatVersion);
    expect(data['exportedAt'], isNotEmpty);
    final settings = data['settings'] as Map;
    expect(settings['fingerprint_enabled'], false);
    expect(settings['keep_best'], 2);
    expect(settings['scan_dirs'], ['/storage/emulated/0/Music']);
    expect(settings.containsKey('last_scan_time'), isFalse);
    expect(data['ignoredGroups'], ['group-a', 'group-b']);
    expect(data['ignoredGroupLabels'], {'group-a': '歌手甲 - 歌曲甲'});
    expect(data['exportLists'], isList);
    expect(data['trashRecords'], isList);
  });

  test('导出落盘到备份子目录且可列出读回', () async {
    final path = await BackupService.exportBackup();
    expect(path, contains('备份'));
    expect(path, contains('清聆备份_'));
    final names = await BackupService.listBackups();
    expect(names.length, 1);
    final raw = await BackupService.readBackup(names.first);
    expect(BackupService.parseBackup(raw)['formatVersion'], 1);
  });

  test('导入覆盖设置与忽略分组，路径不存在不崩', () async {
    final raw = jsonEncode({
      'app': 'qingling',
      'formatVersion': 1,
      'exportedAt': '2026-12-25T10:00:00.000',
      'appVersion': '0.2.2',
      'settings': {
        'fingerprint_enabled': true,
        'keep_best': 3,
        'scan_dirs': ['/已经不存在/目录'],
        'keep_dir': '/也不存在',
      },
      'ignoredGroups': ['only-one'],
      'ignoredGroupLabels': {'only-one': '歌手乙 - 歌曲乙'},
      'exportLists': [],
      'trashRecords': [],
    });
    final r = await BackupService.importBackup(BackupService.parseBackup(raw));
    expect(r.settingsApplied, 23);
    expect(r.ignoredCount, 1);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('fingerprint_enabled'), true);
    expect(prefs.getInt('keep_best'), 3);
    expect(prefs.getStringList('scan_dirs'), ['/已经不存在/目录']);
    expect(IgnoreService.ignored.value, {'only-one'});
    expect(IgnoreService.labelFor('only-one'), '歌手乙 - 歌曲乙');
  });

  test('清单与回收站记录合并去重', () async {
    await ExportListService.writeAll([
      ExportList(id: '1', savedAt: DateTime(2026, 12, 1), songs: []),
    ]);
    await TrashService.mergeRecords([
      TrashRecord(
        originalPath: '/m/a.mp3',
        trashPath: '1_a.mp3',
        size: 10,
        name: 'a.mp3',
        time: DateTime(2026, 12, 1),
      ),
    ]);
    final raw = jsonEncode({
      'app': 'qingling',
      'formatVersion': 1,
      'settings': {},
      'ignoredGroups': [],
      'exportLists': [
        {
          'id': '1',
          'savedAt': '2026-12-01T00:00:00.000',
          'songs': [],
          'source': 'manual',
        },
        {
          'id': '2',
          'savedAt': '2026-12-02T00:00:00.000',
          'songs': [],
          'source': 'delete',
        },
      ],
      'trashRecords': [
        {
          'originalPath': '/m/a.mp3',
          'trashPath': '1_a.mp3',
          'size': 10,
          'name': 'a.mp3',
          'time': '2026-12-01T00:00:00.000',
          'batchId': '',
        },
        {
          'originalPath': '/m/b.mp3',
          'trashPath': '2_b.mp3',
          'size': 20,
          'name': 'b.mp3',
          'time': '2026-12-02T00:00:00.000',
          'batchId': '',
        },
      ],
    });
    final r = await BackupService.importBackup(BackupService.parseBackup(raw));
    expect(r.exportListsAdded, 1);
    expect(r.trashRecordsAdded, 1);
    expect((await ExportListService.loadAll()).length, 2);
    expect((await TrashService.loadLog()).length, 2);
    // 再导入同一份，全部去重
    final r2 = await BackupService.importBackup(BackupService.parseBackup(raw));
    expect(r2.exportListsAdded, 0);
    expect(r2.trashRecordsAdded, 0);
  });

  test('坏文件与版本过高拒绝', () {
    expect(
      () => BackupService.parseBackup('not json'),
      throwsA(isA<BackupException>()),
    );
    expect(
      () => BackupService.parseBackup(
        '{"app":"other","formatVersion":1,"settings":{}}',
      ),
      throwsA(isA<BackupException>()),
    );
    expect(
      () => BackupService.parseBackup(
        '{"app":"qingling","formatVersion":99,"settings":{}}',
      ),
      throwsA(isA<BackupException>()),
    );
    expect(
      () => BackupService.parseBackup(
        '{"app":"qingling","formatVersion":1,"settings":{"keep_best":"三"}}',
      ),
      throwsA(isA<BackupException>()),
    );
    // 坏回收站记录逐条隔离丢弃，不拖垮整份备份（M19）
    final isolated = BackupService.parseBackup(
      '{"app":"qingling","formatVersion":1,"settings":{},"trashRecords":[{"bad":1}]}',
    );
    expect(isolated['trashRecords'], isEmpty);
    expect(isolated['_droppedRecords'], 1);
  });

  test('全覆盖：无任何已落盘设置时导出全部23键默认值', () async {
    SharedPreferences.setMockInitialValues({});
    final data = await BackupService.buildBackup();
    final settings = data['settings'] as Map;
    expect(settings.length, 23);
    for (final e in SettingsService.defaultSettings.entries) {
      expect(settings.containsKey(e.key), isTrue, reason: e.key);
      expect(settings[e.key], e.value, reason: e.key);
    }
    expect(settings['include_short_songs'], false);
  });

  test('全覆盖：逐键改掉后导入逐键恢复', () async {
    SharedPreferences.setMockInitialValues({});
    final data = await BackupService.buildBackup();
    final prefs = await SharedPreferences.getInstance();
    // 逐键改成与默认值不同的值
    await prefs.setBool('fingerprint_enabled', false);
    await prefs.setBool('crosslingual_enabled', false);
    await prefs.setBool('include_short_songs', true);
    await prefs.setBool('spectral_enabled', true);
    await prefs.setBool('scan_all_dirs', false);
    await prefs.setBool('auto_scan', true);
    await prefs.setBool('update_check_on_startup', false);
    await prefs.setInt('keep_best', 3);
    await prefs.setInt('auto_scan_days', 30);
    await prefs.setInt('trash_retention_days', 0);
    await prefs.setString('theme_mode', 'dark');
    await prefs.setString('keep_rule', 'dir');
    await prefs.setString('keep_dir', '/some/dir');
    await prefs.setStringList('scan_dirs', ['/some/dir']);
    final r = await BackupService.importBackup(
      BackupService.parseBackup(jsonEncode(data)),
    );
    expect(r.settingsApplied, 23);
    expect(prefs.getBool('fingerprint_enabled'), true);
    expect(prefs.getBool('crosslingual_enabled'), true);
    expect(prefs.getBool('include_short_songs'), false);
    expect(prefs.getBool('spectral_enabled'), false);
    expect(prefs.getBool('scan_all_dirs'), true);
    expect(prefs.getBool('auto_scan'), false);
    expect(prefs.getBool('update_check_on_startup'), true);
    expect(prefs.getInt('keep_best'), 1);
    expect(prefs.getInt('auto_scan_days'), 7);
    expect(prefs.getInt('trash_retention_days'), 30);
    expect(prefs.getString('theme_mode'), 'system');
    expect(prefs.getString('keep_rule'), 'quality');
    expect(prefs.getString('keep_dir'), '');
    expect(prefs.getStringList('scan_dirs'), <String>[]);
  });

  test('旧版空 settings 备份导入恢复全部默认', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('include_short_songs', true);
    final raw = jsonEncode({
      'app': 'qingling',
      'formatVersion': 1,
      'settings': {},
      'ignoredGroups': [],
      'exportLists': [],
      'trashRecords': [],
    });
    final r = await BackupService.importBackup(BackupService.parseBackup(raw));
    expect(r.settingsApplied, 23);
    expect(prefs.getBool('include_short_songs'), false);
  });
}
