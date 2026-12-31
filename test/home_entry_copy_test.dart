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

  testWidgets('本地一级菜单无播放，二级逐行点按复制', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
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
      artist: '测试歌手',
      album: '测试专辑',
      durationMs: 200000,
      sizeBytes: 1000000,
      extension: 'mp3',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  showSongDetailsSheet(context, song, onPlay: () {}),
              child: const Text('打开详情'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开详情'));
    await tester.pumpAndSettle();
    // 一级：删除在歌名行右上，收藏/加入歌单压扁格，底部列表两行，无播放
    expect(find.text('删除'), findsOneWidget);
    expect(find.text('收藏'), findsOneWidget);
    expect(find.text('加入歌单'), findsOneWidget);
    expect(find.text('歌曲详情'), findsOneWidget);
    expect(find.text('使用 Lyrico 编辑'), findsOneWidget);
    expect(find.text('播放'), findsNothing);
    expect(find.text('复制路径'), findsNothing);
    // 一级弹层贴合内容：高度远小于旧固定 0.52 屏，
    // 最后一行下方只剩内边距+安全区，无大留白。
    final menuSheet = tester.getRect(find.byType(BottomSheet));
    expect(menuSheet.height, lessThan(844 * 0.45));
    final lastRow = tester.getRect(find.text('使用 Lyrico 编辑'));
    expect(menuSheet.bottom - lastRow.bottom, lessThan(64));

    await tester.tap(find.text('歌曲详情'));
    await tester.pumpAndSettle();
    // 二级长内容限高滚动：不超 0.92 屏且比一级高。
    final detailSheet = tester.getRect(find.byType(BottomSheet));
    expect(detailSheet.height, lessThanOrEqualTo(844 * 0.92 + 1));
    expect(detailSheet.height, greaterThan(menuSheet.height));
    // 返回一级重新收缩贴合。
    await tester.tap(find.byIcon(QIcons.arrowBack));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byType(BottomSheet)).height,
      lessThan(844 * 0.45),
    );
    await tester.tap(find.text('歌曲详情'));
    await tester.pumpAndSettle();
    // 二级：信息逐行点按复制对应内容
    expect(find.text('歌曲信息 · 点按复制'), findsOneWidget);
    await tester.tap(find.text('测试歌手').last);
    await tester.pump();
    expect(copied, '测试歌手');
    expect(find.text('已复制 ✓'), findsOneWidget);
    expect(find.text('已复制：测试歌手'), findsOneWidget);

    await tester.scrollUntilVisible(find.text('复制路径'), 120);
    await tester.tap(find.text('复制路径'));
    await tester.pump();
    expect(copied, song.path);
    // 提示 2 秒后自动消失
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('已复制 ✓'), findsNothing);
    await tester.pump(const Duration(seconds: 16));
  });

  testWidgets('在线歌一级适配，二级只显真实信息', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final song = SongFile(
      id: 0,
      path: SongFile.onlinePath('src1', 'id1'),
      displayName: '在线曲',
      title: '在线曲',
      artist: '歌手',
      album: '',
      durationMs: 200000,
      sizeBytes: 0,
      extension: '',
      sourceId: 'src1',
      onlineId: 'id1',
      sourceName: '测试来源',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  showSongDetailsSheet(context, song, onPlay: () {}),
              child: const Text('打开详情'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开详情'));
    await tester.pumpAndSettle();
    expect(find.text('收藏'), findsOneWidget);
    expect(find.text('加入歌单'), findsOneWidget);
    expect(find.text('歌曲详情'), findsOneWidget);
    expect(find.text('下载到本地'), findsOneWidget);
    expect(find.text('查看来源'), findsOneWidget);
    expect(find.text('删除'), findsNothing);
    expect(find.text('播放'), findsNothing);
    expect(find.text('复制路径'), findsNothing);
    expect(find.text('使用 Lyrico 编辑'), findsNothing);
    await tester.tap(find.text('歌曲详情'));
    await tester.pumpAndSettle();
    expect(find.text('测试来源'), findsOneWidget);
    expect(find.textContaining('online://'), findsNothing);
    expect(find.text('大小'), findsNothing);
    expect(find.text('重复检查'), findsNothing);
    await tester.pump(const Duration(seconds: 16));
  });
}
