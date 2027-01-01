import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:song_dedup/screens/online_screen.dart';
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
  testWidgets('懒加载卡片只构建可见行，滚动后才构建后续行', (tester) async {
    final built = <int>{};
    await tester.pumpWidget(
      _wrap(
        CustomScrollView(
          slivers: [
            OnlineLazyCardSliver(
              itemCount: 100,
              itemBuilder: (context, i) {
                built.add(i);
                return SizedBox(height: 70, child: Text('行 $i'));
              },
            ),
          ],
        ),
      ),
    );
    // 卡片外观走 DecoratedSliver 整段装饰，不再整表 QCard。
    expect(find.byType(DecoratedSliver), findsOneWidget);
    expect(find.byType(QCard), findsNothing);
    // 首帧只构建可见加预取范围，远未全量 100 行。
    expect(built.length, lessThan(30));
    expect(built.contains(99), isFalse);
    expect(find.text('行 0'), findsOneWidget);

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -3000));
    await tester.pumpAndSettle();
    // 滚动后构建到更后面的行。
    expect(built.any((i) => i > 30), isTrue);
  });
}
