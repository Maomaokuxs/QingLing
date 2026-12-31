import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/screens/pending_fix_screen.dart';
import 'package:song_dedup/services/audio_scanner.dart';
import 'package:song_dedup/services/pending_fix_service.dart';
import 'package:song_dedup/services/scan_coordinator.dart';
import 'package:song_dedup/services/settings_service.dart';
import 'package:song_dedup/services/spectral_analysis_service.dart';
import 'package:song_dedup/ui/qingling_ui.dart';

SongFile mk(
  String path, {
  String title = '歌',
  String artist = '歌手',
  String album = '专辑',
  String ext = 'mp3',
  bool fake = false,
}) {
  final s = SongFile(
    id: 1,
    path: path,
    displayName: path.split('/').last,
    title: title,
    artist: artist,
    album: album,
    durationMs: 200000,
    sizeBytes: 8000000,
    extension: ext,
    dateModified: 100,
  );
  if (fake) {
    // 截止 16kHz / 44.1kHz 采样，比值远低于 0.85，判假无损
    s.spectral = SpectralResult(cutoffHz: 16000, sampleRate: 44100);
  }
  return s;
}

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
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmpDir;
  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('qingling_pending_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmpDir.path,
        );
    // 封面加载与封面歌词检测走 scan 通道：封面给空、检测给齐全
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('song_dedup/scan'), (
          call,
        ) async {
          if (call.method == 'mediaTags') {
            return {'hasCover': true, 'hasLyrics': true};
          }
          return null;
        });
    SharedPreferences.setMockInitialValues({});
    await SettingsService.load();
    SettingsService.spectralEnabledNotifier.value = false;
  });

  group('computePendingFix', () {
    test('四类分组：无封面/无歌词/标签不全/假无损，待检测不算数', () {
      final noCover = mk('/m/a.mp3', title: '甲');
      final noLyrics = mk('/m/b.mp3', title: '乙');
      final noTags = mk('/m/c.mp3', title: '丙', artist: '<unknown>', album: '');
      final fake = mk('/m/d.flac', title: '丁', ext: 'flac', fake: true);
      final unchecked = mk('/m/e.mp3', title: '戊');
      final fine = mk('/m/f.mp3', title: '己');
      final songs = [noCover, noLyrics, noTags, fake, unchecked, fine];
      final hasCover = {
        for (final s in songs)
          if (s != unchecked) s.path: s != noCover,
      };
      final hasLyrics = {
        for (final s in songs)
          if (s != unchecked) s.path: s != noLyrics,
      };

      final r = computePendingFix(
        songs: songs,
        hasCover: hasCover,
        hasLyrics: hasLyrics,
        spectralEnabled: true,
      );
      expect(r.of(PendingFixKind.noCover), [noCover]);
      expect(r.of(PendingFixKind.noLyrics), [noLyrics]);
      expect(r.of(PendingFixKind.incompleteTags), [noTags]);
      expect(r.of(PendingFixKind.fakeLossless), [fake]);
      // 未检测的不进任何一类，只计待检测
      expect(r.uncheckedCount, 1);
      expect(r.totalSongs, 4);
    });

    test('假无损检测关：已有结果也不列', () {
      final fake = mk('/m/d.flac', ext: 'flac', fake: true);
      final r = computePendingFix(
        songs: [fake],
        hasCover: {fake.path: true},
        hasLyrics: {fake.path: true},
        spectralEnabled: false,
      );
      expect(r.countOf(PendingFixKind.fakeLossless), 0);
      expect(r.isEmpty, isTrue);
    });

    test('同一首命中多类只算一次，标签缺失判定含 unknown', () {
      final s = mk('/m/a.mp3', artist: 'unknown', album: '  ');
      final r = computePendingFix(
        songs: [s],
        hasCover: {s.path: false},
        hasLyrics: {s.path: false},
        spectralEnabled: false,
      );
      expect(r.totalSongs, 1);
      expect(r.countOf(PendingFixKind.noCover), 1);
      expect(r.countOf(PendingFixKind.noLyrics), 1);
      expect(r.countOf(PendingFixKind.incompleteTags), 1);
      expect(missingTagLabel(s), '缺歌手、专辑');
      expect(missingTagLabel(mk('/m/b.mp3', album: '')), '缺专辑');
      expect(isMissingTagValue('<Unknown>'), isTrue);
      expect(isMissingTagValue('周杰伦'), isFalse);
    });
  });

  group('PendingFixScreen', () {
    ScanCoordinator coordinatorWith(List<SongFile> songs) {
      final c = ScanCoordinator(
        scanAll:
            ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async =>
                ScanAllResult(songs),
      );
      c.allSongs = songs;
      c.totalSongs = songs.length;
      return c;
    }

    testWidgets('分组展示：首组默认展开，点组头展开另一组', (tester) async {
      final noCover = mk('/m/a.mp3', title: '没封面的歌');
      final noTags = mk('/m/c.mp3', title: '没标签的歌', artist: '<unknown>');
      final c = coordinatorWith([noCover, noTags]);
      c.hasCoverMap.addAll({noCover.path: false, noTags.path: true});
      c.hasLyricsMap.addAll({noCover.path: true, noTags.path: true});

      await tester.pumpWidget(_wrap(PendingFixScreen(coordinator: c)));
      await tester.pump();
      expect(find.text('待完善'), findsOneWidget);
      expect(find.text('无封面'), findsOneWidget);
      expect(find.text('标签不全'), findsOneWidget);
      // 首组（无封面）默认展开，歌曲行可见；标签组未展开
      expect(find.text('没封面的歌'), findsOneWidget);
      expect(find.text('没标签的歌'), findsNothing);

      await tester.tap(find.text('标签不全'));
      await tester.pump();
      expect(find.text('没标签的歌'), findsOneWidget);
      expect(find.textContaining('缺歌手'), findsOneWidget);
    });

    testWidgets('全齐全显示空状态', (tester) async {
      final fine = mk('/m/f.mp3', title: '齐全的歌');
      final c = coordinatorWith([fine]);
      c.hasCoverMap[fine.path] = true;
      c.hasLyricsMap[fine.path] = true;
      await tester.pumpWidget(_wrap(PendingFixScreen(coordinator: c)));
      await tester.pump();
      expect(find.text('都齐全了'), findsOneWidget);
    });

    testWidgets('未检测完显示待检测不假装齐全，检测完自动更新', (tester) async {
      final unknown = mk('/m/e.mp3', title: '没查过的歌');
      final c2 = coordinatorWith([unknown]);
      // 进页面会触发检测，mock 通道回齐全结果；先不 pump 完检测，
      // 初始帧应是待检测而不是都齐全了
      await tester.pumpWidget(_wrap(PendingFixScreen(coordinator: c2)));
      expect(find.text('还在检测'), findsOneWidget);
      // 检测含真实文件 IO：真实异步与假时钟交替推进，直到检测跑完
      for (
        var i = 0;
        i < 100 && (c2.pendingFix.uncheckedCount > 0 || c2.mediaTagsChecking);
        i++
      ) {
        await tester.runAsync(
          () => Future.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pump();
      expect(find.text('都齐全了'), findsOneWidget);
    });

    testWidgets('点歌跳 Lyrico，保存回来重扫后自动划掉', (tester) async {
      var songs = [mk('/m/c.mp3', title: '没标签的歌', artist: '<unknown>')];
      final c = ScanCoordinator(
        scanAll:
            ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async =>
                ScanAllResult(songs),
      );
      c.allSongs = songs;
      c.totalSongs = 1;
      c.hasCoverMap[songs.first.path] = true;
      c.hasLyricsMap[songs.first.path] = true;

      var editedPath = '';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('song_dedup/system'), (
            call,
          ) async {
            if (call.method == 'editWithLyrico') {
              editedPath = (call.arguments as Map)['path'] as String;
              // 模拟在 Lyrico 里把歌手补好
              songs = [mk('/m/c.mp3', title: '没标签的歌', artist: '歌手')];
              return {'saved': true};
            }
            return null;
          });

      await tester.pumpWidget(_wrap(PendingFixScreen(coordinator: c)));
      await tester.pump();
      expect(find.text('没标签的歌'), findsOneWidget);

      await tester.tap(find.text('没标签的歌'));
      await tester.pump();
      // 编辑+失效+重扫含真实文件 IO：真实异步与假时钟交替推进
      for (
        var i = 0;
        i < 250 && (c.scanning || c.mediaTagsChecking || !c.pendingFix.isEmpty);
        i++
      ) {
        await tester.runAsync(
          () => Future.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(editedPath, '/m/c.mp3');
      // 重扫后标签齐全、封面歌词重查齐全，队列划掉变空状态
      expect(find.text('都齐全了'), findsOneWidget);
      expect(c.pendingFix.isEmpty, isTrue);
    });
  });
}
