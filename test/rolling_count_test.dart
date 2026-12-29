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
  testWidgets('匀速追赶保留尾差不提前追平结束才对齐', (tester) async {
    await tester.pumpWidget(_app(0));
    expect(_shown(tester), 0);

    // 真实 10 是上限，尾差 1：扫描中最多追到 9。
    await tester.pumpWidget(_app(10));
    expect(_shown(tester), 0);
    await tester.pump(const Duration(milliseconds: 450));
    expect(_shown(tester), 4);
    await tester.pump(const Duration(milliseconds: 450));
    expect(_shown(tester), 9);
    // 报告暂停也不补齐最后一首、不超报。
    await tester.pump(const Duration(seconds: 2));
    expect(_shown(tester), 9);

    // 结束信号后才精确对齐真实值。
    await tester.pumpWidget(_app(10, animate: false));
    expect(_shown(tester), 10);
  });

  testWidgets('大差值匀速多步推进且永不越过保留尾差上限', (tester) async {
    await tester.pumpWidget(_app(0));
    await tester.pumpWidget(_app(1000));
    var prev = 0;
    final seen = <int>[];
    for (var i = 0; i < 9; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      final now = _shown(tester);
      expect(now, greaterThanOrEqualTo(prev));
      expect(now, lessThanOrEqualTo(980));
      seen.add(now);
      prev = now;
    }
    // 尾差 20：追到 980 停住，不提前卡在真实值 1000。
    expect(seen.toSet().length, greaterThan(5));
    expect(_shown(tester), 980);
    await tester.pump(const Duration(seconds: 1));
    expect(_shown(tester), 980);

    await tester.pumpWidget(_app(1000, animate: false));
    expect(_shown(tester), 1000);
  });

  testWidgets('连续新值到达从当前显示继续匀速追赶', (tester) async {
    await tester.pumpWidget(_app(0));
    await tester.pumpWidget(_app(100));
    await tester.pump(const Duration(milliseconds: 450));
    expect(_shown(tester), 49);

    // 新报告不回退、不跳变，从 49 继续追向 150 的上限 147。
    await tester.pumpWidget(_app(150));
    expect(_shown(tester), 49);
    await tester.pump(const Duration(milliseconds: 450));
    expect(_shown(tester), 98);
    await tester.pump(const Duration(milliseconds: 450));
    expect(_shown(tester), 147);

    await tester.pumpWidget(_app(150, animate: false));
    expect(_shown(tester), 150);
  });

  testWidgets('值不变的重建不打断正在进行的追赶', (tester) async {
    await tester.pumpWidget(_app(0));
    await tester.pumpWidget(_app(100));
    await tester.pump(const Duration(milliseconds: 450));
    expect(_shown(tester), 49);
    await tester.pumpWidget(_app(100));
    await tester.pump(const Duration(milliseconds: 450));
    // 若被重启这里只会到 73；不打断则按原速度追到上限 98。
    expect(_shown(tester), 98);
  });

  testWidgets('扫描结束对齐终值且不残留追赶', (tester) async {
    await tester.pumpWidget(_app(0));
    await tester.pumpWidget(_app(100));
    await tester.pump(const Duration(milliseconds: 450));
    expect(_shown(tester), 49);

    await tester.pumpWidget(_app(80, animate: false));
    expect(_shown(tester), 80);
    await tester.pump(const Duration(milliseconds: 500));
    expect(_shown(tester), 80);
  });

  testWidgets('扫描取消对齐原总数且不残留追赶', (tester) async {
    await tester.pumpWidget(_app(0));
    await tester.pumpWidget(_app(2000));
    await tester.pump(const Duration(milliseconds: 450));
    expect(_shown(tester), 990);

    await tester.pumpWidget(_app(3039, animate: false));
    expect(_shown(tester), 3039);
    await tester.pump(const Duration(milliseconds: 500));
    expect(_shown(tester), 3039);
  });

  testWidgets('扫描开始重置直接对齐0不倒滚之后保留尾差', (tester) async {
    await tester.pumpWidget(_app(3039, animate: false));
    expect(_shown(tester), 3039);

    await tester.pumpWidget(_app(0));
    expect(_shown(tester), 0);
    await tester.pump(const Duration(milliseconds: 100));
    expect(_shown(tester), 0);

    await tester.pumpWidget(_app(10));
    await tester.pump(const Duration(milliseconds: 900));
    expect(_shown(tester), 9);
    await tester.pumpWidget(_app(10, animate: false));
    expect(_shown(tester), 10);
  });

  testWidgets('扫描中途挂载保留尾差继续追赶不首帧卡上限', (tester) async {
    // 真实 1234，尾差 20，上限 1214；挂载从 1194 起步追赶。
    await tester.pumpWidget(_app(1234));
    expect(_shown(tester), 1194);
    await tester.pump(const Duration(milliseconds: 450));
    expect(_shown(tester), 1204);
    await tester.pump(const Duration(milliseconds: 450));
    expect(_shown(tester), 1214);
    await tester.pump(const Duration(seconds: 1));
    expect(_shown(tester), 1214);

    await tester.pumpWidget(_app(1234, animate: false));
    expect(_shown(tester), 1234);
  });
}
