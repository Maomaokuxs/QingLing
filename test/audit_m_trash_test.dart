import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/data_safety.dart';
import 'package:song_dedup/services/trash_service.dart';

Map<String, dynamic> rec({
  String trashPath = 'a.mp3',
  String originalPath = '/music/a.mp3',
  Object? size = 100,
  String time = '2026-12-01T00:00:00.000',
}) => {
  'originalPath': originalPath,
  'trashPath': trashPath,
  'size': size,
  'name': 'a.mp3',
  'time': time,
  'batchId': 'b1',
  'mtimeMs': 1000,
  'contentHash': '',
};

void main() {
  group('审计 M19 元数据校验', () {
    test('正常记录通过', () => expect(isValidTrashRecordMap(rec()), isTrue));
    test('trashPath 穿越拒绝', () {
      expect(isValidTrashRecordMap(rec(trashPath: '..')), isFalse);
      expect(isValidTrashRecordMap(rec(trashPath: '../evil.mp3')), isFalse);
    });
    test('原路径相对/穿越拒绝', () {
      expect(isValidTrashRecordMap(rec(originalPath: 'music/a.mp3')), isFalse);
      expect(
        isValidTrashRecordMap(rec(originalPath: '/music/../etc/a.mp3')),
        isFalse,
      );
    });
    test('范围外拒绝：负大小/坏时间/未来时间/坏哈希', () {
      expect(isValidTrashRecordMap(rec(size: -1)), isFalse);
      expect(isValidTrashRecordMap(rec(time: 'oops')), isFalse);
      expect(
        isValidTrashRecordMap(rec(time: '2999-01-01T00:00:00.000')),
        isFalse,
      );
      expect(
        isValidTrashRecordMap({...rec(), 'contentHash': 'xyz'}),
        isFalse,
      );
    });
  });

  group('审计 M21 长文件名/空间解析', () {
    test('长中文名按字节截断保留扩展名不切碎字符', () {
      final name = '${'夜' * 100}.flac';
      final out = truncateFileName(name);
      expect(utf8.encode(out).length, lessThanOrEqualTo(180));
      expect(out.endsWith('.flac'), isTrue);
      expect(out.contains('�'), isFalse);
    });
    test('df 输出解析可用字节', () {
      const out = 'Filesystem 1K-blocks Used Available Use% Mounted on\n'
          '/dev/block/dm-1 1000000 400000 600000 40% /storage/emulated/0';
      expect(parseDfAvailableBytes(out), 600000 * 1024);
      expect(parseDfAvailableBytes('garbage'), isNull);
    });
  });

  group('审计 M20/M21 回收站逐项与预检', () {
    late Directory dir;
    late Directory srcDir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('trash_m_');
      srcDir = await Directory.systemTemp.createTemp('trash_src_');
      TrashService.testTrashDir = () async => dir;
      TrashService.testFreeBytesProbe = null;
    });
    tearDown(() async {
      TrashService.testTrashDir = null;
      TrashService.testFreeBytesProbe = null;
      await dir.delete(recursive: true);
      await srcDir.delete(recursive: true);
    });

    Future<File> src(String name, List<int> bytes) async {
      final f = File('${srcDir.path}/$name');
      await f.writeAsBytes(bytes);
      return f;
    }

    test('空间不足整批中止不返回可删记录', () async {
      final f = await src('song.mp3', List.filled(5000, 1));
      TrashService.testFreeBytesProbe = () async => 100;
      final records = await TrashService.moveToTrash([f.path]);
      expect(records, isEmpty);
      expect(await f.exists(), isTrue);
    });

    test('空间够正常移入且哈希校验通过', () async {
      final f = await src('song.mp3', List.generate(5000, (i) => i % 251));
      TrashService.testFreeBytesProbe = () async => 1 << 30;
      final records = await TrashService.moveToTrash([f.path]);
      expect(records.length, 1);
      expect(records.first.contentHash, isNotEmpty);
    });

    test('清空逐项报数，日志保留隔离文件不删', () async {
      final f = await src('song.mp3', List.filled(100, 2));
      await TrashService.moveToTrash([f.path]);
      final r = await TrashService.clearAllDetailed();
      expect(r.deleted, 1);
      expect(r.failed, 0);
      expect(r.logUpdated, isTrue);
      expect(await TrashService.loadLog(), isEmpty);
    });

    test('永久删除逐项结果', () async {
      final f = await src('song.mp3', List.filled(100, 3));
      final records = await TrashService.moveToTrash([f.path]);
      final r = await TrashService.deletePermanentDetailed(records.first);
      expect(r.fileGone, isTrue);
      expect(r.logUpdated, isTrue);
    });

    test('坏记录逐条隔离：好记录照常读出', () async {
      final f = await src('song.mp3', List.filled(100, 4));
      await TrashService.moveToTrash([f.path]);
      // 手工往日志塞一条穿越记录
      final logFile = File('${dir.path}/回收站/trash_log.json');
      final decoded = jsonDecode(await logFile.readAsString()) as Map;
      (decoded['records'] as List).add(rec(trashPath: '..'));
      await logFile.writeAsString(jsonEncode(decoded));
      final log = await TrashService.loadLog();
      expect(log.length, 1);
    });
  });
}
