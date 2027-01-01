import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/data_safety.dart';

void main() {
  group('DataOpQueue 全局串行', () {
    test('并发操作按入队顺序执行不交错', () async {
      final order = <String>[];
      Future<void> op(String name, int ms) => DataOpQueue.run(name, () async {
        order.add('$name-start');
        await Future<void>.delayed(Duration(milliseconds: ms));
        order.add('$name-end');
      });
      await Future.wait([op('a', 30), op('b', 0), op('c', 10)]);
      expect(order, [
        'a-start',
        'a-end',
        'b-start',
        'b-end',
        'c-start',
        'c-end',
      ]);
    });

    test('嵌套入队不自锁死', () async {
      final v = await DataOpQueue.run(
        'outer',
        () => DataOpQueue.run('inner', () async => 42),
      );
      expect(v, 42);
    });

    test('一个操作抛错不堵死队列', () async {
      await expectLater(
        DataOpQueue.run('boom', () async => throw StateError('x')),
        throwsStateError,
      );
      expect(await DataOpQueue.run('ok', () async => 1), 1);
    });
  });

  group('冲突改名', () {
    test('无冲突原名', () {
      expect(nextAvailableName('歌.mp3', (_) => false), '歌.mp3');
    });
    test('同名加序号后缀', () {
      final taken = {'歌.mp3', '歌 (1).mp3'};
      expect(nextAvailableName('歌.mp3', taken.contains), '歌 (2).mp3');
    });
    test('恢复标签改名', () {
      final taken = {'歌.mp3'};
      expect(
        nextAvailableName('歌.mp3', taken.contains, tag: '恢复'),
        '歌（恢复1）.mp3',
      );
    });
    test('无扩展名', () {
      expect(nextAvailableName('清单', (n) => n == '清单'), '清单 (1)');
    });
  });

  group('安全文件名与路径', () {
    test('路径穿越拒绝', () {
      expect(isSafeStoreName('..'), isFalse);
      expect(isSafeStoreName('../a.mp3'), isFalse);
      expect(isSafeStoreName('a/b.mp3'), isFalse);
      expect(isSafeStoreName(''), isFalse);
      expect(isSafeStoreName('123_歌.mp3'), isTrue);
    });
    test('目录内判定', () {
      expect(
        isPathInside('/sd/Download/清聆/回收站/a.mp3', '/sd/Download/清聆'),
        isTrue,
      );
      expect(
        isPathInside('/sd/Download/清聆2/a.mp3', '/sd/Download/清聆'),
        isFalse,
      );
      expect(
        isPathInside('/sd/Music/../Download/a.mp3', '/sd/Download'),
        isTrue,
      );
    });
  });

  group('身份核对', () {
    late Directory base;
    setUp(() async => base = await Directory.systemTemp.createTemp('ident'));
    tearDown(() async => base.delete(recursive: true));

    test('一致/变化/缺失/目录/符号链接', () async {
      final f = File('${base.path}/a.mp3')..writeAsStringSync('hello');
      final id = await captureIdentity(f.path);
      expect(id, isNotNull);
      expect(
        await verifyIdentity(
          f.path,
          expectedSize: id!.size,
          expectedMtimeMs: id.mtimeMs,
        ),
        IdentityCheck.ok,
      );
      f.writeAsStringSync('hello world!');
      expect(
        await verifyIdentity(f.path, expectedSize: id.size),
        IdentityCheck.changed,
      );
      expect(
        await verifyIdentity('${base.path}/ghost.mp3'),
        IdentityCheck.missing,
      );
      expect(await verifyIdentity(base.path), IdentityCheck.notRegularFile);
      final link = Link('${base.path}/link.mp3');
      await link.create(f.path);
      expect(await verifyIdentity(link.path), IdentityCheck.notRegularFile);
      expect(await captureIdentity(link.path), isNull);
    });
  });

  group('删除结果分类 D4', () {
    test('回报与复查一致', () {
      final r = classifyDelete(
        targets: ['a', 'b'],
        reported: {'a', 'b'},
        existsAfter: {'a': false, 'b': false},
        hadError: false,
        viaSystemConfirm: {'a', 'b'},
      );
      expect(r.deleted, {'a', 'b'});
      expect(r.allDeleted, isTrue);
    });

    test('用户取消：系统确认部分还在归 cancelled，可回滚', () {
      final r = classifyDelete(
        targets: ['a', 'b'],
        reported: {'a'},
        existsAfter: {'a': false, 'b': true},
        hadError: false,
        viaSystemConfirm: {'b'},
      );
      expect(r.deleted, {'a'});
      expect(r.cancelled, {'b'});
      expect(r.rollbackSafe, {'b'});
    });

    test('抛错后复查：消失算删、还在算失败、查不了算未知不回滚', () {
      final r = classifyDelete(
        targets: ['a', 'b', 'c'],
        reported: {},
        existsAfter: {'a': false, 'b': true, 'c': null},
        hadError: true,
        viaSystemConfirm: {'a', 'b', 'c'},
      );
      expect(r.deleted, {'a'});
      expect(r.failed, {'b'});
      expect(r.unknown, {'c'});
      expect(r.rollbackSafe.contains('c'), isFalse);
    });

    test('回报已删但文件还在归失败', () {
      final r = classifyDelete(
        targets: ['a'],
        reported: {'a'},
        existsAfter: {'a': true},
        hadError: false,
        viaSystemConfirm: {'a'},
      );
      expect(r.failed, {'a'});
      expect(r.deleted, isEmpty);
    });
  });
}
