import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/widgets/rolling_count.dart';

Widget _app(int value, {bool animate = true}) => MaterialApp(
  home: Scaffold(
    body: RollingCount(
      value: value,
      animate: animate,
      builder: (context, displayed) => Text('$displayed'),
    ),
  ),
);

int _shown(WidgetTester tester) =>
    int.parse(tester.widget<Text>(find.byType(Text)).data!);

void main() {
  testWidgets('新值到达后约200ms内逐个滚到新数且不超报', (tester) async {
    await tester.pumpWidget(_app(0));
    expect(_shown(tester), 0);

    await tester.pumpWidget(_app(10));
    // 刚报告时显示还没动，不瞬间跳、不超报。
    expect(_shown(tester), 0);
    await tester.pump(const Duration(milliseconds: 100));
    expect(_shown(tester), 5);
    await tester.pump(const Duration(milliseconds: 50));
    expect(_shown(tester), 7);
    await tester.pump(const Duration(milliseconds: 50));
    expect(_shown(tester), 10);
    // 到时精确停住，不继续涨。
    await tester.pump(const Duration(milliseconds: 500));
    expect(_shown(tester), 10);
  });

  testWidgets('大差值多步推进、单调且永不越过真实值', (tester) async {
    await tester.pumpWidget(_app(0));
    await tester.pumpWidget(_app(1000));
    var prev = 0;
    final seen = <int>[];
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 20));
      final now = _shown(tester);
      expect(now, greaterThanOrEqualTo(prev));
      expect(now, lessThanOrEqualTo(1000));
      seen.add(now);
      prev = now;
    }
    // 不是一跳到位：中途有多个中间值，最终精确对齐。
    expect(seen.toSet().length, greaterThan(5));
    expect(_shown(tester), 1000);
  });

  testWidgets('连续新值打断时从当前显示继续滚', (tester) async {
    await tester.pumpWidget(_app(0));
    await tester.pumpWidget(_app(100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_shown(tester), 50);

    // 120ms 节流下新报告打断上一段：不回退、不跳变，
    // 从当前显示 50 继续滚向 150。
    await tester.pumpWidget(_app(150));
    expect(_shown(tester), 50);
    await tester.pump(const Duration(milliseconds: 100));
    expect(_shown(tester), 100);
    await tester.pump(const Duration(milliseconds: 100));
    expect(_shown(tester), 150);
  });

  testWidgets('值不变的重建不打断正在进行的滚动', (tester) async {
    await tester.pumpWidget(_app(0));
    await tester.pumpWidget(_app(100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_shown(tester), 50);
    await tester.pumpWidget(_app(100));
    await tester.pump(const Duration(milliseconds: 100));
    // 若被重启这里只会到 75；不打断则按原节奏精确到 100。
    expect(_shown(tester), 100);
  });

  testWidgets('扫描结束对齐终值且不残留滚动', (tester) async {
    await tester.pumpWidget(_app(0));
    await tester.pumpWidget(_app(100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_shown(tester), 50);

    // 结束：animate 关 + 终值，立即对齐，不等滚动走完。
    await tester.pumpWidget(_app(80, animate: false));
    expect(_shown(tester), 80);
    await tester.pump(const Duration(milliseconds: 500));
    expect(_shown(tester), 80);
  });

  testWidgets('扫描取消对齐原总数且不残留滚动', (tester) async {
    await tester.pumpWidget(_app(0));
    await tester.pumpWidget(_app(2000));
    await tester.pump(const Duration(milliseconds: 100));
    expect(_shown(tester), 1000);

    // 取消：切回扫描前总数，立即对齐、不朝旧目标继续滚。
    await tester.pumpWidget(_app(3039, animate: false));
    expect(_shown(tester), 3039);
    await tester.pump(const Duration(milliseconds: 500));
    expect(_shown(tester), 3039);
  });

  testWidgets('扫描开始重置直接对齐0不倒滚、之后才滚', (tester) async {
    await tester.pumpWidget(_app(3039, animate: false));
    expect(_shown(tester), 3039);

    await tester.pumpWidget(_app(0));
    expect(_shown(tester), 0);
    await tester.pump(const Duration(milliseconds: 100));
    expect(_shown(tester), 0);

    await tester.pumpWidget(_app(10));
    await tester.pump(const Duration(milliseconds: 200));
    expect(_shown(tester), 10);
  });

  testWidgets('扫描中途挂载首帧就是当前真实值不补滚', (tester) async {
    await tester.pumpWidget(_app(1234));
    expect(_shown(tester), 1234);
    await tester.pump(const Duration(milliseconds: 500));
    expect(_shown(tester), 1234);
  });
}
