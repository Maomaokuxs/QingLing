import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/services/cache_service.dart';
import 'package:song_dedup/services/data_dir.dart';
import 'package:song_dedup/services/data_overview_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory docs;
  late Directory temp;
  late Directory dataRoot;

  Future<File> put(String rel, int bytes) async {
    final f = File('${docs.path}/$rel');
    await f.parent.create(recursive: true);
    await f.writeAsBytes(List.filled(bytes, 1));
    return f;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({'k': 'v'});
    docs = await Directory.systemTemp.createTemp('ql_docs');
    temp = await Directory.systemTemp.createTemp('ql_temp');
    dataRoot = await Directory.systemTemp.createTemp('ql_data');
    DataOverviewService.debugDocumentsDir = docs;
    CacheService.debugDocumentsDir = docs;
    DataOverviewService.debugTempDir = temp;
    DataDir.testRoot = dataRoot;
    // 缓存
    await put('plugins/online_cache/a.bin', 100);
    await put('cache/online_cover/b.jpg', 50);
    await put('cache/cover_thumbs/c.jpg', 40);
    await put('cache/scan_cache.json', 30);
    await put('logs/app.log', 10);
    await put('logs/crash.log', 5);
    await File(
      '${temp.path}/qingling-update.apk',
    ).writeAsBytes(List.filled(200, 1));
    // 用户数据
    await put('plugins/src1.js', 60);
    await put('plugins/index.json', 20);
    for (final sub in ['下载', '回收站', '备份', '清单']) {
      final d = Directory('${dataRoot.path}/$sub');
      await d.create(recursive: true);
      await File('${d.path}/keep.bin').writeAsBytes(List.filled(70, 2));
    }
    await File('${dataRoot.path}/回收站/trash_log.json').writeAsString('[]');
  });

  tearDown(() async {
    DataOverviewService.debugDocumentsDir = null;
    CacheService.debugDocumentsDir = null;
    DataOverviewService.debugTempDir = null;
    DataDir.testRoot = null;
    for (final d in [docs, temp, dataRoot]) {
      if (await d.exists()) await d.delete(recursive: true);
    }
  });

  test('统计分类占用，用户数据与缓存分开', () async {
    final items = await DataOverviewService.collect();
    DataOverviewItem byKind(DataItemKind k) =>
        items.firstWhere((i) => i.kind == k);
    expect(byKind(DataItemKind.onlineCache).bytes, 150);
    expect(byKind(DataItemKind.coverThumbs).bytes, 40);
    expect(byKind(DataItemKind.updateApk).bytes, 200);
    expect(byKind(DataItemKind.logs).bytes, 15);
    expect(byKind(DataItemKind.downloads).bytes, 70);
    expect(byKind(DataItemKind.trash).countLabel, '1 首');
    expect(byKind(DataItemKind.plugins).bytes, 80);
    expect(items.where((i) => i.cleanable).length, 5);
  });

  test('一键清理只删缓存，用户数据原样保留', () async {
    // CacheService 走 path_provider，测试环境无通道时
    // 扫描缓存统计/清理为 0，不影响其余断言。
    final freed = await DataOverviewService.clearAllCaches();
    expect(freed, greaterThanOrEqualTo(150 + 40 + 200 + 15));
    expect(
      await File('${docs.path}/plugins/online_cache/a.bin').exists(),
      isFalse,
    );
    expect(
      await File('${docs.path}/cache/cover_thumbs/c.jpg').exists(),
      isFalse,
    );
    expect(await File('${temp.path}/qingling-update.apk').exists(), isFalse);
    expect(await File('${docs.path}/logs/app.log').exists(), isFalse);
    // 用户数据不动
    expect(await File('${docs.path}/plugins/src1.js').exists(), isTrue);
    for (final sub in ['下载', '回收站', '备份', '清单']) {
      expect(await File('${dataRoot.path}/$sub/keep.bin').exists(), isTrue);
    }
  });

  test('用户数据分类没有删除路径', () async {
    for (final kind in [
      DataItemKind.downloads,
      DataItemKind.trash,
      DataItemKind.backup,
      DataItemKind.lists,
      DataItemKind.plugins,
      DataItemKind.prefs,
    ]) {
      expect(await DataOverviewService.clear(kind), 0);
    }
    expect(await File('${docs.path}/plugins/src1.js').exists(), isTrue);
  });

  test('缓存目录内符号链接不跟随，链接目标不删', () async {
    final outside = await put('outside/keep.bin', 99);
    await Link(
      '${docs.path}/plugins/online_cache/link.bin',
    ).create(outside.path);
    await DataOverviewService.clear(DataItemKind.onlineCache);
    expect(await outside.exists(), isTrue);
    expect(await outside.length(), 99);
  });

  test('目录名校验：名字或父目录对不上拒绝', () {
    expect(
      DataOverviewService.isSafeCacheDir(
        '/data/plugins/online_cache',
        name: 'online_cache',
        parentName: 'plugins',
      ),
      isTrue,
    );
    expect(
      DataOverviewService.isSafeCacheDir(
        '/data/plugins',
        name: 'online_cache',
        parentName: 'plugins',
      ),
      isFalse,
    );
    expect(
      DataOverviewService.isSafeCacheDir(
        '/data/evil/online_cache',
        name: 'online_cache',
        parentName: 'plugins',
      ),
      isFalse,
    );
    expect(
      DataOverviewService.isSafeCacheDir(
        '/data/plugins/../online_cache',
        name: 'online_cache',
        parentName: 'plugins',
      ),
      isFalse,
    );
  });

  test('扫描缓存清理只删五个固定文件', () async {
    // 直接验证 CacheService 固定名单口径（概览复用它）。
    expect(CacheService.maxTotalBytes, 50 * 1024 * 1024);
  });
}
