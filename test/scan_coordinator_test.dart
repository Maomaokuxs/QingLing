import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/models/duplicate_group.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/audio_scanner.dart';
import 'package:song_dedup/services/scan_coordinator.dart';
import 'package:song_dedup/services/settings_service.dart';

SongFile mk(String path, String title, String artist, int dur, String ext,
    int size) {
  return SongFile(
    id: 0,
    path: path,
    displayName: path.split('/').last,
    title: title,
    artist: artist,
    album: '',
    durationMs: dur,
    sizeBytes: size,
    extension: ext,
    dateModified: 100,
  );
}

/// 与改前对账的固定样本：改前在 main 上用分组+自动勾选逻辑跑出的
/// 基线是 2 组（夜曲组勾 m4a+mp3、晴天组勾 mp3），协调器整轮扫描
/// 必须给出完全一致的分组与勾选。
List<SongFile> sampleSongs() => [
      mk('/music/夜曲.flac', '夜曲', '周杰伦', 210000, 'flac', 30000000),
      mk('/music/夜曲.mp3', '夜曲', '周杰伦', 211000, 'mp3', 8000000),
      mk('/dl/夜曲.m4a', '夜曲', '周杰伦', 210500, 'm4a', 9000000),
      mk('/music/晴天.flac', '晴天', '周杰伦', 269000, 'flac', 35000000),
      mk('/music/晴天.mp3', '晴天', '周杰伦', 269500, 'mp3', 10000000),
      mk('/music/稻香.mp3', '稻香', '周杰伦', 223000, 'mp3', 9000000),
      mk('/music/孤单心事.mp3', '孤单心事', '蓝又时', 260000, 'mp3', 9000000),
      mk('/music/孤单心事2.mp3', '孤单心事', '蓝又时', 310000, 'mp3', 11000000),
    ];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmpDir;
  setUp(() async {
    // 缓存写成功才盖章：给 path_provider 一个真实临时目录
    tmpDir = await Directory.systemTemp.createTemp('qingling_coord_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => tmpDir.path,
    );
    SharedPreferences.setMockInitialValues({});
    await SettingsService.load();
    // 对账样本按改前基线条件：指纹/跨语言/频谱全关，保留 1 个、音质优先
    SettingsService.fingerprintEnabledNotifier.value = false;
    SettingsService.crossLingualEnabledNotifier.value = false;
    SettingsService.spectralEnabledNotifier.value = false;
    SettingsService.keepBestNotifier.value = 1;
    SettingsService.keepRuleNotifier.value = 'quality';
    SettingsService.keepDirNotifier.value = '';
  });

  test('整轮扫描对账：分组与自动勾选与改前一致', () async {
    final coordinator = ScanCoordinator(
      scanAll: ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async =>
          ScanAllResult(sampleSongs()),
    );
    var notifications = 0;
    coordinator.addListener(() => notifications++);
    await coordinator.scan();

    expect(coordinator.scanning, isFalse);
    expect(coordinator.totalSongs, 8);
    expect(coordinator.status, '发现 2 组重复');
    expect(notifications, greaterThan(0));

    // 组 key 带成员哈希（M12），按标题定位不写死 key。
    final yequ = coordinator.groups
        .firstWhere((g) => g.displayTitle.contains('夜曲'));
    expect(yequ.reason, '标题/歌手一致');
    expect(
      yequ.songs.map((s) => s.path).toList(),
      ['/music/夜曲.flac', '/dl/夜曲.m4a', '/music/夜曲.mp3'],
    );
    expect(coordinator.selections[yequ.key],
        {'/dl/夜曲.m4a', '/music/夜曲.mp3'});

    final qingtian = coordinator.groups
        .firstWhere((g) => g.displayTitle.contains('晴天'));
    expect(qingtian.songs.map((s) => s.path).toList(),
        ['/music/晴天.flac', '/music/晴天.mp3']);
    expect(coordinator.selections[qingtian.key], {'/music/晴天.mp3'});

    expect(coordinator.totalSelected, 3);
    coordinator.dispose();
  });


  test('重扫剔除已删歌：缓存有旧歌、新清单无旧歌 → 结果不含旧歌', () async {
    final oldSong = mk('/music/旧测试曲.mp3', '旧测试曲', '测试', 60000, 'mp3', 1000000);
    final keepA = mk('/music/夜曲.flac', '夜曲', '周杰伦', 210000, 'flac', 30000000);
    final keepB = mk('/music/夜曲.mp3', '夜曲', '周杰伦', 211000, 'mp3', 8000000);
    var round = 0;
    final coordinator = ScanCoordinator(
      scanAll: ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async =>
          ScanAllResult(++round == 1 ? [oldSong, keepA, keepB] : [keepA, keepB]),
    );
    await coordinator.scan();
    expect(coordinator.allSongs.map((s) => s.path), contains(oldSong.path));
    expect(coordinator.totalSongs, 3);

    await coordinator.scan();
    expect(coordinator.allSongs.map((s) => s.path),
        isNot(contains(oldSong.path)));
    expect(coordinator.totalSongs, 2);
    expect(
      coordinator.groups.expand((g) => g.songs).map((s) => s.path),
      isNot(contains(oldSong.path)),
    );
    coordinator.dispose();
  });

  test('扫描失败：状态落失败文案并回调界面', () async {
    Object? reported;
    final coordinator = ScanCoordinator(
      scanAll: ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async =>
          throw Exception('未授予音频读取权限'),
    );
    coordinator.onScanError = (e) => reported = e;
    await coordinator.scan();
    expect(coordinator.scanning, isFalse);
    expect(coordinator.lastScanError, isNotNull);
    expect(reported, isNotNull);
    coordinator.dispose();
  });

  test('扫描范围指纹随设置变化', () {
    final coordinator = ScanCoordinator();
    expect(coordinator.scanScopeKey(), 'all');
    SettingsService.includeShortSongsNotifier.value = true;
    expect(coordinator.scanScopeKey(), 'all+short');
    SettingsService.spectralEnabledNotifier.value = true;
    expect(coordinator.scanScopeKey(), 'all+short+spectral');
    SettingsService.scanAllDirsNotifier.value = false;
    SettingsService.scanDirsNotifier.value = ['/b', '/a'];
    expect(coordinator.scanScopeKey(), 'dirs:/a,/b+short+spectral');
    coordinator.dispose();
  });

  test('自动扫描判定：超过设定天数才扫', () {
    const day = 24 * 3600 * 1000;
    expect(ScanCoordinator.shouldAutoScan(0, 7, 7 * day), isFalse);
    expect(ScanCoordinator.shouldAutoScan(0, 7, 7 * day + 1), isTrue);
    expect(ScanCoordinator.shouldAutoScan(100 * day, 7, 101 * day), isFalse);
  });

  test('勾选操作：切换/智能选中/清空/反选/选最差', () async {
    final coordinator = ScanCoordinator(
      scanAll: ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async =>
          ScanAllResult(sampleSongs()),
    );
    await coordinator.scan();
    final g = coordinator.groups.first;

    coordinator.clearSelections();
    expect(coordinator.totalSelected, 0);

    coordinator.toggleSelection(g.songs.last, g.key, true);
    expect(coordinator.selections[g.key], {g.songs.last.path});
    coordinator.toggleSelection(g.songs.last, g.key, false);
    expect(coordinator.selections[g.key], isEmpty);

    coordinator.smartSelect();
    expect(coordinator.totalSelected, 3);

    coordinator.invertSelection(g);
    expect(
      coordinator.selections[g.key],
      g.songs.map((s) => s.path).toSet().difference(
          g.noAutoSelect ? <String>{} : coordinator.autoSelectionFor(g)),
    );

    coordinator.selectWorst(g);
    expect(coordinator.selections[g.key], coordinator.autoSelectionFor(g));
    coordinator.dispose();
  });

  test('删除后剔除：组剩不足 2 首整组移除、状态更新', () async {
    final coordinator = ScanCoordinator(
      scanAll: ({bool includeShort = false, scanAllDirs, scanDirs, cachedSongs, onMediaProgress}) async =>
          ScanAllResult(sampleSongs()),
    );
    await coordinator.scan();
    // 删掉晴天组勾选的 mp3 后该组只剩 1 首，应整组消失
    coordinator.applyDeletion({'/music/晴天.mp3'}, 1);
    expect(coordinator.groups.length, 1);
    expect(coordinator.groups.first.key, startsWith('夜曲::周杰伦::105::m'));
    expect(coordinator.status, '已移至回收站 1 个，剩余 1 组');
    coordinator.clearResults();
    expect(coordinator.groups, isEmpty);
    expect(coordinator.status, '准备就绪');
    coordinator.dispose();
  });

  test('同名不同版本组不自动勾选', () {
    final coordinator = ScanCoordinator();
    final g = DuplicateGroup(
      key: 'k',
      songs: [
        mk('/a/歌.mp3', '歌', '歌手', 200000, 'mp3', 9000000),
        mk('/b/歌.mp3', '歌', '歌手', 300000, 'mp3', 9000000),
      ],
      displayTitle: '歌',
      reason: '同名不同版本',
      noAutoSelect: true,
    );
    expect(g.noAutoSelect, isTrue);
    expect(coordinator.autoSelectionFor(g), isEmpty);
    coordinator.dispose();
  });
}
