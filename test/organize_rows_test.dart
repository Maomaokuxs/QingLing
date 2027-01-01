import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/main.dart';
import 'package:song_dedup/models/duplicate_group.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/scan_cache.dart';
import 'package:song_dedup/services/scan_coordinator.dart';
import 'package:song_dedup/services/settings_service.dart';
import 'package:song_dedup/services/spectral_analysis_service.dart';

SongFile mk(String path, {bool fake = false}) {
  final s = SongFile(
    id: 1,
    path: path,
    displayName: path.split('/').last,
    title: '同一首歌',
    artist: '歌手',
    album: '专辑',
    durationMs: 200000,
    sizeBytes: 8000000,
    extension: 'flac',
    dateModified: 100,
  );
  if (fake) {
    s.spectral = SpectralResult(cutoffHz: 16000, sampleRate: 44100);
  }
  return s;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmpDir;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('qingling_organize_');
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
    SettingsService.autoScanNotifier.value = false;
    SettingsService.spectralEnabledNotifier.value = true;

    // 种子：上次完整扫描结果（一组重复，其中一首假无损）
    final fake = mk('/m/a.flac', fake: true);
    final real = mk('/m/b.flac');
    await ScanCache.save(
      groups: [
        DuplicateGroup(
          key: '同一首歌-歌手',
          songs: [real, fake],
          displayTitle: '同一首歌',
          reason: '同名同歌手',
        ),
      ],
      selections: const {},
      scopeKey: ScanCoordinator().scanScopeKey(),
      totalSongs: 2,
      allSongs: [fake, real],
    );
  });

  tearDown(() async {
    SettingsService.spectralEnabledNotifier.value = false;
    await tmpDir.delete(recursive: true);
  });

  testWidgets('整理行：假无损跳待完善组，重复行开现有结果不重扫', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3;
    // 测试字体行高偏大，曲库行 44 高会溢出 2px（既有行样式，
    // 与本项无关），缩小字号比例避开
    tester.platformDispatcher.textScaleFactorTestValue = 0.85;
    addTearDown(tester.view.reset);
    addTearDown(
      tester.platformDispatcher.clearTextScaleFactorTestValue,
    );
    await tester.pumpWidget(const SongDedupApp());
    // 等启动恢复缓存（真实文件 IO）
    for (var i = 0; i < 50; i++) {
      await tester.runAsync(
        () => Future.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
      if (find.text('同一首歌').evaluate().isNotEmpty) break;
    }
    expect(find.text('同一首歌'), findsWidgets);

    await tester.tap(find.text('整理').last);
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    // 待处理段在仪表盘下方，滚出来
    await tester.drag(find.byType(ListView).last, const Offset(0, -600));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('重复歌曲'), findsOneWidget);
    expect(find.text('假无损检测'), findsOneWidget);

    // 假无损行 -> 待完善页假无损组（置顶展开），不进重复页
    await tester.tap(find.text('假无损检测'));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('待完善'), findsOneWidget);
    expect(find.text('假无损'), findsOneWidget);
    expect(find.text('同一首歌'), findsWidgets);

    await tester.binding.handlePopRoute();
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    // 重复行 -> 直接开现有结果，不触发重新扫描
    await tester.tap(find.text('重复歌曲'));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.textContaining('正在扫描'), findsNothing);
    // 重复歌曲二级页（标题 + 组内歌曲）
    expect(find.text('重复歌曲'), findsWidgets);
    expect(find.text('同一首歌'), findsWidgets);
  });
}
