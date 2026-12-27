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

  testWidgets('选项行按压轻微膨大且不跟手拖动', (tester) async {
    await tester.pumpWidget(
      _wrap(QRow(title: '重复歌曲', subtitle: '3 组', onTap: () {})),
    );
    final press = tester.widget<prism.ElasticPress>(
      find.byType(prism.ElasticPress),
    );
    expect(press.maxPull, 0);
    // 行宽约 390 时 growth=7/390≈0.018，约 1.02 倍
    expect(press.maxGrowth, 7);
  });
}
