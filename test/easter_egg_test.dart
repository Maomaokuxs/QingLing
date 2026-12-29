import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/screens/prism_shell.dart';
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
          child: Scaffold(
            body: Align(alignment: Alignment.bottomCenter, child: child),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('拉到底保持3秒发射，没按住重新计数', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var launched = 0;
    await tester.pumpWidget(
      _wrap(
        QDockPlayRow(
          song: SongFile(
            id: 1,
            path: '/music/1376.flac',
            displayName: '1376.flac',
            title: '1376',
            artist: 'ANU',
            album: '',
            durationMs: 200000,
            sizeBytes: 20000000,
            extension: 'flac',
          ),
          playing: true,
          progress: 0.42,
          onOpen: () {},
          onPrevious: () {},
          onToggle: () {},
          onNext: () {},
          onQueue: () {},
          onLaunch: () => launched++,
        ),
      ),
    );
    await tester.pump();
    final center = tester.getCenter(find.text('1376'));

    // 拉到底保持不到 3 秒松手：不发射，计数清零。
    var g = await tester.startGesture(center);
    for (var i = 0; i < 10; i++) {
      await g.moveBy(const Offset(0, 10));
    }
    await tester.pump(const Duration(milliseconds: 2900));
    expect(launched, 0);
    await g.up();
    await tester.pump(const Duration(milliseconds: 500));
    expect(launched, 0);

    // 重新拉到底，这次保持满 3 秒才发射（重新计数）。
    await tester.pumpAndSettle();
    g = await tester.startGesture(tester.getCenter(find.text('1376')));
    for (var i = 0; i < 10; i++) {
      await g.moveBy(const Offset(0, 10));
    }
    for (var i = 0; i < 180; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(launched, 0);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(launched, 1);
    await g.up();
    await tester.pumpAndSettle();
  });
}
