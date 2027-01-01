import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/models/duplicate_group.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/audio_scanner.dart';
import 'package:song_dedup/services/scan_coordinator.dart';
import 'package:song_dedup/services/settings_service.dart';
import 'package:song_dedup/services/spectral_analysis_service.dart';

SongFile mk(String path, {int dur = 210000, String ext = 'mp3'}) => SongFile(
  id: 0,
  path: path,
  displayName: path.split('/').last,
  title: '夜曲',
  artist: '周杰伦',
  album: '',
  durationMs: dur,
  sizeBytes: 8000000,
  extension: ext,
  dateModified: 100,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmpDir;
  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('coord_m_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmpDir.path,
        );
    SharedPreferences.setMockInitialValues({});
    await SettingsService.load();
    SettingsService.fingerprintEnabledNotifier.value = false;
    SettingsService.crossLingualEnabledNotifier.value = false;
    SettingsService.spectralEnabledNotifier.value = false;
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    await tmpDir.delete(recursive: true);
  });

  test('M11 删除后保留 noAutoSelect', () {
    final c = ScanCoordinator();
    c.groups = [
      DuplicateGroup(
        key: 'k',
        songs: [mk('/a/1.mp3'), mk('/a/2.mp3'), mk('/a/3.mp3')],
        displayTitle: '夜曲',
        reason: '同名不同版本',
        noAutoSelect: true,
      ),
    ];
    c.allSongs = c.groups.first.songs;
    c.applyDeletion({'/a/3.mp3'}, 1);
    expect(c.groups.length, 1);
    expect(c.groups.first.noAutoSelect, isTrue);
    c.dispose();
  });

  test('M9 假无损回填 allSongs', () {
    final all = [mk('/a/1.flac', ext: 'flac'), mk('/a/2.mp3')];
    final copy = mk('/a/1.flac', ext: 'flac')
      ..spectral = const SpectralResult(cutoffHz: 16000, sampleRate: 44100);
    ScanCoordinator.backfillSpectral(all, [
      DuplicateGroup(
        key: 'k',
        songs: [copy, all[1]],
        displayTitle: '夜曲',
        reason: '标题/歌手一致',
      ),
    ]);
    expect(all.first.spectral, isNotNull);
    expect(all.first.isFakeLossless, isTrue);
  });

  test('M18 扫描期间删除合并：已删不复活', () async {
    late ScanCoordinator c;
    var round = 0;
    c = ScanCoordinator(
      scanAll:
          ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async {
            round++;
            if (round == 2) {
              // 扫描进行中用户删了 /a/2.mp3
              c.applyDeletion({'/a/2.mp3'}, 1);
            }
            // 删除后文件系统清单不再含已删文件
            return ScanAllResult([
              mk('/a/1.mp3'),
              if (round < 3) mk('/a/2.mp3', dur: 211000),
              mk('/a/3.mp3', dur: 210500),
            ]);
          },
    );
    expect(await c.scan(), ScanOutcome.completed);
    expect(c.allSongs.length, 3);
    // 第二轮清单未变走复用，但期间删除必须合并并落盘
    await c.scan();
    expect(c.allSongs.map((s) => s.path), isNot(contains('/a/2.mp3')));
    expect(
      c.groups.expand((g) => g.songs).map((s) => s.path),
      isNot(contains('/a/2.mp3')),
    );
    // 第三轮复用落盘结果，已删仍不复活
    await c.scan();
    expect(c.allSongs.map((s) => s.path), isNot(contains('/a/2.mp3')));
    c.dispose();
  });

  test('M10 扫描中切开关按快照盖章并标记待重扫', () async {
    late ScanCoordinator c;
    var round = 0;
    c = ScanCoordinator(
      scanAll:
          ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async {
            // 扫描中切假无损开关：本轮仍按快照（关）盖章
            if (++round == 1) {
              SettingsService.spectralEnabledNotifier.value = true;
            }
            return ScanAllResult([mk('/a/1.mp3'), mk('/a/2.mp3', dur: 211000)]);
          },
    );
    expect(await c.scan(), ScanOutcome.completed);
    expect(c.needsRescan, isTrue);
    // 章是快照口径：切回关后零变化复用
    SettingsService.spectralEnabledNotifier.value = false;
    expect(await c.scan(), ScanOutcome.reused);
    expect(c.needsRescan, isFalse);
    c.dispose();
  });
}
