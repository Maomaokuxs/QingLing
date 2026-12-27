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
  testWidgets('QBadge 图标版与 QEmpty 变体', (tester) async {
    await tester.pumpWidget(
      _wrap(
        const Column(
          children: [
            QBadge('封面', icon: QIcons.image),
            QEmpty('曲库很干净，没有待处理项', compact: true),
          ],
        ),
      ),
    );
    expect(find.text('封面'), findsOneWidget);
    expect(find.byIcon(QIcons.image), findsOneWidget);
    expect(find.text('曲库很干净，没有待处理项'), findsOneWidget);
  });

  testWidgets('QEmpty 整页标题加动作', (tester) async {
    var tapped = false;
    await tester.pumpWidget(
      _wrap(
        QEmpty(
          '已扫描 3 首，未发现重复歌曲。',
          title: '没有重复项目',
          actionLabel: '再次整理',
          onAction: () => tapped = true,
        ),
      ),
    );
    expect(find.text('没有重复项目'), findsOneWidget);
    await tester.tap(find.text('再次整理'));
    expect(tapped, isTrue);
  });

  testWidgets('QLoading 与 QProgress', (tester) async {
    await tester.pumpWidget(
      _wrap(
        const Column(
          children: [
            QLoading(text: '扫描中'),
            QProgress(value: 0.5),
          ],
        ),
      ),
    );
    expect(find.text('扫描中'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });

  testWidgets('qShowMenu 玻璃菜单选中态', (tester) async {
    String? result;
    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (context) => QButton(
            label: '排序',
            onTap: () async {
              result = await qShowMenu<String>(
                context,
                items: const [
                  QMenuItem('count', '按数量排序', selected: true),
                  QMenuItem('size', '按大小排序'),
                ],
              );
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('排序'));
    await tester.pumpAndSettle();
    expect(find.text('按数量排序'), findsOneWidget);
    expect(find.byIcon(QIcons.check), findsOneWidget);
    await tester.tap(find.text('按大小排序'));
    await tester.pumpAndSettle();
    expect(result, 'size');
  });

  testWidgets('showQSheet 统一弹层标题', (tester) async {
    await tester.pumpWidget(
      _wrap(
        Builder(
          builder: (context) => QButton(
            label: '打开',
            onTap: () => showQSheet(
              context,
              builder: (_) => const QSheet(title: '曲库统计', child: Text('内容')),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('曲库统计'), findsOneWidget);
    expect(find.text('内容'), findsOneWidget);
  });

  testWidgets('选项行按压膨大 1.04 不跟手拉动', (tester) async {
    await tester.pumpWidget(_wrap(QRow(title: '歌词去重', onTap: () {})));
    expect(find.byType(QPress), findsOneWidget);
    expect(QPress.pressScale, 1.04);
  });

  testWidgets('无封面占位 A 浅灰底深灰音符，空状态用各自图标', (tester) async {
    await tester.pumpWidget(
      _wrap(
        const Column(
          children: [
            QCover(size: 52),
            QCover(size: 200),
            QEmpty('回收站为空', icon: QIcons.recycle),
          ],
        ),
      ),
    );
    // 小图与大图都是灰音符；空状态是回收站图标不是音符。
    expect(find.byIcon(QIcons.music), findsNWidgets(2));
    expect(find.byIcon(QIcons.recycle), findsOneWidget);
    final icon = tester.widget<Icon>(find.byIcon(QIcons.music).first);
    expect(icon.color, const Color(0xFF6D7D8B));
    final containers = tester.widgetList<Container>(find.byType(Container));
    expect(containers.any((c) => c.color == const Color(0xFFEDF1F4)), isTrue);
  });
}
