import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_log.dart';
import 'cache_service.dart';
import 'data_dir.dart';
import 'media_tags_service.dart';
import 'online/online_service.dart';
import 'online/plugin_store.dart';

/// 数据概览分类。cache 组可安全清理（纯缓存，可重建）；
/// data 组是用户数据，只展示占用、绝不一键清。
enum DataItemKind {
  onlineCache,
  coverThumbs,
  scanCache,
  updateApk,
  logs,
  downloads,
  trash,
  backup,
  lists,
  plugins,
  prefs,
}

class DataOverviewItem {
  const DataOverviewItem({
    required this.kind,
    required this.name,
    required this.subtitle,
    required this.bytes,
    required this.countLabel,
    required this.cleanable,
    this.cleanNote = '',
    this.statFailed = false,
  });

  final DataItemKind kind;
  final String name;
  final String subtitle;
  final int bytes;
  final String countLabel;
  final bool cleanable;

  /// 清理确认框里写明的影响（可清理项）。
  final String cleanNote;

  /// 统计失败（#14）：bytes 只是已统计到的部分，
  /// 界面必须明示失败，不得冒充 0 占用/完整占用。
  final bool statFailed;
}

/// 应用整体数据概览：统计各分类占用，清理只碰缓存。
///
/// 安全口径：清理目标全部是代码写死的固定目录/文件名，
/// 删除前校验目录名与父目录名、拒绝符号链接目录、
/// 只删普通文件不跟随链接；用户数据目录（下载/回收站/
/// 备份/清单/插件/设置）没有任何删除路径。
class DataOverviewService {
  /// 测试注入根目录；生产为 null 走系统目录。
  static Directory? debugDocumentsDir;
  static Directory? debugTempDir;

  static Future<Directory> _documents() async =>
      debugDocumentsDir ?? await getApplicationDocumentsDirectory();
  static Future<Directory> _temp() async =>
      debugTempDir ?? await getTemporaryDirectory();

  /// 目录是否正是预期的缓存目录：末段与父段名字都对上，
  /// 且本身不是符号链接。名字对不上宁可不清。
  static bool isSafeCacheDir(
    String path, {
    required String name,
    required String parentName,
  }) {
    final segs = path
        .replaceAll('\\', '/')
        .split('/')
        .where((s) => s.isNotEmpty && s != '.')
        .toList();
    if (segs.length < 2) return false;
    if (segs.contains('..')) return false;
    return segs.last == name && segs[segs.length - 2] == parentName;
  }

