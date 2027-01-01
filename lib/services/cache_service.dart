import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'app_log.dart';

/// 扫描缓存管理：扫描结果 / 文件指纹 / chroma 声学 / 封面歌词四项 JSON 缓存。
///
/// 所有缓存的 key 都绑定了 path + mtime（封面歌词还绑定 size），
/// 文件内容一变就自动失效重算，所以：
/// - 缓存不会影响扫描结果的可信度，只跳过"没变过的文件"的重复计算；
/// - 清除缓存只会让下次扫描变慢（增量变全量），结果完全不受影响。
/// - 算法改动后需手动清除：旧缓存的分组结果按旧算法算出，不会自动更新。
class CacheService {
  /// 单个映射类缓存条数上限（指纹/chroma/频谱/标签），超限淘汰最旧。
  static const maxEntriesPerCache = 20000;

  /// 五个扫描缓存总量上限，超限按修改时间淘汰最旧的缓存文件。
  static const maxTotalBytes = 50 * 1024 * 1024;

  /// 映射裁剪：只保留最后插入的 [max] 条（Map 保插入序）。
  static Map<String, V> trimMap<V>(
    Map<String, V> map, [
    int max = maxEntriesPerCache,
  ]) {
    if (map.length <= max) return map;
    final keys = map.keys.toList();
    return {for (final k in keys.sublist(keys.length - max)) k: map[k] as V};
  }

  /// 五个扫描缓存统一存放目录：内部文档目录 cache/ 子目录。
  /// 旧位置（文档目录根）的缓存不迁移，启动时清理、重扫重建。
  /// 测试注入文档目录；生产走 path_provider。
  static Directory? debugDocumentsDir;

  static Future<Directory> cacheDir() async {
    final base = debugDocumentsDir ?? await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/cache');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// 清理旧位置残留缓存（文档目录根下五个缓存文件）。
  static Future<void> cleanLegacyCaches() async {
    try {
      final base = await getApplicationDocumentsDirectory();
      for (final n in _names) {
        final f = File('${base.path}/$n');
        if (await f.exists()) await f.delete();
      }
    } catch (e) {
      AppLog.warn('cache_service ignored error', e);
    }
  }

  static const _names = [
    'scan_cache.json', // 扫描结果（增量扫描依据）
    'fingerprint_cache.json', // 文件指纹（Tier 4）
    'chroma_fp_cache.json', // 同名组声学细分指纹
    'spectral_cache.json', // 频谱截止（假无损检测）
    'media_tags_cache.json', // 封面/歌词检测
  ];

  /// 各缓存文件占用（诊断导出用，只给大小不给内容）。
  static Future<Map<String, int>> sizesByName() async {
    final out = <String, int>{};
    try {
      final dir = await cacheDir();
      for (final n in _names) {
        final f = File('${dir.path}/$n');
        out[n] = await f.exists() ? await f.length() : 0;
      }
    } catch (e) {
      AppLog.warn('cache sizes failed', e);
    }
    return out;
  }

  /// 总量超限时按修改时间从旧到新删缓存文件，直到回到上限内。
  /// 缓存可重建，删除只让下次扫描变慢，不影响结果。
  static Future<void> enforceTotalLimit({int limit = maxTotalBytes}) async {
    try {
      final dir = await cacheDir();
      final files = <File>[];
      var total = 0;
      for (final n in _names) {
        final f = File('${dir.path}/$n');
        if (await f.exists()) {
          files.add(f);
          total += await f.length();
        }
      }
      if (total <= limit) return;
      files.sort(
        (a, b) => a.lastModifiedSync().compareTo(b.lastModifiedSync()),
      );
      for (final f in files) {
        if (total <= limit) break;
        final len = await f.length();
        await f.delete();
        total -= len;
        AppLog.info(
          'cache evicted over limit: ${f.path.split('/').last} $len bytes',
        );
      }
    } catch (e) {
      AppLog.warn('cache enforce limit failed', e);
    }
  }

  static Future<int> sizeBytes() async {
    var total = 0;
    try {
      final dir = await cacheDir();
      for (final n in _names) {
        final f = File('${dir.path}/$n');
        if (await f.exists()) total += await f.length();
      }
    } catch (e) {
      AppLog.warn('cache_service ignored error', e);
    }
    return total;
  }

  /// 清除全部扫描缓存，返回释放的字节数。
  /// 不碰回收站、设置和忽略列表。
  static Future<int> clearAll() async {
    var freed = 0;
    try {
      final dir = await cacheDir();
      for (final n in _names) {
        final f = File('${dir.path}/$n');
        if (await f.exists()) {
          freed += await f.length();
          await f.delete();
        }
      }
    } catch (e) {
      // 清缓存失败不吞（#35）：抛给调用方如实提示。
      AppLog.warn('cache_service clear failed', e);
      rethrow;
    }
    return freed;
  }
}
