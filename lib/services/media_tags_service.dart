import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'cache_service.dart';
import 'app_log.dart';
import 'native_channels.dart';

/// 封面/歌词检测服务：native 查内嵌封面 + 同名 .lrc，结果按 path+size+mtime 缓存。
class MediaTagsService {
  /// 返回 {'hasCover': bool, 'hasLyrics': bool}，失败返回 null
  static Future<Map<String, bool>?> checkTags(int id, String path) async {
    try {
      final r = await ScanChannel.channel
          .invokeMethod('mediaTags', {'id': id, 'path': path})
          .timeout(const Duration(seconds: 15));
      final m = Map<String, dynamic>.from(r as Map);
      return {
        'hasCover': m['hasCover'] == true,
        'hasLyrics': m['hasLyrics'] == true,
      };
    } catch (e) {
      AppLog.warn('media_tags_service error', e);
      return null;
    }
  }
}

/// 封面/歌词检测结果缓存：key=path，value={size, mtime, hasCover, hasLyrics}
class MediaTagsCache {
  static const _fileName = 'media_tags_cache.json';
  final Map<String, Map<String, dynamic>> _map;

  MediaTagsCache(this._map);

  static Future<MediaTagsCache> load() async {
    try {
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      if (!await f.exists()) return MediaTagsCache({});
      final m = Map<String, dynamic>.from(json.decode(await f.readAsString()));
      return MediaTagsCache(
        m.map((k, v) => MapEntry(k, Map<String, dynamic>.from(v as Map))),
      );
    } catch (e) {
      AppLog.warn('media_tags_service error', e);
      return MediaTagsCache({});
    }
  }

  /// 命中返回 {'hasCover':bool,'hasLyrics':bool}，未命中返回 null
  Map<String, bool>? get(String path, int size) {
    final e = _map[path];
    if (e == null) return null;
    if (e['size'] != size) return null;
    return {
      'hasCover': e['hasCover'] == true,
      'hasLyrics': e['hasLyrics'] == true,
    };
  }

  Future<void> put(String path, int size, bool hasCover, bool hasLyrics) async {
    putMemory(path, size, hasCover, hasLyrics);
    await _save();
  }

  /// 只写内存不落盘，攒批后 [flush]：批量检测时避免每首全文件写一遍。
  void putMemory(String path, int size, bool hasCover, bool hasLyrics) {
    _map[path] = {'size': size, 'hasCover': hasCover, 'hasLyrics': hasLyrics};
  }

  Future<void> flush() => _save();

  Future<void> _save() async {
    final trimmed = CacheService.trimMap(_map);
    if (trimmed.length != _map.length) {
      _map
        ..clear()
        ..addAll(trimmed);
    }
    try {
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      await f.writeAsString(json.encode(_map));
    } catch (e) {
      AppLog.warn('media_tags_service ignored error', e);
    }
  }
}

/// 封面图读取：native 内嵌图/同目录图，内存 LRU 缓存 + 在途去重。
/// 无封面返回 null（界面回退占位图）；日志只记成功/无图，不记歌名路径。
///
/// 并发必须限流：冷启动字母跳转会瞬间构建几百行，未限流时每行一个
/// native 线程读内嵌原图 + 解码位图，Java 堆（256MB）直接 OOM 崩溃
/// （2026-12-27 小米 15 点 O 再点 A 三次崩溃实证）。最多 4 个在途，
/// 排队后进先出：当前可见行优先，滚过去的旧请求靠后。
/// 缓存按字节封顶，不只按条数（300 张 512px JPEG 可达几十 MB）。
class CoverArtService {
  static final _cache = <String, Uint8List?>{};
  static final _inflight = <String, Future<Uint8List?>>{};
  static const _maxEntries = 300;
  static const _maxCacheBytes = 24 * 1024 * 1024;
  static const maxConcurrent = 4;
  static var _cacheBytes = 0;
  static var _active = 0;
  static final _waiters = <Completer<void>>[];

  /// 测试观测：历史最大并发。
  static var debugMaxConcurrent = 0;

  static void debugReset() {
    _cache.clear();
    _inflight.clear();
    _cacheBytes = 0;
    debugMaxConcurrent = 0;
  }

  static Future<void> _acquire() {
    if (_active < maxConcurrent) {
      _active++;
      if (_active > debugMaxConcurrent) debugMaxConcurrent = _active;
      return Future.value();
    }
    final c = Completer<void>();
    _waiters.add(c);
    return c.future;
  }

  static void _release() {
    if (_waiters.isNotEmpty) {
      // 后进先出：名额直接转给最新请求，_active 不变。
      _waiters.removeLast().complete();
    } else {
      _active--;
    }
  }

  static Future<Uint8List?> load(
    int id,
    String path,
    int sizeBytes, {
    int maxSize = 512,
  }) {
    final size = maxSize.clamp(64, 512);
    final key = '$path|$sizeBytes|$size';
    if (_cache.containsKey(key)) {
      final hit = _cache.remove(key);
      _cache[key] = hit; // LRU 触碰
      return Future.value(hit);
    }
    return _inflight.putIfAbsent(key, () async {
      await _acquire();
      Uint8List? bytes;
      try {
        final r = await ScanChannel.channel
            .invokeMethod('coverArt', {'id': id, 'path': path, 'maxSize': size})
            .timeout(const Duration(seconds: 15));
        if (r is Uint8List && r.isNotEmpty) bytes = r;
      } catch (e) {
        AppLog.warn('cover art load failed', e);
      } finally {
        _release();
      }
      AppLog.info(
        'cover art ${bytes == null ? 'none' : 'ok ${bytes.length}B'}',
      );
      _cache[key] = bytes;
      _cacheBytes += bytes?.length ?? 0;
      while (_cache.length > _maxEntries || _cacheBytes > _maxCacheBytes) {
        final oldest = _cache.remove(_cache.keys.first);
        _cacheBytes -= oldest?.length ?? 0;
      }
      _inflight.remove(key);
      return bytes;
    });
  }
}
