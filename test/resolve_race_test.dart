import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/resolve_race.dart';

void main() {
  group('解析竞速', () {
    test('第一路快成功不发第二路', () async {
      var launched = 0;
      final win = await hedgedRace<String>([
        () async {
          launched++;
          return 'a';
        },
        () async {
          launched++;
          return 'b';
        },
      ], hedgeDelay: const Duration(milliseconds: 50));
      expect(win.value, 'a');
      expect(win.index, 0);
      expect(launched, 1);
    });

    test('第一路慢过对冲间隔后并行发第二路，谁先成功用谁', () async {
      final order = <int>[];
      final win = await hedgedRace<String>(
        [
          () {
            order.add(0);
            return Future.delayed(
              const Duration(milliseconds: 300),
              () => 'slow',
            );
          },
          () {
            order.add(1);
            return Future.delayed(
              const Duration(milliseconds: 30),
              () => 'fast',
            );
          },
        ],
        hedgeDelay: const Duration(milliseconds: 50),
        softTimeout: const Duration(seconds: 2),
      );
      expect(order, [0, 1]);
      expect(win.value, 'fast');
      expect(win.index, 1);
    });

    test('第一路明确失败立刻发下一路不等对冲间隔', () async {
      final watch = Stopwatch()..start();
      final win = await hedgedRace<String>([
        () async => throw StateError('受限'),
        () async => 'ok',
      ], hedgeDelay: const Duration(seconds: 5));
      expect(win.value, 'ok');
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('单路软超时后迟到成功仍胜出', () async {
      final win = await hedgedRace<String>(
        [() => Future.delayed(const Duration(milliseconds: 200), () => 'late')],
        hedgeDelay: const Duration(milliseconds: 50),
        softTimeout: const Duration(milliseconds: 80),
        totalCap: const Duration(seconds: 2),
      );
      expect(win.value, 'late');
    });

    test('全部失败抛最后一个错误', () async {
      await expectLater(
        hedgedRace<String>([
          () async => throw StateError('一'),
          () async => throw StateError('二'),
        ], hedgeDelay: const Duration(milliseconds: 10)),
        throwsA(
          isA<RaceAllFailed>().having(
            (e) => '${e.lastError}',
            'lastError',
            contains('二'),
          ),
        ),
      );
    });

    test('软超时后迟到成功只记一次终局，不双记', () async {
      final events = <String>[];
      final win = await hedgedRace<String>(
        [() => Future.delayed(const Duration(milliseconds: 200), () => 'late')],
        hedgeDelay: const Duration(milliseconds: 50),
        softTimeout: const Duration(milliseconds: 80),
        totalCap: const Duration(seconds: 2),
        onEvent: (e) => events.add('${e.kind}:${e.index}'),
      );
      expect(win.value, 'late');
      expect(events, contains('slow:0'));
      expect(events.where((e) => e == 'win:0').length, 1);
      expect(events.where((e) => e == 'fail:0'), isEmpty);
    });

    test('胜出后落败路收到取消回调一次', () async {
      final cancelled = <int>[];
      final win = await hedgedRace<String>(
        [
          () => Future.delayed(const Duration(milliseconds: 300), () => 'slow'),
          () => Future.delayed(const Duration(milliseconds: 30), () => 'fast'),
        ],
        hedgeDelay: const Duration(milliseconds: 20),
        softTimeout: const Duration(seconds: 2),
        onLoserCancel: [() => cancelled.add(0), () => cancelled.add(1)],
      );
      expect(win.value, 'fast');
      expect(cancelled, [0]);
    });

    test('总上限到点不再等迟到成功', () async {
      await expectLater(
        hedgedRace<String>(
          [
            () => Future.delayed(
              const Duration(milliseconds: 500),
              () => 'too-late',
            ),
          ],
          softTimeout: const Duration(milliseconds: 50),
          totalCap: const Duration(milliseconds: 150),
        ),
        throwsA(isA<RaceAllFailed>()),
      );
    });
  });

  group('源健康分', () {
    test('成功且快的源排前面，失败多的靠后', () {
      final book = ResolveHealthBook();
      book.recordOk('good', 'wy', const Duration(seconds: 2));
      book.recordOk('good', 'wy', const Duration(seconds: 3));
      book.recordFail('bad', 'wy');
      book.recordFail('bad', 'wy');
      final sorted = book.sorted(['bad', 'new', 'good'], (s) => s, 'wy');
      expect(sorted.first, 'good');
      expect(sorted.last, 'bad');
    });

    test('健康分按平台隔离', () {
      final book = ResolveHealthBook();
      book.recordOk('a', 'wy', const Duration(seconds: 1));
      book.recordFail('a', 'tx');
      book.recordFail('a', 'tx');
      expect(book.sorted(['b', 'a'], (s) => s, 'wy').first, 'a');
      expect(book.sorted(['a', 'b'], (s) => s, 'tx').first, 'b');
    });

    test('编码往返不丢计数', () {
      final book = ResolveHealthBook();
      book.recordOk('a', 'wy', const Duration(seconds: 4));
      book.recordFail('a', 'wy');
      final restored = ResolveHealthBook()..decode(book.encode());
      final h = restored.of('a', 'wy');
      expect(h.ok, 1);
      expect(h.fail, 1);
      expect(h.emaMs, isNotNull);
    });
  });
  group('健康主导与手动兜底', () {
    test('健康接近时按手动顺序', () {
      final book = ResolveHealthBook();
      final sorted = book.sortedWithPriority(['a', 'b', 'c'], (s) => s, 'wy');
      expect(sorted, ['a', 'b', 'c']);
    });

    test('靠前源常失败被后面能播源 超过 降权', () {
      final book = ResolveHealthBook();
      book.recordFail('a', 'wy');
      book.recordFail('a', 'wy');
      book.recordOk('b', 'wy', const Duration(seconds: 1));
      final sorted = book.sortedWithPriority(['a', 'b'], (s) => s, 'wy');
      expect(sorted.first, 'b');
    });

    test('常态健康分主导，手动靠前抵不过明确健康差', () {
      final book = ResolveHealthBook();
      book.recordOk('a', 'wy', const Duration(seconds: 8));
      book.recordOk('b', 'wy', const Duration(seconds: 6));
      final sorted = book.sortedWithPriority(['a', 'b'], (s) => s, 'wy');
      expect(sorted.first, 'b');
    });

    test('拖动后短期优先窗口内手动顺序压过小幅健康差', () {
      final book = ResolveHealthBook();
      book.recordOk('a', 'wy', const Duration(seconds: 8));
      book.recordOk('b', 'wy', const Duration(seconds: 6));
      final sorted = book.sortedWithPriority(
        ['a', 'b'],
        (s) => s,
        'wy',
        manualStep: ResolveHealthBook.manualStepBoosted,
      );
      expect(sorted.first, 'a');
    });

    test('汇总跨平台合并，带最近失败原因', () {
      final book = ResolveHealthBook();
      book.recordOk('a', 'wy', const Duration(seconds: 2));
      book.recordFail('a', 'tx', '后端 503');
      book.recordFail('b', 'wy', '不该算进 a');
      final sum = book.summaryOf('a');
      expect(sum.ok, 1);
      expect(sum.fail, 1);
      expect(sum.successRate, 0.5);
      expect(sum.lastError, '后端 503');
      expect(sum.label, '成功率 50%');
      expect(book.summaryOf('none').label, '暂无调用记录');
    });

    test('删源清健康、prune 清孤儿，编码往返带失败原因', () {
      final book = ResolveHealthBook();
      book.recordFail('a', 'wy', 'x' * 200);
      book.recordOk('b', 'wy', const Duration(seconds: 1));
      final restored = ResolveHealthBook()..decode(book.encode());
      expect(restored.summaryOf('a').lastError.length, 121);
      restored.removeSource('a');
      expect(restored.summaryOf('a').hasData, isFalse);
      restored.pruneTo({'c'});
      expect(restored.summaryOf('b').hasData, isFalse);
    });

    test('无数据同分时手动顺序兜底', () {
      final book = ResolveHealthBook();
      book.recordOk('c', 'wy', const Duration(seconds: 1));
      final sorted = book.sortedWithPriority(['a', 'b', 'c'], (s) => s, 'wy');
      expect(sorted, ['c', 'a', 'b']);
    });
  });
}