  /// 递归统计目录内普通文件（不跟随符号链接）。
  static Future<({int bytes, int count, bool failed})> _dirStat(
    Directory dir,
  ) async {
    var bytes = 0;
    var count = 0;
    var failed = false;
    try {
      if (!await dir.exists()) return (bytes: 0, count: 0, failed: false);
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is File) {
          try {
            bytes += await e.length();
            count++;
          } catch (_) {
            failed = true;
          }
        }
      }
    } catch (e) {
      failed = true;
      AppLog.warn('data overview stat failed', e);
    }
    return (bytes: bytes, count: count, failed: failed);
  }

  /// 只删目录内的普通文件与空子目录，不跟随符号链接、
  /// 不删目录本身。返回释放字节数。
  static Future<int> _clearDirContents(Directory dir) async {
    var freed = 0;
    if (!await dir.exists()) return 0;
    final type = await FileSystemEntity.type(dir.path, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw StateError('cache dir is a link, refused');
    }
    final entities = await dir
        .list(recursive: true, followLinks: false)
        .toList();
    // 先删文件（深的先），再删空目录；链接一律跳过。
    entities.sort((a, b) => b.path.length.compareTo(a.path.length));
    Object? failure;
    for (final e in entities) {
      try {
        if (e is File) {
          final len = await e.length();
          await e.delete();
          freed += len;
        } else if (e is Directory) {
          await e.delete();
        }
      } catch (err) {
        failure ??= err;
      }
    }
    // 清缓存失败不吞（#35）。
    if (failure != null) throw failure;
    return freed;
  }

  static Future<({int bytes, int count, bool failed})> _storeStat(
    String sub, {
    Set<String> excludeFromCount = const {},
  }) async {
    try {
      final entries = await DataDir.store.list(sub);
      var bytes = 0;
      var count = 0;
      for (final e in entries) {
        bytes += e.size;
        if (!excludeFromCount.contains(e.name)) count++;
      }
      return (bytes: bytes, count: count, failed: false);
    } catch (e) {
      AppLog.warn('data overview store stat failed', e);
      return (bytes: 0, count: 0, failed: true);
    }
  }

  static Future<List<DataOverviewItem>> collect() async {
    final docs = await _documents();
    final temp = await _temp();
    final items = <DataOverviewItem>[];

    // ---- 可清理缓存 ----
    final onlineDir = Directory('${docs.path}/plugins/online_cache');
    final onlineCoverDir = Directory('${docs.path}/cache/online_cover');
    final onlineA = await _dirStat(onlineDir);
    final onlineB = await _dirStat(onlineCoverDir);
    items.add(
      DataOverviewItem(
        kind: DataItemKind.onlineCache,
        name: '在线缓存',
        subtitle: '在线播放与封面的临时文件',
        bytes: onlineA.bytes + onlineB.bytes,
        countLabel: onlineA.failed || onlineB.failed
            ? '统计失败'
            : '${onlineA.count + onlineB.count} 个文件 · 上限 500 MB',
        statFailed: onlineA.failed || onlineB.failed,
        cleanable: true,
        cleanNote: '清除后不影响已下载的歌曲，再次播放会重新加载。',
      ),
    );

    final thumbs = await _dirStat(Directory('${docs.path}/cache/cover_thumbs'));
    items.add(
      DataOverviewItem(
        kind: DataItemKind.coverThumbs,
        name: '封面缩略图',
        subtitle: '曲库列表的封面小图',
        bytes: thumbs.bytes,
        countLabel: thumbs.failed ? '统计失败' : '${thumbs.count} 个文件 · 上限 50 MB',
        statFailed: thumbs.failed,
        cleanable: true,
        cleanNote: '清除后封面会重新生成，刚打开曲库时短暂空白。',
      ),
    );

    final scanSizes = await CacheService.sizesByName();
    final scanBytes = scanSizes.values.fold(0, (a, b) => a + b);
    final scanCount = scanSizes.values.where((v) => v > 0).length;
    items.add(
      DataOverviewItem(
        kind: DataItemKind.scanCache,
        name: '扫描缓存',
        subtitle: '扫描结果、指纹、封面/歌词检测',
        bytes: scanBytes,
        countLabel: '$scanCount 个文件 · 上限 50 MB',
        cleanable: true,
        cleanNote: '清除后下次扫描变慢（增量变全量），结果不受影响；回收站和各项设置不会被清除。',
      ),
    );

    var apkBytes = 0;
    final apk = File('${temp.path}/qingling-update.apk');
    try {
      if (await apk.exists()) apkBytes = await apk.length();
    } catch (_) {}
    items.add(
      DataOverviewItem(
        kind: DataItemKind.updateApk,
        name: '更新安装包',
        subtitle: '上次检查更新下载的安装包',
        bytes: apkBytes,
        countLabel: apkBytes > 0 ? '1 个文件' : '无',
        cleanable: true,
        cleanNote: '清除后下次更新会重新下载。',
      ),
    );

    var logBytes = 0;
    var logCount = 0;
    for (final name in ['app.log', 'crash.log']) {
      final f = File('${docs.path}/logs/$name');
      try {
        if (await f.exists()) {
          logBytes += await f.length();
          logCount++;
        }
      } catch (_) {}
    }
    items.add(
      DataOverviewItem(
        kind: DataItemKind.logs,
        name: '日志',
        subtitle: '运行与崩溃日志',
        bytes: logBytes,
        countLabel: '$logCount 个文件 · 上限 1 MB',
        cleanable: true,
        cleanNote: '清除后不影响使用；反馈问题时需要日志，建议保留。',
      ),
    );

    // ---- 我的数据（只展示） ----
    final downloads = await _storeStat('下载');
    items.add(
      DataOverviewItem(
        kind: DataItemKind.downloads,
        name: '下载歌曲',
        subtitle: '${DataDir.displayPath}/下载，已进本地曲库',
        bytes: downloads.bytes,
        countLabel: downloads.failed ? '统计失败' : '${downloads.count} 个文件',
        statFailed: downloads.failed,
        cleanable: false,
      ),
    );
    final trash = await _storeStat(
      DataDir.trashSub,
      excludeFromCount: {'.nomedia', 'trash_log.json', 'trash_pending.json'},
    );
    items.add(
      DataOverviewItem(
        kind: DataItemKind.trash,
        name: '回收站',
        subtitle: '${DataDir.displayPath}/回收站，可恢复',
        bytes: trash.bytes,
        countLabel: trash.failed ? '统计失败' : '${trash.count} 首',
        statFailed: trash.failed,
        cleanable: false,
      ),
    );
    final backup = await _storeStat(DataDir.backupSub);
    items.add(
      DataOverviewItem(
        kind: DataItemKind.backup,
        name: '备份与诊断',
        subtitle: '${DataDir.displayPath}/备份',
        bytes: backup.bytes,
        countLabel: backup.failed ? '统计失败' : '${backup.count} 个文件',
        statFailed: backup.failed,
        cleanable: false,
      ),
    );
    final lists = await _storeStat(DataDir.listSub);
    items.add(
      DataOverviewItem(
        kind: DataItemKind.lists,
        name: '清单',
        subtitle: '${DataDir.displayPath}/清单，删除/导出记录',
        bytes: lists.bytes,
        countLabel: lists.failed ? '统计失败' : '${lists.count} 个文件',
        statFailed: lists.failed,
        cleanable: false,
      ),
    );

    // 插件本体：plugins/ 直属文件（不含 online_cache 子目录）。
    var pluginBytes = 0;
    var pluginFailed = false;
    try {
      final dir = Directory('${docs.path}/plugins');
      if (await dir.exists()) {
        await for (final e in dir.list(followLinks: false)) {
          if (e is File) pluginBytes += await e.length();
        }
      }
    } catch (_) {
      pluginFailed = true;
    }
    items.add(
      DataOverviewItem(
        kind: DataItemKind.plugins,
        name: '音源插件',
        subtitle: '应用私有目录，导入的插件副本',
        bytes: pluginBytes,
        countLabel: pluginFailed
            ? '统计失败'
            : '${PluginStore.instance.sources.value.length} 个插件',
        statFailed: pluginFailed,
        cleanable: false,
      ),
    );

    // 设置与歌单在 SharedPreferences：按内容估算占用。
    var prefsBytes = 0;
    var prefsCount = 0;
    var prefsFailed = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final key in prefs.getKeys()) {
        prefsCount++;
        prefsBytes += key.length + jsonEncode(prefs.get(key)).length;
      }
    } catch (_) {
      prefsFailed = true;
    }
    items.add(
      DataOverviewItem(
        kind: DataItemKind.prefs,
        name: '设置与歌单',
        subtitle: '收藏、歌单、忽略分组等（估算）',
        bytes: prefsBytes,
        countLabel: prefsFailed ? '统计失败' : '$prefsCount 项',
        statFailed: prefsFailed,
        cleanable: false,
      ),
    );

    return items;
  }

  /// 清理单个缓存分类，返回释放字节数。
  /// 非缓存分类直接拒绝（返回 0），没有删除路径。
  static Future<int> clear(DataItemKind kind) async {
    final docs = await _documents();
    final temp = await _temp();
    switch (kind) {
      case DataItemKind.onlineCache:
        var freed = 0;
        final onlineDir = Directory('${docs.path}/plugins/online_cache');
        final coverDir = Directory('${docs.path}/cache/online_cover');
        if (isSafeCacheDir(
          onlineDir.path,
          name: 'online_cache',
          parentName: 'plugins',
        )) {
          freed += await _clearDirContents(onlineDir);
        }
        if (isSafeCacheDir(
          coverDir.path,
          name: 'online_cover',
          parentName: 'cache',
        )) {
          freed += await _clearDirContents(coverDir);
        }
        OnlineService.debugResetCoverCache();
        return freed;
      case DataItemKind.coverThumbs:
        final dir = Directory('${docs.path}/cache/cover_thumbs');
        if (!isSafeCacheDir(
          dir.path,
          name: 'cover_thumbs',
          parentName: 'cache',
        )) {
          return 0;
        }
        return CoverArtService.clearDiskCache(dirOverride: dir);
      case DataItemKind.scanCache:
        return CacheService.clearAll();
      case DataItemKind.updateApk:
        final apk = File('${temp.path}/qingling-update.apk');
        try {
          if (!await apk.exists()) return 0;
          final type = await FileSystemEntity.type(
            apk.path,
            followLinks: false,
          );
          if (type != FileSystemEntityType.file) return 0;
          final freed = await apk.length();
          await apk.delete();
          return freed;
        } catch (e) {
          // 清缓存失败不吞（#35）。
          rethrow;
        }
      case DataItemKind.logs:
        var freed = 0;
        Object? failure;
        for (final name in ['app.log', 'crash.log']) {
          final f = File('${docs.path}/logs/$name');
          try {
            final type = await FileSystemEntity.type(
              f.path,
              followLinks: false,
            );
            if (type != FileSystemEntityType.file) continue;
            final len = await f.length();
            await f.delete();
            freed += len;
          } catch (e) {
            failure ??= e;
          }
        }
        if (failure != null) throw failure;
        return freed;
      case DataItemKind.downloads:
      case DataItemKind.trash:
      case DataItemKind.backup:
      case DataItemKind.lists:
      case DataItemKind.plugins:
      case DataItemKind.prefs:
        return 0;
    }
  }

  /// 一键清理全部缓存，返回释放字节数。
  static Future<int> clearAllCaches() async {
    var freed = 0;
    for (final kind in DataItemKind.values) {
      freed += await clear(kind);
    }
    return freed;
  }
}
