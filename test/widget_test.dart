import "package:flutter/material.dart";
import "package:flutter_test/flutter_test.dart";
import "package:song_dedup/main.dart";
import "package:song_dedup/ui/qingling_ui.dart";

void main() {
  testWidgets("App loads prism shell", (WidgetTester tester) async {
    await tester.pumpWidget(const SongDedupApp());
    await tester.pump();
    expect(find.text("曲库"), findsWidgets);
    expect(find.text("整理"), findsOneWidget);
    expect(find.text("我的"), findsOneWidget);
  });
  testWidgets("library empty state", (WidgetTester tester) async {
    await tester.pumpWidget(const SongDedupApp());
    await tester.pump();
    expect(find.textContaining("还没有扫描"), findsOneWidget);
  });

  testWidgets("mine about entry copy", (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SongDedupApp());
    await tester.pump();
    await tester.tap(find.text("我的").last);
    await tester.pumpAndSettle();
    // 五类入口：外观/播放/设置/数据/关于，备份与恢复在数据二级页
    expect(find.text("备份与恢复"), findsNothing);
    expect(find.text("数据"), findsOneWidget);
    await tester.tap(find.text("数据").last);
    await tester.pumpAndSettle();
    expect(find.text("备份与恢复"), findsOneWidget);
    await tester.tap(find.byType(QBackButton));
    await tester.pumpAndSettle();
    // 外观收缩到二级页：我的页只留入口，六项不在一级页
    expect(find.text("外观"), findsOneWidget);
    expect(find.text("高亮色"), findsNothing);
    expect(find.text("昼夜模式"), findsNothing);
    await tester.tap(find.text("外观").last);
    await tester.pumpAndSettle();
    expect(find.text("高亮色"), findsOneWidget);
    expect(find.text("昼夜模式"), findsOneWidget);
    expect(find.text("字体"), findsOneWidget);
    expect(find.text("仪表盘样式"), findsOneWidget);
    // 预测性返回在设置二级页、封面加歌词在播放二级页，不在外观页
    expect(find.text("预测性返回"), findsNothing);
    expect(find.text("封面加歌词"), findsNothing);
    await tester.tap(find.byType(QBackButton));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView).last, const Offset(0, -900));
    await tester.pumpAndSettle();
    expect(find.text("设置"), findsOneWidget);
    expect(find.text("关于清聆"), findsNothing);
    expect(find.text("关于"), findsOneWidget);
    expect(find.text("启动时检查更新"), findsNothing);
  });

  testWidgets("organize dashboard geometry", (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SongDedupApp());
    await tester.pump();
    await tester.tap(find.text("整理").last);
    await tester.pumpAndSettle();
    // 无布局溢出（旧版统计格太扁标签溢出会报 overflow）。
    expect(tester.takeException(), isNull);
    final label = tester.getRect(find.text("已选待删除"));
    final button = tester.getRect(find.text("开始整理"));
    // 标签在按钮上方且间距紧凑：格内下内边距约 10 + 区间距 13，
    // 加按钮内边距，标签底到按钮文字顶应小于 60，无大段空白。
    expect(button.top - label.bottom, greaterThan(0));
    expect(button.top - label.bottom, lessThan(60));
    // 四个标签两两同行对齐（在格内，不掉到下一行）。
    final a = tester.getRect(find.text("重复歌曲待处理"));
    final b = tester.getRect(find.text("预计可释放"));
    expect((a.top - b.top).abs(), lessThan(1));
    // 空状态：待处理整段隐藏，只留轻提示；工具入口保留。
    expect(find.text("没有待处理项"), findsOneWidget);
    expect(find.text("待处理"), findsNothing);
    // 定版：整理页只留开始整理，无重新扫描按钮。
    expect(find.text("重新扫描"), findsNothing);
    // 开始整理图标放大一号，图标与文字整体居中（屏宽 360）。
    final iconFinder = find.descendant(
      of: find.byType(QButton),
      matching: find.byIcon(QIcons.radar),
    );
    expect(iconFinder, findsOneWidget);
    expect(tester.widget<Icon>(iconFinder).size, 24);
    final iconRect = tester.getRect(iconFinder);
    expect(((iconRect.left + button.right) / 2 - 180).abs(), lessThan(1));
    expect((iconRect.center.dy - button.center.dy).abs(), lessThan(1));
    expect(find.text("歌词去重"), findsOneWidget);
    expect(find.text("回收站"), findsOneWidget);
  });
}
