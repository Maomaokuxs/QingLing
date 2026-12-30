import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/screens/online_screen.dart';
import 'package:song_dedup/services/online/online_models.dart';
import 'package:song_dedup/services/online/online_service.dart';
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
  testWidgets('音源列表正常显示：长按拖动监听器带 key，不灰盒', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final old = OnlineService.sourcesNotifier.value;
    OnlineService.sourcesNotifier.value = const [
      OnlineSourceMeta(id: 'a', platform: '源甲'),
      OnlineSourceMeta(id: 'b', platform: '源乙'),
    ];
    addTearDown(() => OnlineService.sourcesNotifier.value = old);

    await tester.pumpWidget(_wrap(const SourceManageBody()));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text('源甲'), findsOneWidget);
    expect(find.text('源乙'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('source-a')),
      findsOneWidget,
    );
    expect(
      tester.widget(find.byKey(const ValueKey('source-a'))),
      isA<ReorderableDelayedDragStartListener>(),
    );
  });
}
