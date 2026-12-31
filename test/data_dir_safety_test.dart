import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/data_dir.dart';

void main() {
  group('回收站日志严格解析 D1', () {
    test('空日志与损坏严格区分', () {
      expect(tryParseTrashLog('[]'), isEmpty);
      expect(tryParseTrashLog('{"version":1,"records":[]}'), isEmpty);
      expect(tryParseTrashLog('not json'), isNull);
      expect(tryParseTrashLog('{"version":1}'), isNull);
      expect(tryParseTrashLog('[123]'), isNull);
      expect(tryParseTrashLog('[{"trashPath":123}]'), isNull);
      expect(tryParseTrashLog('[{"originalPath":"/a.mp3"}]'), isNull);
    });
    test('宽松解析兼容旧调用', () {
      expect(parseTrashLog('not json'), isEmpty);
    });
  });

  group('本地存储原子写', () {
    late Directory base;
    late LocalDataStore store;
    setUp(() async {
      base = await Directory.systemTemp.createTemp('datadir_safety');
      store = LocalDataStore(Directory('${base.path}/data'));
      await store.ensureStructure();
    });
    tearDown(() async => base.delete(recursive: true));

    test('writeTextVerified 往返且不留临时文件', () async {
      expect(
        await store.writeTextVerified(DataDir.trashSub, 'trash_log.json', '[]'),
        isTrue,
      );
      expect(await store.readText(DataDir.trashSub, 'trash_log.json'), '[]');
      final names = (await store.list(DataDir.trashSub)).map((e) => e.name);
      expect(names.where((n) => n.startsWith('.tmp-')), isEmpty);
    });

    test('写覆盖符号链接被拒绝，链接目标不动', () async {
      final target = File('${base.path}/victim.txt')..writeAsStringSync('keep');
      final link = Link('${base.path}/data/${DataDir.trashSub}/trash_log.json');
      await link.create(target.path);
      expect(
        await store.writeText(DataDir.trashSub, 'trash_log.json', 'evil'),
        isFalse,
      );
      expect(target.readAsStringSync(), 'keep');
    });

    test('copyOut 拒绝覆盖符号链接与目录', () async {
      final src = File('${base.path}/a.mp3')..writeAsStringSync('audio');
      expect(await store.copyIn(DataDir.trashSub, '1_a.mp3', src.path), isTrue);
      final target = File('${base.path}/victim.mp3')..writeAsStringSync('keep');
      final link = Link('${base.path}/link.mp3');
      await link.create(target.path);
      expect(
        await store.copyOut(DataDir.trashSub, '1_a.mp3', link.path),
        isFalse,
      );
      expect(target.readAsStringSync(), 'keep');
      expect(
        await store.copyOut(DataDir.trashSub, '1_a.mp3', base.path),
        isFalse,
      );
    });

    test('list 目录不存在返回空、存在返回条目', () async {
      final empty = LocalDataStore(Directory('${base.path}/nope'));
      expect(await empty.list(DataDir.trashSub), isEmpty);
      await store.writeText(DataDir.listSub, 'x.txt', 'hi');
      expect(
        (await store.list(DataDir.listSub)).map((e) => e.name),
        contains('x.txt'),
      );
    });
  });
}
