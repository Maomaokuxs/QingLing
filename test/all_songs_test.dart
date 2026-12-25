import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/screens/all_songs_screen.dart';

SongFile _mk(
  String path, {
  String title = 'Test',
  String artist = 'A',
  String album = '',
  int durationMs = 200000,
}) {
  final name = path.split('/').last;
  return SongFile(
    id: 0,
    path: path,
    displayName: name,
    title: title,
    artist: artist,
    album: album,
    durationMs: durationMs,
    sizeBytes: 1000000,
    extension: 'flac',
  );
}

List<SongFile> _songs() => [
      _mk('/storage/emulated/0/Music/qingtian.flac',
          title: '晴天', artist: '周杰伦', album: '叶惠美', durationMs: 269000),
      _mk('/storage/emulated/0/Music/qilixiang.flac',
          title: '七里香', artist: '周杰伦', album: '七里香', durationMs: 240000),
      _mk('/storage/emulated/0/Music/pingju.flac',
          title: '萍聚', artist: '李翊君', album: '萍聚', durationMs: 200000),
    ];

Future<void> _pump(WidgetTester tester) async {
  await tester.pumpWidget(
    MaterialApp(
      home: AllSongsScreen(songs: _songs(), onTapSong: (_) {}),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('全部歌曲页：列出全部歌曲并显示总数', (tester) async {
    await _pump(tester);
    expect(find.text('晴天'), findsOneWidget);
    expect(find.text('七里香'), findsOneWidget);
    expect(find.text('萍聚'), findsOneWidget);
    expect(find.text('共 3 首'), findsOneWidget);
  });

  testWidgets('全部歌曲页：搜索标题过滤', (tester) async {
    await _pump(tester);
    await tester.enterText(find.byType(TextField), '晴天');
    await tester.pumpAndSettle();
    // 搜索框里也有“晴天”输入，断言限定到列表内
    final inList = find.descendant(
      of: find.byType(ListView),
      matching: find.text('晴天'),
    );
    expect(inList, findsOneWidget);
    expect(find.text('七里香'), findsNothing);
    expect(find.text('萍聚'), findsNothing);
  });

  testWidgets('全部歌曲页：搜索歌手过滤', (tester) async {
    await _pump(tester);
    await tester.enterText(find.byType(TextField), '周杰伦');
    await tester.pumpAndSettle();
    expect(find.text('晴天'), findsOneWidget);
    expect(find.text('七里香'), findsOneWidget);
    expect(find.text('萍聚'), findsNothing);
  });

  testWidgets('全部歌曲页：搜不到时提示没有匹配的歌曲', (tester) async {
    await _pump(tester);
    await tester.enterText(find.byType(TextField), '不存在的歌');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的歌曲'), findsOneWidget);
  });

  testWidgets('全部歌曲页：点一首回调 onTapSong', (tester) async {
    SongFile? tapped;
    await tester.pumpWidget(
      MaterialApp(
        home: AllSongsScreen(
          songs: _songs(),
          onTapSong: (s) => tapped = s,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('萍聚'));
    await tester.pumpAndSettle();
    expect(tapped?.title, '萍聚');
  });
}
