import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/services/backup_service.dart';
import 'package:song_dedup/services/data_dir.dart';
import 'package:song_dedup/services/export_list_service.dart';
import 'package:song_dedup/services/ignore_service.dart';
import 'package:song_dedup/services/playlist_service.dart';
import 'package:song_dedup/services/settings_service.dart';
import 'package:song_dedup/services/trash_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ql_backup_safety');
    DataDir.testRoot = Directory('${tmp.path}/data');
    ExportListService.testDir = () async => Directory('${tmp.path}/docs');
    TrashService.testTrashDir = () async => Directory('${tmp.path}/data');
    SharedPreferences.setMockInitialValues({
      'keep_best': 2,
      'ignored_groups': ['keep-me'],
    });
    await IgnoreService.load();
  });

  tearDown(() async {
    DataDir.testRoot = null;
    ExportListService.testDir = null;
    TrashService.testTrashDir = null;
    await tmp.delete(recursive: true);
  });

  test('同分钟连导两份不互相覆盖', () async {
    final a = await BackupService.exportBackup();
    final b = await BackupService.exportBackup();
    expect(a == b, isFalse);
    expect((await BackupService.listBackups()).length, 2);
  });

  test('备份明示不含回收站音频', () async {
    final data = await BackupService.buildBackup();
    expect(data['includesTrashAudio'], isFalse);
    expect(data['note'], contains('不含回收站音频'));
  });

  test('导入中途失败整体回滚：设置与忽略分组还原', () async {
    // 组装备份严格读（#5）后清单损坏会在导出阶段就拒绝，
    // 回滚路径改用歌单落盘失败注入：导入走到歌单合并时
    // 抛错，此前已应用的设置/忽略分组必须被快照回滚。
    final data = await BackupService.buildBackup();
    (data['settings'] as Map)['keep_best'] = 3; // 合法值但不同于导入前 2
    data['ignoredGroups'] = ['other'];
    data['exportLists'] = [
      {
        'id': 'new-list',
        'savedAt': DateTime.now().toIso8601String(),
        'songs': [],
        'source': 'manual',
      },
    ];
    data['playlists'] = [
      {
        'id': 'pl-imported',
        'name': '导入歌单',
        'createdAt': DateTime.now().toIso8601String(),
        'entries': [],
      },
    ];
    PlaylistService.testSaveSucceeds = false;
    addTearDown(() => PlaylistService.testSaveSucceeds = null);
    await expectLater(
      BackupService.importBackup(BackupService.parseBackup(jsonEncode(data))),
      throwsA(isA<BackupException>()),
    );
    PlaylistService.testSaveSucceeds = null;
    final settings = await SettingsService.exportSettings();
    expect(settings['keep_best'], 2, reason: '设置应回滚到导入前');
    expect(IgnoreService.ignored.value, {'keep-me'}, reason: '忽略分组应回滚到导入前');
  });
}
