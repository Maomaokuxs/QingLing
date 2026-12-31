import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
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
          child: Scaffold(body: child),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('边栏右滑滑出，点全部歌曲走回调，点内容层收回', (tester) async {
    String? selected = 'unset';
    var visibility = <bool>[];
    final key = GlobalKey<PlaylistDrawerLayerState>();
    await tester.pumpWidget(
      _wrap(
        PlaylistDrawerLayer(
          key: key,
          allSongs: const [],
          selectedPlaylistId: null,
          onlineSelected: true,
          bottomInset: 100,
          onSelectPlaylist: (id) => selected = id,
          onSelectOnline: () {},
          onCreatePlaylist: () {},
          onOpenChanged: visibility.add,
          child: const ColoredBox(
            color: Colors.white,
            child: Center(child: Text('在线内容')),
          ),
        ),
      ),
    );
    expect(key.currentState!.isVisible, isFalse);

    // 整页右滑开边栏（与曲库同手势）。
    final gesture = await tester.startGesture(const Offset(200, 300));
    for (var i = 0; i < 10; i++) {
      await gesture.moveBy(const Offset(16, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 300));
    expect(key.currentState!.isOpen, isTrue);
    expect(visibility, contains(true));
    expect(find.text('全部歌曲'), findsOneWidget);
    expect(find.text('新建歌单'), findsOneWidget);

    // 点全部歌曲：回调带 null（回本地全部歌曲）。
    await tester.tap(find.text('全部歌曲'));
    await tester.pump();
    expect(selected, isNull);

    // 点内容层收回。
    await tester.tapAt(const Offset(320, 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(key.currentState!.isVisible, isFalse);
    expect(visibility.last, isFalse);
  });
}
