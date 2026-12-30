import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/screens/prism_shell.dart';
import 'package:song_dedup/services/player_service.dart';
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
  test('一体底栏高度常量：播放行常驻，播放/无播放同高 137，底边距 12', () {
    expect(QTokens.dockPlayHeight, 77);
    expect(QTokens.dockDividerHeight, 9);
    expect(QTokens.dockTabHeight, 60);
    expect(QTokens.dockCardHeightPlaying, 137);
    expect(QTokens.dockCardHeightIdle, 137);
    expect(QTokens.dockBottomMargin, 12);
    expect(QTokens.dockRadius, 26);
  });

  testWidgets('无 header 时只有选项卡行：图标加文字，选中态与点按保留', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var tapped = -1;
    await tester.pumpWidget(
      _wrap(QFloatingNav(index: 0, onChanged: (i) => tapped = i)),
    );
    await tester.pump();

    final nav = tester.getRect(find.byType(QFloatingNav));
    expect(nav.height, QTokens.dockTabHeight);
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

  testWidgets('一体卡：播放行在上选项卡在下，胶囊分割条即进度条', (tester) async {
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
    // 卡顶无原进度条；胶囊分割条即进度条，填充按比例。
    expect(find.byKey(const ValueKey('q-dock-progress')), findsNothing);
    expect(find.byType(Divider), findsNothing);
    final divider = find.byKey(const ValueKey('q-dock-divider'));
    expect(divider, findsOneWidget);
    expect(tester.getSize(divider).height, QTokens.dockDividerHeight);
    final track = tester.getRect(
      find.descendant(of: divider, matching: find.byType(Container)).first,
    );
    expect(track.height, 4);
    expect(track.left, greaterThan(nav.left));
    expect(track.right, lessThan(nav.right));
    final fill = tester.getRect(
      find.byKey(const ValueKey('q-dock-progress-fill')),
    );
    expect(fill.width, closeTo(track.width * 0.42, 1));
    expect(fill.height, 4);
    final capsule = tester.widget<Container>(
      find.byKey(const ValueKey('q-dock-progress-fill')),
    );
    expect(
      (capsule.decoration! as BoxDecoration).borderRadius,
      BorderRadius.circular(999),
    );
    // 分割条在歌名下方、选项卡上方。
    expect(
      tester.getRect(divider).top,
      greaterThan(tester.getRect(find.text('1376')).bottom),
    );
    expect(
      tester.getRect(divider).bottom,
      lessThan(tester.getRect(find.text('曲库')).top),
    );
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

  testWidgets('无播放播放行常驻：占位封面未播放文案，按钮保留禁用', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _wrap(
        QFloatingNav(
          index: 0,
          onChanged: (_) {},
          header: const QDockPlayRow(
            song: null,
            playing: false,
            progress: 0,
            onOpen: null,
            onPrevious: null,
            onToggle: null,
            onNext: null,
            onQueue: null,
          ),
        ),
      ),
    );
    await tester.pump();

    // 与播放时同高，底栏不跳变；胶囊分隔仍在。
    expect(
      tester.getRect(find.byType(QFloatingNav)).height,
      QTokens.dockCardHeightIdle,
    );
    expect(find.byKey(const ValueKey('q-dock-divider')), findsOneWidget);
    // 无播放胶囊为空槽：填充宽 0。
    expect(
      tester.getRect(find.byKey(const ValueKey('q-dock-progress-fill'))).width,
      0,
    );
    expect(find.text('未在播放'), findsOneWidget);
    expect(find.text('选择一首歌曲开始播放'), findsOneWidget);
    expect(find.byType(QCover), findsOneWidget);
    for (final icon in [
      QIcons.previous,
      QIcons.play,
      QIcons.next,
      QIcons.queue,
    ]) {
      expect(find.byIcon(icon), findsOneWidget);
    }
    // 点禁用按钮与占位行不报错、不打开任何东西。
    await tester.tap(find.byIcon(QIcons.play));
    await tester.tap(find.text('未在播放'));
    await tester.pump();
    expect(find.text('未在播放'), findsOneWidget);
  });

  testWidgets('底栏直接套标签栏胶囊急停水撞边界', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var index = 0;
    await tester.pumpWidget(
      _wrap(
        StatefulBuilder(
          builder: (context, setState) => QFloatingNav(
            index: index,
            onChanged: (i) => setState(() => index = i),
          ),
        ),
      ),
    );
    await tester.pump();
    Positioned capsule() => tester.widget<Positioned>(
      find
          .descendant(
            of: find.byType(QFloatingNav),
            matching: find.byType(Positioned),
          )
          .first,
    );
    const itemW = (390 - 20) / 3;
    expect(capsule().width, closeTo(itemW, 0.01));
    await tester.tap(find.text('我的'));
    // 加速经过中间「整理」时不变形、不拉长尾巴。
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(capsule().width, closeTo(itemW, 0.01));
    expect(capsule().top, 7);
    // 急停撞右边界：前缘钉住右端，横向收窄、纵向膨大。
    for (var i = 0; i < 18; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    final hit = capsule();
    expect(hit.width, lessThan(itemW));
    expect(hit.left! + hit.width!, closeTo(370, 0.01));
    expect(hit.top, lessThan(7));
    // 一次惯性后恢复一格宽落位。
    await tester.pumpAndSettle();
    expect(capsule().width, closeTo(itemW, 0.01));
    expect(capsule().left, closeTo(itemW * 2, 0.01));
    expect(capsule().top, 7);
  });

  testWidgets('副标题状态机：加载/换源波浪，失败停波浪，成功恢复', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Widget row(OnlineResolveState state) => _wrap(
      QDockPlayRow(
        song: _song(),
        playing: false,
        resolveState: state,
        progress: 0.42,
        onOpen: () {},
        onPrevious: () {},
        onToggle: () {},
        onNext: () {},
        onQueue: () {},
      ),
    );
    // 点播解析中：波浪 + 正在加载。
    await tester.pumpWidget(row(OnlineResolveState.loading));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const ValueKey('q-dock-wave')), findsOneWidget);
    expect(find.text('正在加载…'), findsOneWidget);
    // 换源重试：波浪 + 正在换源。
    await tester.pumpWidget(row(OnlineResolveState.switching));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const ValueKey('q-dock-wave')), findsOneWidget);
    expect(find.text('正在换源…'), findsOneWidget);
    // 失败：停波浪回直条，副标题播放失败。
    await tester.pumpWidget(row(OnlineResolveState.failed));
    await tester.pump();
    expect(find.byKey(const ValueKey('q-dock-wave')), findsNothing);
    expect(find.byKey(const ValueKey('q-dock-progress-fill')), findsOneWidget);
    expect(find.text('播放失败'), findsOneWidget);
    // 成功/无状态：恢复歌手·格式。
    await tester.pumpWidget(row(OnlineResolveState.none));
    await tester.pump();
    expect(find.text('ANU · FLAC'), findsOneWidget);
    expect(find.textContaining('播放失败'), findsNothing);
  });
}
