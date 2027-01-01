import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/audio_scanner.dart';
import 'package:song_dedup/services/scan_coordinator.dart';
import 'package:song_dedup/services/service_error.dart';
import 'package:song_dedup/services/settings_service.dart';

SongFile mk(String path, String title, int dur, String ext, int size) {
  return SongFile(
    id: 0,
    path: path,
    displayName: path.split('/').last,
    title: title,
    artist: '周杰伦',
    album: '',
    durationMs: dur,
    sizeBytes: size,
    extension: ext,
    dateModified: 100,
  );
}

List<SongFile> sampleSongs() => [
  mk('/music/夜曲.flac', '夜曲', 210000, 'flac', 30000000),
  mk('/music/夜曲.mp3', '夜曲', 211000, 'mp3', 8000000),
  mk('/music/稻香.mp3', '稻香', 223000, 'mp3', 9000000),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmpDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsService.load();
    SettingsService.fingerprintEnabledNotifier.value = false;
    SettingsService.crossLingualEnabledNotifier.value = false;
    SettingsService.spectralEnabledNotifier.value = false;
    SettingsService.includeShortSongsNotifier.value = false;
    SettingsService.scanAllDirsNotifier.value = true;
    SettingsService.keepBestNotifier.value = 1;
    SettingsService.keepRuleNotifier.value = 'quality';
    SettingsService.keepDirNotifier.value = '';
    tmpDir = await Directory.systemTemp.createTemp('qingling_scan_flow_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmpDir.path,
        );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
  });

  group('三路决策', () {
    test('验章不过走全局', () {
      expect(
        ScanCoordinator.decideScanMode(
          stampValid: false,
          changed: 0,
          deleted: 0,
          total: 100,
        ),
        ScanMode.global,
      );
    });

    test('章有效零变化直接复用', () {
      expect(
        ScanCoordinator.decideScanMode(
          stampValid: true,
          changed: 0,
          deleted: 0,
          total: 100,
        ),
        ScanMode.reuse,
      );
    });

    test('变化少走局部，超阈值走全局', () {
      expect(
        ScanCoordinator.decideScanMode(
          stampValid: true,
          changed: 10,
          deleted: 5,
          total: 100,
        ),
        ScanMode.local,
      );
      // 超总数 20%
      expect(
        ScanCoordinator.decideScanMode(
          stampValid: true,
          changed: 30,
          deleted: 0,
          total: 100,
        ),
        ScanMode.global,
      );
      // 超 200 首（占比未超也全局）
      expect(
        ScanCoordinator.decideScanMode(
          stampValid: true,
          changed: 201,
          deleted: 0,
          total: 5000,
        ),
        ScanMode.global,
      );
      // 删除也计入变化
      expect(
        ScanCoordinator.decideScanMode(
          stampValid: true,
          changed: 0,
          deleted: 1,
          total: 100,
        ),
        ScanMode.local,
      );
    });
  });

  test('完整章指纹含全部相关开关', () {
    final c = ScanCoordinator();
    final base = c.scanScopeKey();
    SettingsService.fingerprintEnabledNotifier.value = true;
    expect(c.scanScopeKey(), isNot(base));
    final withFp = c.scanScopeKey();
    SettingsService.crossLingualEnabledNotifier.value = true;
    expect(c.scanScopeKey(), isNot(withFp));
    final withSub = c.scanScopeKey();
    SettingsService.includeShortSongsNotifier.value = true;
    expect(c.scanScopeKey(), isNot(withSub));
    final withShort = c.scanScopeKey();
    SettingsService.spectralEnabledNotifier.value = true;
    expect(c.scanScopeKey(), isNot(withShort));
  });

  test('零变化复用，取消与失败不覆盖上次完整结果', () async {
    var songs = sampleSongs();
    var cancelNext = false;
    var failNext = false;
    late ScanCoordinator coordinator;
    coordinator = ScanCoordinator(
      scanAll:
          ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async {
            if (cancelNext) coordinator.cancelScan();
            if (failNext) throw StateError('boom');
            return ScanAllResult(songs);
          },
    );

    // 首轮完整扫描盖章
    expect(await coordinator.scan(), ScanOutcome.completed);
    expect(coordinator.groups.length, 1);
    expect(coordinator.totalSongs, 3);
    final statusAfterComplete = coordinator.status;

    // 清单零变化：直接复用
    expect(await coordinator.scan(), ScanOutcome.reused);
    expect(coordinator.groups.length, 1);
    expect(coordinator.totalSongs, 3);

    // 取消：半成品不覆盖，状态恢复
    songs = [mk('/music/新歌.mp3', '新歌', 200000, 'mp3', 9000000)];
    cancelNext = true;
    expect(await coordinator.scan(), ScanOutcome.cancelled);
    expect(coordinator.groups.length, 1);
    expect(coordinator.totalSongs, 3);
    expect(coordinator.allSongs.length, 3);
    expect(coordinator.status, statusAfterComplete);
    expect(coordinator.scanning, isFalse);
    cancelNext = false;

    // 失败：同上
    failNext = true;
    expect(await coordinator.scan(), ScanOutcome.failed);
    expect(coordinator.groups.length, 1);
    expect(coordinator.totalSongs, 3);
    expect(coordinator.status, statusAfterComplete);
    expect(coordinator.scanning, isFalse);
  });

  test('改开关后启动恢复曲库不变空并标记待重扫', () async {
    final coordinator = ScanCoordinator(
      scanAll:
          ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async =>
              ScanAllResult(sampleSongs()),
    );
    expect(await coordinator.scan(), ScanOutcome.completed);

    // 改开关使章失效，模拟重启恢复
    SettingsService.fingerprintEnabledNotifier.value = true;
    final restored = ScanCoordinator();
    await restored.loadCachedSongs();
    expect(restored.allSongs.length, 3);
    expect(restored.groups.length, 1);
    expect(restored.needsRescan, isTrue);
  });

  test('删歌后曲库列表同步移除', () async {
    final coordinator = ScanCoordinator(
      scanAll:
          ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async =>
              ScanAllResult(sampleSongs()),
    );
    await coordinator.scan();
    coordinator.applyDeletion({'/music/夜曲.mp3'}, 1);
    expect(coordinator.allSongs.map((s) => s.path), [
      '/music/夜曲.flac',
      '/music/稻香.mp3',
    ]);
    expect(coordinator.totalSongs, 2);
  });

  group('完整性判定', () {
    ScanAllResult r({
      int discovered = 100,
      int unreadableDirs = 0,
      int failedFiles = 0,
      int filtered = 0,
      int songs = 100,
    }) => ScanAllResult(
      List.generate(songs, (i) => mk('/m/$i.mp3', '歌$i', 200000, 'mp3', 1)),
      discovered: discovered,
      unreadableDirs: unreadableDirs,
      failedFiles: failedFiles,
      filtered: filtered,
    );

    test('遍历完整且对账上才完整', () {
      expect(ScanCoordinator.isCompleteScan(r()), isTrue);
      expect(
        ScanCoordinator.isCompleteScan(r(songs: 90, filtered: 10)),
        isTrue,
      );
    });

    test('任一目录不可读不完整', () {
      expect(ScanCoordinator.isCompleteScan(r(unreadableDirs: 1)), isFalse);
    });

    test('文件对账不上不完整', () {
      expect(ScanCoordinator.isCompleteScan(r(songs: 99)), isFalse);
    });

    test('单个损坏可跳过，超阈值不完整', () {
      expect(
        ScanCoordinator.isCompleteScan(r(songs: 99, failedFiles: 1)),
        isTrue,
      );
      expect(
        ScanCoordinator.isCompleteScan(r(songs: 94, failedFiles: 6)),
        isFalse,
      );
      // 占比超 1%
      expect(
        ScanCoordinator.isCompleteScan(
          r(discovered: 1000, songs: 989, failedFiles: 11),
        ),
        isFalse,
      );
    });
  });

  test('扫描不完整不覆盖上次完整结果并提示', () async {
    var incomplete = false;
    Object? reported;
    final coordinator = ScanCoordinator(
      scanAll:
          ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async =>
              incomplete
              ? ScanAllResult(
                  [mk('/music/新歌.mp3', '新歌', 200000, 'mp3', 9000000)],
                  discovered: 1,
                  unreadableDirs: 1,
                )
              : ScanAllResult(sampleSongs()),
    );
    coordinator.onScanError = (e) => reported = e;
    expect(await coordinator.scan(), ScanOutcome.completed);
    final statusAfterComplete = coordinator.status;

    incomplete = true;
    expect(await coordinator.scan(), ScanOutcome.failed);
    expect(coordinator.groups.length, 1);
    expect(coordinator.totalSongs, 3);
    expect(coordinator.status, statusAfterComplete);
    expect(reported, isA<ServiceError>());
    expect((reported! as ServiceError).code, ServiceErrorCode.scanIncomplete);
  });
}
