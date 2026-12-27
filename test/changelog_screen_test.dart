import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:song_dedup/screens/changelog_screen.dart';
import 'package:song_dedup/services/update_service.dart';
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
          child: child,
        ),
      ),
    ),
  ),
);

void main() {
  test('parseChangelog 解析全部版本', () {
    final list = UpdateService.parseChangelog(
      '{"versions":[{"version":"0.2.2","date":"2026-12-25","notes":["新图标"]},'
      '{"version":"0.2.1","date":"","notes":["旧条目"]}]}',
    );
    expect(list.length, 2);
    expect(list.first.version, '0.2.2');
    expect(list.first.notes, ['新图标']);
    expect(UpdateService.parseChangelog('bad'), isEmpty);
  });

  testWidgets('更新日志页最新展开、当前徽章、折叠切换', (tester) async {
    await tester.pumpWidget(
      _wrap(
        ChangelogScreen(
          currentVersion: '0.2.2',
          loader: () async => [
            (version: '0.2.2', date: '2026-12-25', notes: ['新图标', '统一存放']),
            (version: '0.2.1', date: '2026-11-10', notes: ['旧条目']),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('更新日志'), findsOneWidget);
    expect(find.text('当前'), findsOneWidget);
    expect(find.text('新图标'), findsOneWidget);
    expect(find.text('旧条目'), findsNothing);
    await tester.tap(find.text('0.2.1'));
    await tester.pumpAndSettle();
    expect(find.text('旧条目'), findsOneWidget);
  });
}
