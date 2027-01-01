import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/backup_service.dart';

String backup({
  List<dynamic> trash = const [],
  List<dynamic> lists = const [],
  List<dynamic> playlists = const [],
  List<dynamic> ignored = const [],
}) => jsonEncode({
  'app': 'qingling',
  'formatVersion': 1,
  'settings': <String, dynamic>{},
  'ignoredGroups': ignored,
  'trashRecords': trash,
  'exportLists': lists,
  'playlists': playlists,
});

Map<String, dynamic> trashRec(String name) => {
  'originalPath': '/music/$name',
  'trashPath': name,
  'size': 100,
  'name': name,
  'time': '2026-12-01T00:00:00.000',
  'batchId': '',
  'mtimeMs': 0,
  'contentHash': '',
};

void main() {
  group('审计 M19 备份逐条隔离', () {
    test('坏回收站记录只丢一条，好记录保留', () {
      final map = BackupService.parseBackup(backup(trash: [
        trashRec('a.mp3'),
        {...trashRec('evil.mp3'), 'trashPath': '..'},
        {...trashRec('b.mp3'), 'size': -5},
        'garbage',
        trashRec('a.mp3'), // 同名重复
      ]));
      expect((map['trashRecords'] as List).length, 1);
      expect(map['_droppedRecords'], 4);
    });

    test('歌单重复 id 与坏条目隔离', () {
      final map = BackupService.parseBackup(backup(playlists: [
        {
          'id': 'p1', 'name': '甲',
          'entries': [
            {'path': '/music/a.mp3', 'durationMs': 1000},
            {'path': '', 'durationMs': 1000},
            {'path': '/music/a.mp3', 'durationMs': 1000},
            {'path': '/music/b.mp3', 'durationMs': -1},
          ],
        },
        {'id': 'p1', 'name': '重复', 'entries': []},
        {'id': '', 'name': '无 id', 'entries': []},
      ]));
      final playlists = map['playlists'] as List;
      expect(playlists.length, 1);
      expect((playlists.first['entries'] as List).length, 1);
      expect(map['_droppedRecords'], 5);
    });

    test('清单重复 id 与坏歌曲隔离', () {
      final map = BackupService.parseBackup(backup(lists: [
        {
          'id': 'l1', 'savedAt': '2026-12-01T00:00:00.000',
          'songs': [
            {'path': '/music/a.mp3', 'durationMs': 1000, 'sizeBytes': 10},
            {'path': '/music/../etc/a.mp3'},
          ],
        },
        {'id': 'l1', 'savedAt': '2026-12-01T00:00:00.000', 'songs': []},
        {'id': 'l2', 'savedAt': 'oops', 'songs': []},
      ]));
      final lists = map['exportLists'] as List;
      expect(lists.length, 1);
      expect((lists.first['songs'] as List).length, 1);
    });

    test('忽略分组去重计数', () {
      final map = BackupService.parseBackup(backup(ignored: ['a', 'a', 'b']));
      expect(map['ignoredGroups'], ['a', 'b']);
      expect(map['_droppedRecords'], 1);
    });

    test('整表类型坏仍整份拒绝', () {
      expect(
        () => BackupService.parseBackup(jsonEncode({
          'app': 'qingling',
          'formatVersion': 1,
          'settings': {'keep_best': 'oops'},
        })),
        throwsA(isA<BackupException>()),
      );
    });
  });
}
