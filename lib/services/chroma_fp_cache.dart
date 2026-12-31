import 'dart:convert';
import 'dart:io';

import 'cache_service.dart';
import 'app_log.dart';

/// Chroma 指纹缓存：path -> {mtime, size, chroma[36]}。
/// 失效绑定 mtime+size（M15）；mtime/size 未知不用持久缓存。
/// mtime 取 MediaStore DATE_MODIFIED（秒），scoped storage 下直接 stat 不可靠。
class ChromaFpCache {
  static const _fileName = 'chroma_fp_cache.json';
  static const _version = 2; // v2 加 size 绑定，旧条目失效重算

  final Map<String, _Entry> _map;

  ChromaFpCache._(this._map);

  static Future<ChromaFpCache> load() async {
    try {
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      if (!await f.exists()) return ChromaFpCache._({});
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      if (j['version'] != _version) return ChromaFpCache._({});
      final entries = j['entries'] as Map<String, dynamic>? ?? {};
      final map = <String, _Entry>{};
      for (final e in entries.entries) {
        try {
          final m = Map<String, dynamic>.from(e.value as Map);
          final chroma = (m['chroma'] as List)
              .map((v) => (v as num).toDouble())
              .toList();
          if (chroma.length != 36) continue;
          map[e.key] = _Entry(
            mtime: (m['mtime'] as num).toInt(),
            size: (m['size'] as num?)?.toInt() ?? 0,
            chroma: chroma,
          );
        } catch (e) { AppLog.warn('chroma_fp_cache ignored error', e); }
      }
      return ChromaFpCache._(map);
    } catch (e) { AppLog.warn('chroma_fp_cache error', e);
      return ChromaFpCache._({});
    }
  }

  /// 命中返回 36 个 double（3 段 × 12 维），否则 null。
  List<double>? lookup(String path, int mtime, int size) {
    if (mtime <= 0 || size <= 0) return null;
    final e = _map[path];
    if (e == null || e.mtime != mtime || e.size != size) return null;
    return e.chroma;
  }

  void store(String path, int mtime, int size, List<double> chroma) {
    if (chroma.length != 36 || mtime <= 0 || size <= 0) return;
    _map[path] = _Entry(mtime: mtime, size: size, chroma: chroma);
  }

  Future<void> save() async {
    final trimmed = CacheService.trimMap(_map);
    if (trimmed.length != _map.length) { _map..clear()..addAll(trimmed); }
    try {
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      final entries = <String, dynamic>{};
      for (final e in _map.entries) {
        entries[e.key] = {
          'mtime': e.value.mtime,
          'size': e.value.size,
          'chroma': e.value.chroma,
        };
      }
      await f.writeAsString(jsonEncode({'version': _version, 'entries': entries}));
    } catch (e) { AppLog.warn('chroma_fp_cache ignored error', e); }
  }
}

class _Entry {
  final int mtime;
  final int size;
  final List<double> chroma;
  _Entry({required this.mtime, required this.size, required this.chroma});
}
