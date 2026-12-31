import 'dart:convert';
import 'dart:io';

import 'cache_service.dart';
import 'app_log.dart';

/// 分层指纹缓存：path -> {mtime, size, quick, coarse, full}。
///
/// 快速预筛、粗筛与全哈希都按路径+mtime+大小绑定：文件未变零重算，
/// 局部扫描只算变化文件。旧格式（只有 fp）自然失效重算一次。
class FingerprintCache {
  static const _fileName = 'fingerprint_cache.json';
  static const _maxEntries = CacheService.maxEntriesPerCache;

  final Map<String, _Entry> _entries = {};
  bool _dirty = false;

  FingerprintCache._();

  static Future<FingerprintCache> load() async {
    final c = FingerprintCache._();
    try {
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      if (await f.exists()) {
        final raw = jsonDecode(await f.readAsString());
        if (raw is Map<String, dynamic>) {
          raw.forEach((k, v) {
            // 逐条隔离：一条类型损坏不拖垮整表（M15/M19 口径）。
            try {
              if (v is Map<String, dynamic>) {
                c._entries[k] = _Entry(
                  (v['mtime'] as num?)?.toInt() ?? 0,
                  (v['size'] as num?)?.toInt() ?? 0,
                  v['quick'] as String? ?? '',
                  v['coarse'] as String? ?? '',
                  v['full'] as String? ?? '',
                );
              }
            } catch (e) {
              AppLog.warn('fingerprint_cache skip bad entry', e);
            }
          });
        }
      }
    } catch (e) {
      AppLog.warn('fingerprint_cache error', e);
      // 缓存损坏就丢弃重建，不影响主流程
    }
    return c;
  }

  _Entry? _valid(String path, int mtime, int size) {
    // mtime/size 未知（<=0）不用持久缓存（M15）：0 值会与
    // 旧条目永久相等误命中，文件换了也复用旧指纹。
    if (mtime <= 0 || size <= 0) return null;
    final e = _entries[path];
    if (e == null) return null;
    // mtime 由调用方从 MediaStore DATE_MODIFIED 传入（秒），
    // 不再 FileStat 走直接路径（scoped storage 下可能无权限）。
    // size 一并校验：同秒内改文件 mtime 不变时靠大小兜底。
    return (mtime == e.mtime && size == e.size) ? e : null;
  }

  /// 快速预筛命中返回指纹；未命中返回 null。
  String? lookupQuick(String path, int mtime, int size) {
    final e = _valid(path, mtime, size);
    return (e == null || e.quick.isEmpty) ? null : e.quick;
  }

  /// 粗筛命中返回指纹；未命中返回 null。
  String? lookupCoarse(String path, int mtime, int size) {
    final e = _valid(path, mtime, size);
    return (e == null || e.coarse.isEmpty) ? null : e.coarse;
  }

  /// 全哈希命中返回哈希；未命中返回 null。
  String? lookupFull(String path, int mtime, int size) {
    final e = _valid(path, mtime, size);
    return (e == null || e.full.isEmpty) ? null : e.full;
  }

  void storeQuick(String path, int mtime, int size, String quick) {
    if (quick.isEmpty || mtime <= 0 || size <= 0) return;
    final old = _valid(path, mtime, size);
    _entries[path] = _Entry(
      mtime,
      size,
      quick,
      old?.coarse ?? '',
      old?.full ?? '',
    );
    _dirty = true;
  }

  void storeCoarse(String path, int mtime, int size, String coarse) {
    if (coarse.isEmpty || mtime <= 0 || size <= 0) return;
    final old = _valid(path, mtime, size);
    _entries[path] = _Entry(
      mtime,
      size,
      old?.quick ?? '',
      coarse,
      old?.full ?? '',
    );
    _dirty = true;
  }

  void storeFull(String path, int mtime, int size, String full) {
    if (full.isEmpty || mtime <= 0 || size <= 0) return;
    final old = _valid(path, mtime, size);
    _entries[path] = _Entry(
      mtime,
      size,
      old?.quick ?? '',
      old?.coarse ?? '',
      full,
    );
    _dirty = true;
  }

  Future<void> save() async {
    if (!_dirty) return;
    try {
      var list = _entries.entries.toList();
      if (list.length > _maxEntries) {
        list = list.sublist(list.length - _maxEntries);
      }
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      // 原子写：写一半被杀只坏临时文件
      final tmp = File('${dir.path}/$_fileName.tmp');
      await tmp.writeAsString(
        jsonEncode({
          for (final e in list)
            e.key: {
              'mtime': e.value.mtime,
              'size': e.value.size,
              'quick': e.value.quick,
              'coarse': e.value.coarse,
              'full': e.value.full,
            },
        }),
      );
      await tmp.rename(f.path);
      _dirty = false;
    } catch (e) {
      AppLog.warn('fingerprint_cache error', e);
      // ignore
    }
  }
}

class _Entry {
  final int mtime;
  final int size;
  final String quick;
  final String coarse;
  final String full;
  _Entry(this.mtime, this.size, this.quick, this.coarse, this.full);
}
