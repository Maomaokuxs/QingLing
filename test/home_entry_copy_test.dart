import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/screens/home_screen.dart';
import 'package:song_dedup/ui/qingling_ui.dart';
import 'package:song_dedup/widgets/song_details_sheet.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('决策页顶栏无全部歌曲与设置跨界入口', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('全部歌曲'), findsNothing);
    expect(find.byIcon(QIcons.settings), findsNothing);
    expect(find.byIcon(QIcons.recycle), findsOneWidget);
  });

  testWidgets('详情页复制路径后弹层内显示路径已复制提示', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    final song = SongFile(
      id: 1,
      path: '/storage/emulated/0/Music/test.mp3',
      displayName: 'test.mp3',
      title: '测试曲',
      artist: '测试',
      album: '',
      durationMs: 200000,
      sizeBytes: 1000000,
      extension: 'mp3',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showSongDetailsSheet(
                context,
                song,
                onPlay: () {},
              ),
              child: const Text('打开详情'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开详情'));
    await tester.pumpAndSettle();
    expect(find.text('复制路径'), findsOneWidget);
    await tester.tap(find.text('复制路径'));
    await tester.pump();
    expect(copied, song.path);
    expect(find.text('路径已复制'), findsOneWidget);
    // 提示 2 秒后自动消失
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('路径已复制'), findsNothing);
    await tester.pump(const Duration(seconds: 16));
  });
}
