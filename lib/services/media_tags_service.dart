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
class CoverArtService {
  static final _cache = <String, Uint8List?>{};
  static final _inflight = <String, Future<Uint8List?>>{};
  static const _maxEntries = 300;

  static Future<Uint8List?> load(int id, String path, int sizeBytes) {
    final key = '$path|$sizeBytes';
    if (_cache.containsKey(key)) return Future.value(_cache[key]);
    return _inflight.putIfAbsent(key, () async {
      Uint8List? bytes;
      try {
        final r = await ScanChannel.channel
            .invokeMethod('coverArt', {'id': id, 'path': path, 'maxSize': 512})
            .timeout(const Duration(seconds: 15));
        if (r is Uint8List && r.isNotEmpty) bytes = r;
      } catch (e) {
        AppLog.warn('cover art load failed', e);
      }
      AppLog.info(
        'cover art ${bytes == null ? 'none' : 'ok ${bytes.length}B'}',
      );
      if (_cache.length >= _maxEntries) _cache.remove(_cache.keys.first);
      _cache[key] = bytes;
      _inflight.remove(key);
      return bytes;
    });
  }
}
