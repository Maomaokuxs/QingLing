import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/services/online/online_service.dart';
import 'package:song_dedup/services/playlist_service.dart';
import 'package:song_dedup/ui/qingling_ui.dart';

/// 弹窗/菜单锚定审计清单（防回归，改菜单先对一遍）：
/// - 边栏歌单长按：条目 Builder context（本地/在线页共用边栏）。
/// - 在线歌曲长按/更多：行 Builder context。
/// - 在线歌单长按/更多：行 Builder context。
/// - 歌单列表/详情更多、睡眠定时（设置/播放页）：按钮 Builder context。
/// - 平台/音质/设置下拉：QDropdown 胶囊自身 Builder context。
/// - 排序/分组卡菜单：按钮 Builder context。
/// - 音源行：无菜单，长按手柄拖动排序；设置/删除为居中对话框。
/// - 播放队列/加入歌单/歌曲详情：底部弹层，SafeArea+限高。
/// - 搜索结果行复用在线歌曲/歌单行，锚定同上。
/// 统一规矩：qShowMenu 的 context 必须是触发条目/按钮
/// 自身的 Builder context，禁止传整页/整层 context。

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
  TestWidgetsFlutterBinding.ensureInitialized();

  group('菜单定位 qMenuPosition', () {
    test('锚点靠顶：菜单在锚点下方，不压状态栏', () {
      final pos = qMenuPosition(
        anchor: const Rect.fromLTWH(300, 60, 60, 44),
        overlaySize: const Size(390, 800),
        width: 196,
        itemCount: 3,
        topInset: 24,
        bottomInset: 20,
      );
      expect(pos.top, 60 + 44 + 8);
      expect(pos.top, greaterThanOrEqualTo(24 + 12));
      expect(pos.left, 360 - 196);
    });

    test('锚点靠底：菜单翻到锚点上方，不压底部手势条', () {
      final pos = qMenuPosition(
        anchor: const Rect.fromLTWH(16, 700, 340, 60),
        overlaySize: const Size(390, 800),
        width: 196,
        itemCount: 5,
        topInset: 24,
        bottomInset: 34,
      );
      expect(pos.top + pos.height, lessThanOrEqualTo(700 - 8));
      expect(pos.top + pos.height, lessThanOrEqualTo(800 - 34 - 12));
    });

    test('锚点靠左：左缘 clamp 12；项多限高内滚动', () {
      final pos = qMenuPosition(
        anchor: const Rect.fromLTWH(0, 100, 80, 44),
        overlaySize: const Size(390, 800),
        width: 196,
        itemCount: 30,
        topInset: 24,
        bottomInset: 20,
      );
      expect(pos.left, 12);
      expect(pos.height, lessThanOrEqualTo(800 * 0.7));
      expect(pos.top, greaterThanOrEqualTo(36));
      expect(pos.top + pos.height, lessThanOrEqualTo(800 - 20 - 12));
    });
  });

  testWidgets('条目锚定：长按靠底条目，菜单贴条目上方弹出', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _wrap(
        Align(
          alignment: Alignment.bottomCenter,
          child: Builder(
            builder: (rowContext) => GestureDetector(
              behavior: HitTestBehavior.opaque,
              onLongPress: () => qShowMenu<String>(
                rowContext,
                items: const [QMenuItem('rename', '重命名')],
              ),
              child: const SizedBox(
                width: 340,
                height: 60,
                child: Text('歌单条目'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.longPress(find.text('歌单条目'));
    await tester.pumpAndSettle();
    final menuTop = tester.getTopLeft(find.text('重命名')).dy;
    final rowTop = tester.getTopLeft(find.text('歌单条目')).dy;
    // 菜单在条目上方，且不冲出屏幕底部。
    expect(menuTop, lessThan(rowTop));
    expect(tester.getBottomLeft(find.text('重命名')).dy, lessThan(800));
  });

  group('歌单封面', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      PlaylistService.resetForTest();
      await PlaylistService.load();
    });

    test('创建带封面落盘往返，旧 JSON 无封面兼容', () async {
      final created = await PlaylistService.create(
        '在线歌单',
        artworkUrl: 'https://img.example/cover.jpg',
      );
      final raw = PlaylistService.encodePlaylists(
        PlaylistService.playlists.value,
      );
      final decoded = PlaylistService.decodePlaylists(raw);
      expect(
        decoded.firstWhere((p) => p.id == created!.id).artworkUrl,
        'https://img.example/cover.jpg',
      );
      // 旧数据无 artworkUrl 字段不报错。
      final legacy = PlaylistService.decodePlaylists(
        jsonEncode([
          {'id': 'pl_old', 'name': '旧歌单', 'entries': []},
        ]),
      );
      expect(legacy.last.artworkUrl, isNull);
      expect(legacy.last.effectiveArtworkUrl, isNull);
    });

    test('旧歌单自愈：借首曲封面落盘，已有封面不覆盖', () async {
      final created = await PlaylistService.create('旧在线歌单');
      // 直接塞带封面的在线条目模拟旧歌单。
      final withEntry = Playlist(
        id: created!.id,
        name: created.name,
        createdAt: created.createdAt,
        entries: [
          PlaylistEntry(
            path: 'online://src/1',
            title: '歌',
            artist: '歌手',
            album: '',
            durationMs: 0,
            onlineId: '1',
            sourceId: 'src',
            artworkUrl: 'https://img.example/song.jpg',
          ),
        ],
      );
      PlaylistService.playlists.value = [PlaylistService.favorites, withEntry];
      expect(withEntry.effectiveArtworkUrl, 'https://img.example/song.jpg');
      expect(await PlaylistService.healArtworkUrl(created.id), isTrue);
      expect(
        PlaylistService.byId(created.id)!.artworkUrl,
        'https://img.example/song.jpg',
      );
      // 已有封面再自愈不写、不覆盖。
      expect(await PlaylistService.healArtworkUrl(created.id), isFalse);
      expect(await PlaylistService.setArtworkUrl(created.id, ''), isFalse);
    });
  });

  test('封面失败重试判定：间隔内不重试，过间隔重试', () {
    final now = DateTime(2026, 12, 30, 22, 30);
    expect(OnlineService.shouldRetryCover(null, now), isTrue);
    expect(
      OnlineService.shouldRetryCover(
        now.subtract(const Duration(seconds: 30)),
        now,
      ),
      isFalse,
    );
    expect(
      OnlineService.shouldRetryCover(
        now.subtract(const Duration(seconds: 61)),
        now,
      ),
      isTrue,
    );
  });

  test("封面地址降级候选：酷我大图降小图，其他原样", () {
    expect(
      OnlineService.coverUrlFallbacks(
        "http://img1.kwcdn.kuwo.cn/star/albumcover/500/a/b.jpg",
      ),
      [
        "http://img1.kwcdn.kuwo.cn/star/albumcover/500/a/b.jpg",
        "http://img1.kwcdn.kuwo.cn/star/albumcover/300/a/b.jpg",
        "http://img1.kwcdn.kuwo.cn/star/albumcover/120/a/b.jpg",
      ],
    );
    expect(
      OnlineService.coverUrlFallbacks("https://cdn.example.com/500/a.jpg"),
      ["https://cdn.example.com/500/a.jpg"],
    );
  });
}
