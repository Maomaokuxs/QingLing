import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

import '../models/song_file.dart';
import 'app_log.dart';
import 'native_channels.dart';

/// 响度标准化：原生三段采样算近似综合响度与峰值，Dart 侧换算
/// 增益并缓存。目标约 -18 dBFS，增益钳制且受峰值限制，
/// 避免把安静的歌推到削波。分析失败回退 0 dB，不影响播放。
class LoudnessService {
  static const targetDb = -18.0;
  static const minGainDb = -12.0;
  static const maxGainDb = 8.0;

  /// 开启标准化时的基准音量：留出约 5 dB 提升空间，
  /// 安静的歌能抬、响的歌往下压，整体听感更齐。
  static const baseVolume = 0.56;

  static const _cacheKey = 'loudness_gain_cache_v1';
  static const _maxCacheEntries = 1000;

  static Map<String, double>? _cache;
  static Future<void>? _loading;
  static Future<void> _queue = Future.value();
  static final _inflight = <String, Future<double?>>{};

  static String cacheKeyFor(SongFile song) =>
      '${song.path}|${song.dateModified}|${song.sizeBytes}';

  /// 由综合响度与峰值算增益：先对齐目标，再受峰值上限
  /// （留 1 dB 余量）与增益钳制约束。
  static double gainFor({required double rmsDb, required double peakDb}) {
    if (!rmsDb.isFinite || !peakDb.isFinite) return 0;
    var gain = targetDb - rmsDb;
    final peakLimit = -1.0 - peakDb;
    if (gain > peakLimit) gain = peakLimit;
    return gain.clamp(minGainDb, maxGainDb).toDouble();
  }

  /// 增益换算播放器音量（0~1）。
  static double volumeForGain(double gainDb) {
    final v = baseVolume * math.pow(10, gainDb / 20).toDouble();
    return v.clamp(0.04, 1.0).toDouble();
  }

  static Future<void> _loadCache() {
    if (_cache != null) return Future.value();
    return _loading ??= () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_cacheKey);
        final decoded = raw == null ? null : jsonDecode(raw);
        _cache = {
          if (decoded is Map)
            for (final e in decoded.entries)
              if (e.value is num) e.key.toString(): (e.value as num).toDouble(),
        };
      } catch (e) {
        AppLog.warn('loudness cache load failed', e);
        _cache = {};
      }
    }();
  }

  static Future<void> _saveCache() async {
    try {
      final cache = _cache ?? {};
      while (cache.length > _maxCacheEntries) {
        cache.remove(cache.keys.first);
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cacheKey, jsonEncode(cache));
    } catch (e) {
      AppLog.warn('loudness cache save failed', e);
    }
  }

  /// 已缓存增益（同步查，未加载/未分析返回 null）。
  static double? cachedGain(SongFile song) => _cache?[cacheKeyFor(song)];

  /// 分析一首歌的增益：命中缓存直接返回；未命中排队串行分析
  /// （一次只解一首，不与播放抢资源），失败返回 null。
  static Future<double?> gainForSong(SongFile song) {
    final key = cacheKeyFor(song);
    final hit = _cache?[key];
    if (hit != null) return Future.value(hit);
    final running = _inflight[key];
    if (running != null) return running;
    late final Future<double?> task;
    task = _queue.then((_) async {
      await _loadCache();
      final cached = _cache?[key];
      if (cached != null) return cached;
      try {
        final result = await ScanChannel.channel
            .invokeMapMethod<String, dynamic>('loudnessStats', {
              'id': song.id,
              'path': song.path,
            });
        final rms = (result?['rmsDb'] as num?)?.toDouble();
        final peak = (result?['peakDb'] as num?)?.toDouble();
        if (rms == null || peak == null) return null;
        final gain = gainFor(rmsDb: rms, peakDb: peak);
        _cache![key] = gain;
        unawaited(_saveCache());
        return gain;
      } catch (e) {
        AppLog.warn('loudness analyze failed fmt=${song.extension}', e);
        return null;
      } finally {
        _inflight.remove(key);
      }
    });
    _inflight[key] = task;
    _queue = task.then((_) {}, onError: (_) {});
    return task;
  }

  /// 预取下一首增益，切歌时已就绪不爆音。
  static void prefetch(SongFile? song) {
    if (song == null) return;
    unawaited(gainForSong(song));
  }
}
