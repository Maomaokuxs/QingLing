import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/services.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/audio_scanner.dart';
import 'package:song_dedup/services/backup_service.dart';
import 'package:song_dedup/services/data_dir.dart';
import 'package:song_dedup/services/export_list_service.dart';
import 'package:song_dedup/services/data_overview_service.dart';
import 'package:song_dedup/services/media_tags_service.dart';
import 'package:song_dedup/services/online/online_models.dart';
import 'package:song_dedup/services/online/online_service.dart';
import 'package:song_dedup/services/online/plugin_host.dart';
import 'package:song_dedup/models/duplicate_group.dart';
import 'package:song_dedup/services/cache_service.dart';
import 'package:song_dedup/services/scan_cache.dart';
import 'package:song_dedup/services/scan_coordinator.dart';
import 'package:song_dedup/services/similarity_service.dart';
import 'package:song_dedup/services/settings_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('#7 数据目录 prefs 写失败内存不切换', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('dd_r2_');
    addTearDown(() => dir.delete(recursive: true));
    DataDir.testStoreForDesc = (_) => LocalDataStore(dir);
    var writes = 0;
    DataDir.testPrefWriter = (key, value) async {
      writes++;
      return writes != 2; // 第二笔写失败
    };
    addTearDown(() {
      DataDir.testStoreForDesc = null;
      DataDir.testPrefWriter = null;
    });
    final ok = await DataDir.switchTo(
      uri: 'content://tree/x',
      path: '自定义/清聆',
      moveExisting: false,
    );
    expect(ok, isFalse);
    expect(DataDir.isCustom, isFalse, reason: '写失败内存必须保持旧根');
    expect(DataDir.displayPath, DataDir.defaultDisplayPath);
    expect(DataDir.rootDesc['type'], 'default');
  });

  test('#1 盖章段期间删除不被覆盖', () async {
    final tmp = await Directory.systemTemp.createTemp('coord_r2_');
    addTearDown(() => tmp.delete(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmp.path,
        );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            null,
          ),
    );
    SharedPreferences.setMockInitialValues({});
    await SettingsService.load();
    SettingsService.fingerprintEnabledNotifier.value = false;
    SettingsService.crossLingualEnabledNotifier.value = false;
    SettingsService.spectralEnabledNotifier.value = false;
    SongFile mk(String path, int dur) => SongFile(
      id: 0,
      path: path,
      displayName: path.split('/').last,
      title: '夜曲',
      artist: '周杰伦',
      album: '',
      durationMs: dur,
      sizeBytes: 8000000,
      extension: 'mp3',
      dateModified: 100,
    );
    var deleted = false;
    late ScanCoordinator c;
    c = ScanCoordinator(
      scanAll:
          ({
            bool includeShort = false,
            scanAllDirs,
            scanDirs,
            cachedSongs,
            onMediaProgress,
          }) async => ScanAllResult([
            mk('/a/1.mp3', 210000),
            if (!deleted) mk('/a/2.mp3', 211000),
            mk('/a/3.mp3', 210500),
          ]),
    );
    addTearDown(c.dispose);
    var stamped = 0;
    c.debugOnBeforeStamp = () {
      // 第一轮盖章前用户删歌：旧实现快照已拍、变更被清掉复活。
      if (++stamped == 1) {
        deleted = true;
        c.applyDeletion({'/a/2.mp3'}, 1);
      }
    };
    expect(await c.scan(), ScanOutcome.completed);
    expect(c.allSongs.map((s) => s.path), isNot(contains('/a/2.mp3')));
    expect(
      c.groups.expand((g) => g.songs).map((s) => s.path),
      isNot(contains('/a/2.mp3')),
    );
    // 落盘章同样不含已删：第二轮复用不复活。
    c.debugOnBeforeStamp = null;
    await c.scan();
    expect(c.allSongs.map((s) => s.path), isNot(contains('/a/2.mp3')));
  });

  test('#16 扫描忙返回 busy 且排队重扫不丢弃', () async {
    final tmp = await Directory.systemTemp.createTemp('coord_r2b_');
    addTearDown(() => tmp.delete(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmp.path,
        );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            null,
          ),
    );
    SharedPreferences.setMockInitialValues({});
    await SettingsService.load();
    var calls = 0;
    final gate = Completer<void>();
    final c = ScanCoordinator(
      scanAll:
          ({
            bool includeShort = false,
            scanAllDirs,
            scanDirs,
            cachedSongs,
            onMediaProgress,
          }) async {
            calls++;
            await gate.future;
            return ScanAllResult(const []);
          },
    );
    addTearDown(c.dispose);
    final first = c.scan();
    // 等第一轮真正进扫描
    while (calls == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(await c.scan(), ScanOutcome.busy);
    gate.complete();
    await first;
    // 排队的重扫应自动跑第二轮
    final sw = Stopwatch()..start();
    while (calls < 2 && sw.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(calls, 2, reason: '忙时重扫请求不得丢弃');
    while (c.scanning) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  });

  test('#10 取消回滚失败不报取消成功', () async {
    final tmp = await Directory.systemTemp.createTemp('coord_r2c_');
    addTearDown(() => tmp.delete(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmp.path,
        );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            null,
          ),
    );
    SharedPreferences.setMockInitialValues({});
    await SettingsService.load();
    SettingsService.fingerprintEnabledNotifier.value = false;
    final c = ScanCoordinator(
      scanAll:
          ({
            bool includeShort = false,
            scanAllDirs,
            scanDirs,
            cachedSongs,
            onMediaProgress,
          }) async => ScanAllResult(const []),
    );
    addTearDown(c.dispose);
    ScanCache.testRestoreSucceeds = false;
    addTearDown(() => ScanCache.testRestoreSucceeds = null);
    c.debugOnBeforeStamp = c.cancelScan;
    expect(await c.scan(), ScanOutcome.failed);
    expect(c.needsRescan, isTrue);
    expect(c.lastScanError, isNotNull);
  });

  test('#5 组装备份严格读：清单损坏拒绝导出', () async {
    final tmp = await Directory.systemTemp.createTemp('backup_r2_');
    addTearDown(() => tmp.delete(recursive: true));
    DataDir.testRoot = Directory('${tmp.path}/data');
    ExportListService.testDir = () async => Directory('${tmp.path}/docs');
    addTearDown(() {
      DataDir.testRoot = null;
      ExportListService.testDir = null;
    });
    SharedPreferences.setMockInitialValues({});
    final docs = Directory('${tmp.path}/docs');
    await docs.create(recursive: true);
    await File('${docs.path}/export_lists.json').writeAsString('{坏了');
    await expectLater(
      BackupService.buildBackup(),
      throwsA(isA<BackupException>()),
    );
    // 丢弃数必须上屏（源码钉住，防回退成静默丢弃）
    final settings = File(
      'lib/screens/settings_screen.dart',
    ).readAsStringSync();
    expect(settings, contains('droppedRecords'));
    expect(settings, contains('条损坏记录已跳过'));
  });

  test('#21 跨域重定向剥凭证头同源保留', () {
    final headers = {
      'Authorization': 'Bearer x',
      'Cookie': 's=1',
      'Referer': 'https://a.example/p?sig=1',
      'User-Agent': 'ua',
    };
    final cross = PluginHost.headersForRedirect(
      headers,
      Uri.parse('https://a.example/x'),
      Uri.parse('https://b.example/y'),
    );
    expect(cross.keys, ['User-Agent']);
    final same = PluginHost.headersForRedirect(
      headers,
      Uri.parse('https://a.example/x'),
      Uri.parse('https://a.example/y'),
    );
    expect(same.length, 4);
    final downgrade = PluginHost.headersForRedirect(
      headers,
      Uri.parse('https://a.example/x'),
      Uri.parse('http://a.example/y'),
    );
    expect(downgrade.containsKey('Authorization'), isFalse);
    expect(downgrade.containsKey('Cookie'), isFalse);
  });

  test('#21 直链下载体积超限整份拒绝', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) {
      req.response.contentLength = 100000;
      req.response.add(List<int>.filled(100000, 7));
      req.response.close();
    });
    final dir = await Directory.systemTemp.createTemp('dl_r2_');
    addTearDown(() => dir.delete(recursive: true));
    await expectLater(
      OnlineService.fetchToFile(
        Uri.parse('http://127.0.0.1:${server.port}/a.mp3'),
        null,
        File('${dir.path}/a.mp3'),
        allowLoopbackForTest: true,
        maxBytes: 1024,
      ),
      throwsA(isA<OnlineException>()),
    );
  });

  test('#21 DNS预检字面私网与fake-IP口径', () async {
    // 字面量私网在 validateDirectUrl 拦截；fake-IP 全段放行、
    // 混私网拦截（addressesAllFakeIp 窄口径钉住）。
    expect(PluginHost.validateDirectUrl('http://192.168.1.1/a.mp3'), isNull);
    expect(PluginHost.validateDirectUrl('http://198.18.0.5/a.mp3'), isNull);
    expect(
      PluginHost.addressesAllFakeIp([InternetAddress('198.18.0.5')]),
      isTrue,
    );
    expect(
      PluginHost.addressesAllFakeIp([
        InternetAddress('198.18.0.5'),
        InternetAddress('192.168.1.1'),
      ]),
      isFalse,
    );
    expect(
      PluginHost.addressesAllFakeIp([InternetAddress('100.64.0.5')]),
      isFalse,
    );
  });

  test('#23 宿主响应超限抛错不截断', () {
    expect(
      PluginHost.exceedsHostResponseLimit(PluginHost.hostResponseMaxBytes),
      isFalse,
    );
    expect(
      PluginHost.exceedsHostResponseLimit(PluginHost.hostResponseMaxBytes + 1),
      isTrue,
    );
    final src = File('lib/services/online/plugin_host.dart').readAsStringSync();
    expect(src, isNot(contains('bytes.removeRange(16 * 1024 * 1024')));
    expect(src, contains('音源响应过大'));
  });

  test('#6 搬移冲突改名后回收站记录指向新名', () async {
    final base = await Directory.systemTemp.createTemp('move_r2_');
    addTearDown(() => base.delete(recursive: true));
    final from = Directory('${base.path}/from');
    final to = Directory('${base.path}/to');
    Future<void> plant(Directory root, String name, String content) async {
      final f = File('${root.path}/回收站/$name');
      await f.create(recursive: true);
      await f.writeAsString(content);
    }

    await plant(from, '1_a.mp3', 'AAAA');
    await plant(to, '1_a.mp3', 'BBBB');
    await plant(
      from,
      'trash_log.json',
      jsonEncode({
        'version': 1,
        'records': [
          {
            'originalPath': '/m/a.mp3',
            'trashPath': '1_a.mp3',
            'size': 4,
            'name': 'a.mp3',
            'time': '2026-12-25T00:00:00.000',
            'batchId': 'b',
          },
        ],
      }),
    );
    final ok = await DataDir.moveBetweenStores(
      LocalDataStore(from),
      LocalDataStore(to),
    );
    expect(ok, isTrue);
    final log = File('${to.path}/回收站/trash_log.json').readAsStringSync();
    final records = parseTrashLog(log);
    expect(records.length, 1);
    final pointed = records.first['trashPath'] as String;
    expect(pointed, isNot('1_a.mp3'), reason: '记录不得指向目标原有文件');
    expect(
      File('${to.path}/回收站/$pointed').readAsStringSync(),
      'AAAA',
      reason: '记录指向的必须是搬来的那份',
    );
  });

  test('#18 扫描缓存单组损坏或 savedAt 坏整章失效', () async {
    final tmp = await Directory.systemTemp.createTemp('cache_r2_');
    addTearDown(() => tmp.delete(recursive: true));
    CacheService.debugDocumentsDir = tmp;
    addTearDown(() => CacheService.debugDocumentsDir = null);
    SongFile mk(String path) => SongFile(
      id: 0,
      path: path,
      displayName: path.split('/').last,
      title: '夜曲',
      artist: '周杰伦',
      album: '',
      durationMs: 210000,
      sizeBytes: 8000000,
      extension: 'mp3',
      dateModified: 100,
    );
    final songs = [mk('/a/1.mp3'), mk('/a/2.mp3')];
    final group = DuplicateGroup(
      key: 'k1',
      songs: songs,
      displayTitle: '夜曲',
      reason: '标题/歌手一致',
    );
    expect(
      await ScanCache.save(
        groups: [group],
        selections: const {},
        scopeKey: 'all',
        totalSongs: 2,
        allSongs: songs,
      ),
      isTrue,
    );
    expect(await ScanCache.load('all'), isNotNull);
    final f = File('${tmp.path}/cache/scan_cache.json');
    final raw = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
    raw['groups'] = [
      {'key': 'k1', 'songs': '坏了'},
    ];
    await f.writeAsString(jsonEncode(raw));
    expect(await ScanCache.load('all'), isNull, reason: '单组损坏不得当完整章');
    raw['groups'] = [group.toJson()];
    raw['savedAt'] = '不是时间';
    await f.writeAsString(jsonEncode(raw));
    expect(await ScanCache.load('all'), isNull, reason: 'savedAt 不伪造新鲜');
  });

  test('#19 检测缺字段算未知不默认 false', () {
    expect(MediaTagsService.parseTagsResult({'hasCover': true}), isNull);
    expect(
      MediaTagsService.parseTagsResult({'hasCover': 'yes', 'hasLyrics': true}),
      isNull,
    );
    expect(
      MediaTagsService.parseTagsResult({'hasCover': false, 'hasLyrics': true}),
      {'hasCover': false, 'hasLyrics': true},
    );
    final cache = MediaTagsCache({
      '/a/1.mp3': {'size': 10, 'mtime': 5, 'lrcSig': '0|0', 'hasCover': true},
    });
    expect(cache.get('/a/1.mp3', 10, mtime: 5, lrcSig: '0|0'), isNull);
  });

  test('#14 数据概览统计失败明示不冒充 0', () async {
    final tmp = await Directory.systemTemp.createTemp('overview_r2_');
    addTearDown(() => tmp.delete(recursive: true));
    DataOverviewService.debugDocumentsDir = tmp;
    DataOverviewService.debugTempDir = tmp;
    CacheService.debugDocumentsDir = tmp;
    // 数据目录根指向一个文件：store list 必失败
    final fileRoot = File('${tmp.path}/not-a-dir');
    await fileRoot.writeAsString('x');
    DataDir.testRoot = Directory(fileRoot.path);
    addTearDown(() {
      DataOverviewService.debugDocumentsDir = null;
      DataOverviewService.debugTempDir = null;
      CacheService.debugDocumentsDir = null;
      DataDir.testRoot = null;
    });
    SharedPreferences.setMockInitialValues({});
    final items = await DataOverviewService.collect();
    final downloads = items.firstWhere(
      (i) => i.kind == DataItemKind.downloads,
    );
    expect(downloads.statFailed, isTrue);
    expect(downloads.countLabel, '统计失败');
  });

  test('#13 聚合部分失败信息不被吞', () {
    final src = File(
      'lib/services/online/online_service.dart',
    ).readAsStringSync();
    expect(src, contains('searchAggregatedResult'));
    expect(src, contains('failedPlatforms'));
    final ui = File('lib/screens/online_screen.dart').readAsStringSync();
    expect(ui, contains('部分平台搜索失败'));
    expect(ui, contains('_searchPartials'));
  });

  test('#20 分析失败超阈值判不完整', () {
    expect(SimilarityService.analysisIncomplete(0, 100), isFalse);
    expect(SimilarityService.analysisIncomplete(1, 100), isFalse);
    expect(SimilarityService.analysisIncomplete(2, 100), isTrue);
    expect(SimilarityService.analysisIncomplete(6, 10000), isTrue);
    final src = File(
      'lib/services/scan_coordinator.dart',
    ).readAsStringSync();
    expect(src, contains('analysisIncomplete'));
    expect(src, contains('部分分析失败，待重扫'));
  });

  test('#17 浏览缓存 TTL 过期不新鲜', () {
    final now = DateTime(2027, 1, 1, 21);
    expect(browseCacheFresh(null, now), isFalse);
    expect(
      browseCacheFresh(now.subtract(const Duration(minutes: 9)), now),
      isTrue,
    );
    expect(
      browseCacheFresh(now.subtract(const Duration(minutes: 11)), now),
      isFalse,
    );
  });

  test('#8 已加入记录一条坏不拖垮全表', () {
    final raw = jsonEncode({
      'wy:1': {
        'playlistId': 'p1',
        'sourceId': 'wy',
        'onlineId': '1',
        'title': '好歌单',
      },
      'wy:2': '坏了',
      'wy:3': {'playlistId': 'p3'},
      'wy:4': {
        'playlistId': 'p4',
        'sourceId': 'wy',
        'onlineId': 4,
      },
    });
    final parsed = parseJoinedSheets(raw);
    expect(parsed.joined.keys, ['wy:1']);
    expect(parsed.dropped, 3);
  });

  test('#9 在线 prefs 写返回值必查', () {
    final src = File(
      'lib/services/online/online_service.dart',
    ).readAsStringSync();
    for (final fn in [
      'saveLastPageOnline',
      'saveBrowseTab',
      'saveBrowsePlatform',
      'saveQuality',
      'saveDownloadQuality',
    ]) {
      expect(src, contains('Future<bool> $fn'), reason: fn);
    }
    expect(src, contains('online prefs write failed'));
  });

  test('#11 空态四态文案分开', () {
    expect(
      ScanCoordinator.libraryEmptyText(
        scanning: true,
        hasCompletedScan: false,
        scanFailed: false,
      ),
      contains('正在扫描'),
    );
    expect(
      ScanCoordinator.libraryEmptyText(
        scanning: false,
        hasCompletedScan: false,
        scanFailed: true,
      ),
      contains('扫描失败'),
    );
    expect(
      ScanCoordinator.libraryEmptyText(
        scanning: false,
        hasCompletedScan: false,
        scanFailed: false,
      ),
      contains('还没有扫描'),
    );
    expect(
      ScanCoordinator.libraryEmptyText(
        scanning: false,
        hasCompletedScan: true,
        scanFailed: false,
      ),
      contains('曲库为空'),
    );
  });

  test('#15 歌单管理页有入口', () {
    final src = File('lib/screens/prism_shell.dart').readAsStringSync();
    expect(src, contains('PlaylistsScreen(coordinator:'));
    expect(src, contains('歌单管理'));
  });

  test('#24 导入反馈与链接竞态守卫', () {
    final src = File('lib/screens/online_screen.dart').readAsStringSync();
    expect(src, contains('所选文件无法直接读取'));
    expect(src, contains('_parseSeq'));
    expect(src, contains('链接已变化，请重新解析'));
    expect(src, contains('songsSnapshot'));
  });
}
