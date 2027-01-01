import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/models/duplicate_group.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/screens/pending_fix_screen.dart';
import 'package:song_dedup/screens/prism_shell.dart';
import 'package:song_dedup/services/audio_scanner.dart';
import 'package:song_dedup/services/pending_fix_service.dart';
import 'package:song_dedup/services/scan_coordinator.dart';
import 'package:song_dedup/services/settings_service.dart';
import 'package:song_dedup/services/spectral_analysis_service.dart';
import 'package:song_dedup/ui/qingling_ui.dart';

SongFile _song(String path, {bool fake = false}) {
  final song = SongFile(
    id: 1,
    path: path,
    displayName: path.split('/').last,
    title: path.split('/').last,
    artist: '歌手',
    album: '专辑',
    durationMs: 200000,
    sizeBytes: 8000000,
    extension: path.split('.').last,
    dateModified: 100,
  );
  if (fake) {
    song.spectral = SpectralResult(cutoffHz: 16000, sampleRate: 44100);
  }
  return song;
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
    tmpDir = await Directory.systemTemp.createTemp('qingling_nav37_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmpDir.path,
        );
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
    SettingsService.scanAllDirsNotifier.value = true;
    SettingsService.scanDirsNotifier.value = [];
    SettingsService.spectralEnabledNotifier.value = false;
  });

  tearDown(() async {
    SettingsService.scanAllDirsNotifier.value = true;
    SettingsService.scanDirsNotifier.value = [];
    SettingsService.spectralEnabledNotifier.value = false;
    if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
  });

  group('#13 扫描范围空守卫', () {
    test('hasEmptyScope 只认非全库且无有效目录', () {
      expect(
        AudioScanner.hasEmptyScope(scanAllDirs: true, scanDirs: []),
        isFalse,
      );
      expect(
        AudioScanner.hasEmptyScope(scanAllDirs: false, scanDirs: []),
        isTrue,
      );
      expect(
        AudioScanner.hasEmptyScope(scanAllDirs: false, scanDirs: [' ', '']),
        isTrue,
      );
      expect(
        AudioScanner.hasEmptyScope(
          scanAllDirs: false,
          scanDirs: ['/storage/emulated/0/Music'],
        ),
        isFalse,
      );
    });

    test('协调器空范围不启动扫描、不覆盖上次结果、明确报错', () async {
      var scanCalls = 0;
      final coordinator = ScanCoordinator(
        scanAll:
            ({
              bool includeShort = false,
              scanAllDirs,
              scanDirs,
              cachedSongs,
              onMediaProgress,
            }) async {
              scanCalls++;
              return ScanAllResult(const []);
            },
      );
      final kept = _song('/music/kept.mp3');
      coordinator.allSongs = [kept];
      coordinator.totalSongs = 1;
      Object? reported;
      coordinator.onScanError = (e) => reported = e;

      SettingsService.scanAllDirsNotifier.value = false;
      SettingsService.scanDirsNotifier.value = [];

      expect(await coordinator.scan(), ScanOutcome.failed);
      expect(scanCalls, 0, reason: '空范围不得调用原生扫描');
      expect(coordinator.allSongs, [kept], reason: '上次完整结果不被覆盖');
      expect(coordinator.totalSongs, 1);
      expect(coordinator.scanning, isFalse);
      expect(coordinator.needsRescan, isTrue);
      expect(reported, isA<EmptyScanScopeError>());
      expect(coordinator.lastScanError, isA<EmptyScanScopeError>());
    });

    test('AudioScanner 入口空范围直接抛错（不请求权限不遍历）', () async {
      await expectLater(
        AudioScanner().scanAll(scanAllDirs: false, scanDirs: const []),
        throwsA(isA<EmptyScanScopeError>()),
      );
    });
  });

  test('#26 整组全选计数：只数一个不保留的组', () {
    final a = _song('/music/a.flac');
    final b = _song('/music/b.mp3');
    final c = _song('/music/c.flac');
    final d = _song('/music/d.mp3');
    final groups = [
      DuplicateGroup(key: 'g1', songs: [a, b], displayTitle: '甲', reason: '同名'),
      DuplicateGroup(key: 'g2', songs: [c, d], displayTitle: '乙', reason: '同名'),
    ];
    expect(
      ScanCoordinator.zeroRetentionGroupCount(groups, {
        'g1': {a.path, b.path},
        'g2': {d.path},
      }),
      1,
    );
    expect(
      ScanCoordinator.zeroRetentionGroupCount(groups, {
        'g1': {b.path},
        'g2': {d.path},
      }),
      0,
    );
    expect(ScanCoordinator.zeroRetentionGroupCount(groups, {}), 0);
  });

  test('#19 回收站保留期文案：0 是永不自动清理', () {
    expect(trashRetentionLabel(0), '永不自动清理');
    expect(trashRetentionLabel(-1), '永不自动清理');
    expect(trashRetentionLabel(30), '30 天自动清理');
  });

  testWidgets('#18/#28 待完善定位假无损组，点行给说明不进 Lyrico', (tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SettingsService.spectralEnabledNotifier.value = true;
    final noCover = _song('/music/nocover.mp3');
    final fake = _song('/music/fake.flac', fake: true);
    final coordinator = ScanCoordinator();
    coordinator.allSongs = [noCover, fake];
    coordinator.totalSongs = 2;
    coordinator.hasCoverMap[noCover.path] = false;
    coordinator.hasLyricsMap[noCover.path] = true;
    coordinator.hasCoverMap[fake.path] = true;
    coordinator.hasLyricsMap[fake.path] = true;

    await tester.pumpWidget(
      _wrap(
        PendingFixScreen(
          coordinator: coordinator,
          initialKind: PendingFixKind.fakeLossless,
        ),
      ),
    );
    await tester.pump();

    // 假无损组已展开（歌行可见），无封面组未展开。
    expect(find.text('fake.flac'), findsOneWidget);
    expect(find.text('nocover.mp3'), findsNothing);

    await tester.tap(find.text('fake.flac'));
    await tester.pump();
    expect(find.textContaining('可删除后换真无损文件'), findsOneWidget);
    await tester.pump(const Duration(seconds: 7));
  });

  test('#16 返回键单一仲裁无500ms守卫', () {
    final shell = File('lib/screens/prism_shell.dart').readAsStringSync();
    final online = File('lib/screens/online_screen.dart').readAsStringSync();
    expect(shell.contains('_drawerBackAt'), isFalse);
    expect(shell, contains('online.handleBack()'));
    expect(online, contains('bool handleBack()'));
    expect(online.contains('return PopScope('), isFalse);
  });
}
