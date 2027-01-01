import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/main.dart';

Future<void> _openDrawer(WidgetTester tester) async {
  await tester.dragFrom(const Offset(60, 400), const Offset(260, 0));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('下钻中抽屉选歌单：清下钻回歌曲标签', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SongDedupApp());
    await tester.pump();

    // 歌单标签进「我喜欢」下钻
    await tester.tap(find.text('歌单').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('我喜欢').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('我喜欢 ·'), findsOneWidget);

    // 抽屉选「全部歌曲」：标题与列表都应换成全部歌曲的歌曲标签，
    // 不能标题变了列表还停在旧下钻
    await _openDrawer(tester);
    await tester.tap(find.text('全部歌曲').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('我喜欢 ·'), findsNothing);
    expect(find.textContaining('共 0 首'), findsOneWidget);
  });

  testWidgets('专辑标签抽屉选歌单：回歌曲标签显示该歌单', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SongDedupApp());
    await tester.pump();

    await tester.tap(find.text('专辑').first);
    await tester.pumpAndSettle();

    await _openDrawer(tester);
    await tester.tap(find.text('我喜欢').first);
    await tester.pumpAndSettle();
    // 歌曲标签下该歌单的空状态（收藏为空），不是专辑分组列表
    expect(find.text('还没有收藏'), findsOneWidget);
  });
}
