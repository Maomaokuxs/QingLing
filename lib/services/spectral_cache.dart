import 'dart:convert';
import 'dart:io';

import 'cache_service.dart';

import 'spectral_analysis_service.dart';
import 'app_log.dart';

/// 频谱截止缓存：path -> {mtime, size, cutoffHz, sampleRate}。
/// 失效绑定 mtime+size（M15）；mtime/size 未知不用持久缓存。
/// mtime 取 MediaStore DATE_MODIFIED（秒），scoped storage 下直接 stat 不可靠。
class SpectralCache {
  static const _fileName = 'spectral_cache.json';
  static const _version = 2; // v2 加 size 绑定，旧条目失效重算

  final Map<String, _Entry> _map;

  SpectralCache._(this._map);

  static Future<SpectralCache> load() async {
    try {
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      if (!await f.exists()) return SpectralCache._({});
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      if (j['version'] != _version) return SpectralCache._({});
      final entries = j['entries'] as Map<String, dynamic>? ?? {};
      final map = <String, _Entry>{};
      for (final e in entries.entries) {
        try {
          final m = Map<String, dynamic>.from(e.value as Map);
          map[e.key] = _Entry(
            mtime: (m['mtime'] as num).toInt(),
            size: (m['size'] as num?)?.toInt() ?? 0,
            cutoffHz: (m['cutoffHz'] as num).toDouble(),
            sampleRate: (m['sampleRate'] as num).toInt(),
          );
        } catch (e) { AppLog.warn('spectral_cache ignored error', e); }
      }
      return SpectralCache._(map);
    } catch (e) { AppLog.warn('spectral_cache error', e);
      return SpectralCache._({});
    }
  }

  /// 命中返回频谱结果，否则 null。
  SpectralResult? lookup(String path, int mtime, int size) {
    if (mtime <= 0 || size <= 0) return null;
    final e = _map[path];
    if (e == null || e.mtime != mtime || e.size != size) return null;
    return SpectralResult(cutoffHz: e.cutoffHz, sampleRate: e.sampleRate);
  }

  void store(String path, int mtime, int size, SpectralResult r) {
    if (mtime <= 0 || size <= 0) return;
    _map[path] = _Entry(
      mtime: mtime,
      size: size,
      cutoffHz: r.cutoffHz,
      sampleRate: r.sampleRate,
    );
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
          'cutoffHz': e.value.cutoffHz,
          'sampleRate': e.value.sampleRate,
        };
      }
      await f.writeAsString(jsonEncode({'version': _version, 'entries': entries}));
    } catch (e) { AppLog.warn('spectral_cache ignored error', e); }
  }
}

class _Entry {
  final int mtime;
  final int size;
  final double cutoffHz;
  final int sampleRate;
  _Entry({
    required this.mtime,
    required this.size,
    required this.cutoffHz,
    required this.sampleRate,
  });
}
