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
  testWidgets('来回拉扯蓄力后拉到顶发射简约播放器', (tester) async {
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

    // 单拉到顶不蓄力不发射。
    var g = await tester.startGesture(center);
    for (var i = 0; i < 14; i++) {
      await g.moveBy(const Offset(0, -10));
    }
    await tester.pump();
    expect(launched, 0);
    await g.up();
    await tester.pumpAndSettle();

    // 来回拉扯攒反转，最后一下拉到顶发射。
    g = await tester.startGesture(center);
    for (var i = 0; i < 7; i++) {
      for (var j = 0; j < 6; j++) {
        await g.moveBy(Offset(0, i.isEven ? -10 : 10));
      }
      await tester.pump(const Duration(milliseconds: 16));
    }
    for (var j = 0; j < 16; j++) {
      await g.moveBy(const Offset(0, -10));
    }
    await tester.pump();
    expect(launched, 1);
    await g.up();
    await tester.pumpAndSettle();
  });
}
