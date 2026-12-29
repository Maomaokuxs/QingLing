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
  testWidgets('顶部标签胶囊滑动切换且内容滑入', (tester) async {
    var index = 0;
    await tester.pumpWidget(
      _wrap(
        StatefulBuilder(
          builder: (context, setState) => Column(
            children: [
              QElasticTabs(
                labels: const ['歌曲', '专辑', '艺术家', '歌单'],
                index: index,
                capsuleColor: Colors.white,
                onChanged: (i) => setState(() => index = i),
              ),
              Expanded(
                child: QTabContentTransition(
                  switchKey: index,
                  direction: 1,
                  child: Text('内容 $index'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    Positioned capsule() => tester.widget<Positioned>(
      find
          .descendant(
            of: find.byType(QElasticTabs),
            matching: find.byType(Positioned),
          )
          .first,
    );

    await tester.tap(find.text('歌单'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(index, 3);
    expect(find.text('内容 3'), findsOneWidget);
    // 动画中途内容未完全不透明，滑入淡入在进行。
    final opacity = tester.widget<Opacity>(
      find
          .descendant(
            of: find.byType(QTabContentTransition),
            matching: find.byType(Opacity),
          )
          .first,
    );
    expect(opacity.opacity, lessThan(1));
    // 加速行进中不变形、不拉长尾巴，保持一格宽。
    await tester.pump(const Duration(milliseconds: 280));
    expect(capsule().width, closeTo(800 / 4, 0.01));
    expect(capsule().top, 0);
    // 急停撞到右边界：前缘钉住右端，横向收窄、纵向膨大。
    await tester.pump(const Duration(milliseconds: 180));
    final hit = capsule();
    expect(hit.width, lessThan(800 / 4));
    expect(hit.left! + hit.width!, closeTo(800, 0.01));
    expect(hit.top, lessThan(0));
    await tester.pumpAndSettle();
    // 一次惯性后恢复一格宽落位，不反复抖动。
    expect(capsule().width, closeTo(800 / 4, 0.01));
    expect(capsule().left, closeTo(800 / 4 * 3, 0.01));
    expect(capsule().top, 0);
    final settled = tester.widget<Opacity>(
      find
          .descendant(
            of: find.byType(QTabContentTransition),
            matching: find.byType(Opacity),
          )
          .first,
    );
    expect(settled.opacity, 1);
  });
}
