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
  testWidgets('内容不满屏完全静态：拖拽位移为 0', (tester) async {
    final controller = ScrollController();
    await tester.pumpWidget(
      _wrap(
        ListView(
          controller: controller,
          physics: const QScrollPhysics(),
          children: const [
            SizedBox(height: 100, child: Text('甲')),
            SizedBox(height: 100, child: Text('乙')),
          ],
        ),
      ),
    );
    await tester.drag(find.byType(ListView), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(controller.offset, 0);
    await tester.drag(find.byType(ListView), const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(controller.offset, 0);
  });

  testWidgets('内容超屏可滚且到边钳制不拉伸', (tester) async {
    final controller = ScrollController();
    await tester.pumpWidget(
      _wrap(
        ListView.builder(
          controller: controller,
          physics: const QScrollPhysics(),
          itemCount: 50,
          itemBuilder: (_, i) => SizedBox(height: 60, child: Text('行 $i')),
        ),
      ),
    );
    await tester.drag(find.byType(ListView), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(controller.offset, greaterThan(0));
    // 猛拖到底：不越过最大范围（无拉伸回弹）
    await tester.fling(find.byType(ListView), const Offset(0, -2000), 4000);
    await tester.pumpAndSettle();
    expect(controller.offset, controller.position.maxScrollExtent);
  });

  testWidgets('选项行按压膨大到约 1.04 且不跟手拖动', (tester) async {
    expect(QPress.pressScale, 1.04);
    await tester.pumpWidget(
      _wrap(QRow(title: '重复歌曲', subtitle: '3 组', onTap: () {})),
    );
    double scaleOf() {
      final transform = tester.widget<Transform>(
        find.descendant(
          of: find.byType(QPress),
          matching: find.byType(Transform),
        ),
      );
      return transform.transform.getMaxScaleOnAxis();
    }

    expect(scaleOf(), 1);
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('重复歌曲')),
    );
    // 拖动不位移：只膨大，变换无平移分量
    await gesture.moveBy(const Offset(0, 60));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(scaleOf(), greaterThan(1.03));
    // 样式 B：按压无底色（无带阴影的 DecoratedBox），
    // 阴影改自绘 CustomPaint 并挖空内部，只露边缘外一圈
    final glowBoxes = tester
        .widgetList<DecoratedBox>(
          find.descendant(
            of: find.byType(QPress),
            matching: find.byType(DecoratedBox),
          ),
        )
        .map((w) => w.decoration as BoxDecoration)
        .where((d) => d.boxShadow != null)
        .toList();
    expect(glowBoxes, isEmpty);
    expect(
      find.descendant(
        of: find.byType(QPress),
        matching: find.byType(CustomPaint),
      ),
      findsWidgets,
    );
    final matrix = tester
        .widget<Transform>(
          find.descendant(
            of: find.byType(QPress),
            matching: find.byType(Transform),
          ),
        )
        .transform;
    expect(matrix.getTranslation().x, 0);
    expect(matrix.getTranslation().y, 0);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(scaleOf(), closeTo(1, 0.001));
  });
}
