import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:song_dedup/ui/qingling_ui.dart';

Widget _wrap(Widget child) => MaterialApp(
  home: Builder(
    builder: (context) => prism.Theme(
      data: prism.ThemeData(
        colorScheme: prism.ColorScheme.fromSeed(
          seedColor: QTokens.accent,
          brightness: Brightness.light,
          style: prism.ColorStyle.tinted,
        ),
      ),
      child: prism.ViewScope(
        size: const Size(390, 800),
        isMobile: true,
        child: prism.MeasureScope(
          measure: prism.Measure.of(context, 1),
          child: Scaffold(body: child),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('更新弹窗限高 70% 屏高，按钮固定，说明可滑动', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final notes = List.generate(100, (i) => '更新条目 $i').join('\n');
    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (c) => QDialog(
                maxHeightFraction: 0.7,
                title: const Text('此版本已修复'),
                content: SingleChildScrollView(child: Text(notes)),
                actions: [
                  QButton(
                    label: '稍后',
                    secondary: true,
                    onTap: () => Navigator.pop(c),
                  ),
                  QButton(label: '下载更新', onTap: () => Navigator.pop(c)),
                ],
              ),
            ),
            child: const Text('打开'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();

    // 量弹窗卡片本体（Material），Dialog/QDialog 外框是整屏
    final dialogRect = tester.getRect(
      find
          .descendant(of: find.byType(QDialog), matching: find.byType(Material))
          .first,
    );
    expect(dialogRect.height, lessThanOrEqualTo(800 * 0.7 + 1));
    // 标题与底部按钮都在弹窗背景内，未被长内容挤出
    for (final label in ['此版本已修复', '稍后', '下载更新']) {
      final rect = tester.getRect(find.text(label));
      expect(dialogRect.contains(rect.topLeft), isTrue, reason: label);
      expect(dialogRect.contains(rect.bottomRight), isTrue, reason: label);
    }
    // 内容区可滑动
    final scrollable = tester.state<ScrollableState>(
      find.byType(Scrollable).last,
    );
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
    await tester.drag(
      find.byType(SingleChildScrollView),
      const Offset(0, -200),
    );
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, greaterThan(0));
    // 滚动后按钮仍固定在原位
    final buttonRect = tester.getRect(find.text('下载更新'));
    expect(dialogRect.contains(buttonRect.bottomRight), isTrue);
  });

  testWidgets('QDialog 长文本默认限高 85% 且自动可滚动', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final long = List.generate(100, (i) => '/very/long/path/$i').join('\n');
    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (c) => QDialog(
                title: const Text('永久删除'),
                content: Text(long),
                actions: [QButton(label: '取消', onTap: () => Navigator.pop(c))],
              ),
            ),
            child: const Text('打开'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    final dialogRect = tester.getRect(
      find
          .descendant(of: find.byType(QDialog), matching: find.byType(Material))
          .first,
    );
    expect(dialogRect.height, lessThanOrEqualTo(800 * 0.85 + 1));
    expect(
      dialogRect.contains(tester.getRect(find.text('取消')).bottomRight),
      isTrue,
    );
    final scrollable = tester.state<ScrollableState>(
      find.byType(Scrollable).last,
    );
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
  });

  testWidgets('QSheet 限高 85%，标题固定，内容可滑动', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showQSheet<void>(
              context,
              isScrollControlled: true,
              builder: (c) => QSheet(
                title: '曲库统计',
                scrollable: true,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < 60; i++)
                      SizedBox(height: 32, child: Text('统计行 $i')),
                  ],
                ),
              ),
            ),
            child: const Text('打开'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    final sheetRect = tester.getRect(find.byType(QSheet));
    expect(sheetRect.height, lessThanOrEqualTo(800 * 0.85 + 1));
    final titleTop = tester.getRect(find.text('曲库统计')).top;
    final scrollable = tester.state<ScrollableState>(
      find.byType(Scrollable).last,
    );
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
    await tester.drag(
      find.byType(SingleChildScrollView),
      const Offset(0, -200),
    );
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, greaterThan(0));
    expect(tester.getRect(find.text('曲库统计')).top, titleTop);
  });

  testWidgets('QMenu 项多时限高 70% 且可滚动', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _wrap(
        Align(
          alignment: Alignment.bottomCenter,
          child: SizedBox(
            width: 120,
            height: 48,
            child: Builder(
              builder: (context) => TextButton(
                onPressed: () => qShowMenu<int>(
                  context,
                  items: [for (var i = 0; i < 40; i++) QMenuItem(i, '选项 $i')],
                ),
                child: const Text('菜单'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('菜单'));
    await tester.pumpAndSettle();
    final menuRect = tester.getRect(find.byType(SingleChildScrollView));
    expect(menuRect.height, lessThanOrEqualTo(800 * 0.7 + 1));
    expect(menuRect.top, greaterThanOrEqualTo(0));
    expect(menuRect.bottom, lessThanOrEqualTo(800));
    final scrollable = tester.state<ScrollableState>(
      find.byType(Scrollable).last,
    );
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
  });
}
