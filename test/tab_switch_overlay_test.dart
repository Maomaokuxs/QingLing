import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/main.dart';

void main() {
  testWidgets('抽屉开着点底栏切页先收起，回来不再开着', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SongDedupApp());
    await tester.pump();

    // 右滑打开歌单抽屉
    await tester.dragFrom(const Offset(60, 400), const Offset(260, 0));
    await tester.pumpAndSettle();
    final drawerItem = find.text('全部歌曲');
    expect(drawerItem, findsWidgets);
    expect(tester.getRect(drawerItem.first).left, greaterThanOrEqualTo(0));

    // 点底栏切到整理，再切回曲库：抽屉应已收起
    await tester.tap(find.text('整理').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('曲库').last);
    await tester.pumpAndSettle();
    // 抽屉收起后「全部歌曲」滑出屏外（或不在树上）
    final after = find.text('全部歌曲');
    if (after.evaluate().isNotEmpty) {
      expect(tester.getRect(after.first).right, lessThanOrEqualTo(0));
    }
  });

  testWidgets('抽屉开着横滑不切页', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SongDedupApp());
    await tester.pump();

    await tester.dragFrom(const Offset(60, 400), const Offset(260, 0));
    await tester.pumpAndSettle();
    expect(find.text('全部歌曲'), findsWidgets);

    // 左滑本是切到整理页的手势：抽屉开着时只收抽屉，不切页
    await tester.dragFrom(const Offset(300, 400), const Offset(-280, 0));
    await tester.pumpAndSettle();
    // 仍在曲库页：曲库标题与空状态可见，整理页仪表盘不在屏内
    expect(find.textContaining('共 0 首'), findsOneWidget);
    expect(find.text('开始整理').hitTestable(), findsNothing);
  });

  testWidgets('下钻开着切到整理页，返回键不被不可见曲库消费', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SongDedupApp());
    await tester.pump();

    // 进歌单标签的「我喜欢」下钻（下钻开着时曲库 PopScope 本会拦截）
    await tester.tap(find.text('歌单').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('我喜欢').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('我喜欢 ·'), findsOneWidget);

    // 切到整理页按返回：不应被看不见的下钻消费
    // （真机上根路由退出应用；测试里根路由不真 pop，
    // 以切回曲库下钻仍在证明返回键没清掉它）
    await tester.tap(find.text('整理').last);
    await tester.pumpAndSettle();
    expect(find.text('开始整理'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('曲库').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('我喜欢 ·'), findsOneWidget);
  });
}
