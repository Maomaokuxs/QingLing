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

SongFile _song() => SongFile(
  id: 1,
  path: '/music/1376.flac',
  displayName: '1376.flac',
  title: '1376',
  artist: 'ANU',
  album: '',
  durationMs: 200000,
  sizeBytes: 20000000,
  extension: 'flac',
);

void main() {
  test('一体底栏高度常量：播放 129 / 无播放 60，底边距 12', () {
    expect(QTokens.dockPlayHeight, 68);
    expect(QTokens.dockTabHeight, 60);
    expect(QTokens.dockCardHeightPlaying, 129);
    expect(QTokens.dockCardHeightIdle, 60);
    expect(QTokens.dockBottomMargin, 12);
    expect(QTokens.dockRadius, 26);
  });

  testWidgets('无播放只剩选项卡行：图标加文字，选中态与点按保留', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var tapped = -1;
    await tester.pumpWidget(
      _wrap(QFloatingNav(index: 0, onChanged: (i) => tapped = i)),
    );
    await tester.pump();

    final nav = tester.getRect(find.byType(QFloatingNav));
    expect(nav.height, QTokens.dockCardHeightIdle);
    for (final label in ['曲库', '整理', '我的']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    for (final icon in [QIcons.library, QIcons.organize, QIcons.mine]) {
      expect(find.byIcon(icon), findsOneWidget);
    }
    // 选中项高亮色，未选 muted（主题变量，不写死色值断言）。
    final ctx = tester.element(find.byType(QFloatingNav));
    final t = QTokens.of(ctx);
    expect(tester.widget<Text>(find.text('曲库')).style?.color, t.primary);
    expect(tester.widget<Text>(find.text('整理')).style?.color, t.muted);

    await tester.tap(find.text('整理'));
    expect(tapped, 1);
  });

  testWidgets('一体卡：播放行在上选项卡在下共用一张卡，进度贴卡顶', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final calls = <String>[];
    await tester.pumpWidget(
      _wrap(
        QFloatingNav(
          index: 0,
          onChanged: (_) {},
          header: QDockPlayRow(
            song: _song(),
            playing: true,
            progress: 0.42,
            onOpen: () => calls.add('open'),
            onPrevious: () => calls.add('prev'),
            onToggle: () => calls.add('toggle'),
            onNext: () => calls.add('next'),
            onQueue: () => calls.add('queue'),
          ),
        ),
      ),
    );
    await tester.pump();

    final nav = tester.getRect(find.byType(QFloatingNav));
    expect(nav.height, QTokens.dockCardHeightPlaying);
    // 进度贴卡顶全宽，已播段按比例。
    final prog = tester.getRect(find.byKey(const ValueKey('q-dock-progress')));
    expect(prog.top, nav.top);
    expect(prog.left, nav.left);
    expect(prog.right, nav.right);
    expect(prog.height, 3);
    final fill = tester.getRect(
      find.byKey(const ValueKey('q-dock-progress-fill')),
    );
    expect(fill.width, closeTo(prog.width * 0.42, 1));
    // 播放行在选项卡上方，中间有分隔线。
    expect(find.byType(Divider), findsOneWidget);
    expect(tester.getRect(find.text('1376')).bottom, lessThan(nav.bottom));
    expect(
      tester.getRect(find.text('1376')).bottom,
      lessThan(tester.getRect(find.text('曲库')).top),
    );
    expect(find.text('ANU · FLAC'), findsOneWidget);

    // 按钮全保留且顺序为上一首/暂停/下一首/队列。
    final prev = tester.getRect(find.byIcon(QIcons.previous));
    final pause = tester.getRect(find.byIcon(QIcons.pause));
    final next = tester.getRect(find.byIcon(QIcons.next));
    final queue = tester.getRect(find.byIcon(QIcons.queue));
    expect(prev.center.dx, lessThan(pause.center.dx));
    expect(pause.center.dx, lessThan(next.center.dx));
    expect(next.center.dx, lessThan(queue.center.dx));
    for (final label in ['上一首', '暂停', '下一首', '播放队列']) {
      expect(find.bySemanticsLabel(label), findsOneWidget, reason: label);
    }

    await tester.tap(find.byIcon(QIcons.previous));
    await tester.tap(find.byIcon(QIcons.pause));
    await tester.tap(find.byIcon(QIcons.next));
    await tester.tap(find.byIcon(QIcons.queue));
    expect(calls, ['prev', 'toggle', 'next', 'queue']);
    // 点歌名区打开全屏（按钮外区域）。
    await tester.tap(find.text('1376'));
    expect(calls.last, 'open');
  });
}
