import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../models/song_file.dart';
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

  /// 只删内存条目，配合 [flush] 落盘：外部编辑（Lyrico）保存后
  /// 失效旧结果，同名 .lrc 刚生成时音频 size 没变，不删会命中旧值。
  void removeMemory(String path) => _map.remove(path);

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

/// 封面图读取：native 内嵌图/同目录图，内存 LRU + 磁盘缩略图缓存
/// + 在途去重。无封面返回 null（界面回退占位图）。
///
/// 并发必须限流：冷启动字母跳转会瞬间构建几百行，未限流时每行一个
/// native 线程读内嵌原图 + 解码位图，Java 堆（256MB）直接 OOM 崩溃
/// （2026-12-27 小米 15 点 O 再点 A 三次崩溃实证）。最多 4 个在途，
/// 排队后进先出：当前可见行优先，滚过去的旧请求靠后；后台预建走
/// 低优先级队列，永远让可见行先行。
///
/// 磁盘缩略图：cache/cover_thumbs/，键含路径+mtime+size（文件一变
/// 自动失效），按尺寸分档（160/256/512），总量封顶约 50MB 按最旧
/// 淘汰；无封面写 .none 负缓存，冷启动不重复读。启动空闲/扫描完成
/// 后台预建全库 160 档，跳字母直接出图不再等加载。
class CoverArtService {
  static final _cache = <String, Uint8List?>{};
  static final _inflight = <String, Future<Uint8List?>>{};
  // 条数上限放宽到全库量级：真正的内存闸是下面的字节上限；
  // 旧值 300 会让预建好的封面互相淘汰，跳字母又要异步读盘闪占位。
  static const _maxEntries = 4096;
  static const _maxCacheBytes = 24 * 1024 * 1024;
  static const maxConcurrent = 4;

  /// 磁盘缩略图总量上限（约 50MB），超限淘汰到 45MB。
  static const maxDiskBytes = 50 * 1024 * 1024;
  static var _cacheBytes = 0;
  static var _active = 0;
  static final _waiters = <Completer<void>>[];
  static final _lowWaiters = <Completer<void>>[];
  static var _writesSincePrune = 0;
  static var _prebuildGen = 0;

  /// 测试观测：历史最大并发。
  static var debugMaxConcurrent = 0;

  /// 测试注入磁盘缓存目录；生产为 null 走 cache/cover_thumbs。
  static Directory? debugDiskDir;

  /// 已解析的磁盘缓存目录：同步命中（peekSync）靠它首帧出图。
  static Directory? _resolvedDir;

  static void debugReset() {
    _cache.clear();
    _inflight.clear();
    _cacheBytes = 0;
    _resolvedDir = null;
    debugMaxConcurrent = 0;
    _prebuildGen++;
  }

  static Future<void> _acquire({bool lowPriority = false}) {
    if (_active < maxConcurrent) {
      _active++;
      if (_active > debugMaxConcurrent) debugMaxConcurrent = _active;
      return Future.value();
    }
    final c = Completer<void>();
    (lowPriority ? _lowWaiters : _waiters).add(c);
    return c.future;
  }

  static void _release() {
    if (_waiters.isNotEmpty) {
      // 后进先出：名额直接转给最新可见请求，_active 不变。
      _waiters.removeLast().complete();
    } else if (_lowWaiters.isNotEmpty) {
      _lowWaiters.removeAt(0).complete();
    } else {
      _active--;
    }
  }

  /// 尺寸分档：列表行 156→160，详情 216→256，大封面 512。
  static int bucketOf(int maxSize) =>
      maxSize <= 160 ? 160 : (maxSize <= 256 ? 256 : 512);

  static String _diskName(String key) =>
      sha1.convert(utf8.encode(key)).toString();

  static Future<Directory?> _diskDir() async {
    try {
      final dir =
          debugDiskDir ??
          Directory('${(await CacheService.cacheDir()).path}/cover_thumbs');
      if (!await dir.exists()) await dir.create(recursive: true);
      _resolvedDir = dir;
      return dir;
    } catch (e) {
      AppLog.warn('cover thumb dir failed', e);
      return null;
    }
  }

  /// 读磁盘缩略图：命中返回字节，负缓存返回 (null,true)，未命中 (null,false)。
  static Future<(Uint8List?, bool)> _diskRead(String key) async {
    final dir = await _diskDir();
    if (dir == null) return (null, false);
    final name = _diskName(key);
    try {
      final none = File('${dir.path}/$name.none');
      if (await none.exists()) return (null, true);
      final f = File('${dir.path}/$name.jpg');
      if (await f.exists()) {
        final bytes = await f.readAsBytes();
        if (bytes.isNotEmpty) {
          // LRU 触碰节流：一周没碰才更新 mtime，避免每行一次写。
          try {
            final mt = await f.lastModified();
            if (DateTime.now().difference(mt).inDays >= 7) {
              await f.setLastModified(DateTime.now());
            }
          } catch (_) {}
          return (bytes, true);
        }
      }
    } catch (e) {
      AppLog.warn('cover thumb read failed', e);
    }
    return (null, false);
  }

  static Future<void> _diskWrite(String key, Uint8List? bytes) async {
    final dir = await _diskDir();
    if (dir == null) return;
    final name = _diskName(key);
    try {
      if (bytes == null || bytes.isEmpty) {
        await File('${dir.path}/$name.none').writeAsBytes(const []);
      } else {
        final tmp = File('${dir.path}/$name.tmp');
        await tmp.writeAsBytes(bytes, flush: true);
        await tmp.rename('${dir.path}/$name.jpg');
      }
      if (++_writesSincePrune >= 200) {
        _writesSincePrune = 0;
        unawaited(pruneDisk());
      }
    } catch (e) {
      AppLog.warn('cover thumb write failed', e);
    }
  }

  /// 磁盘缩略图总量封顶：超 50MB 按 mtime 最旧淘汰到 45MB。
  static Future<void> pruneDisk() async {
    final dir = await _diskDir();
    if (dir == null) return;
    try {
      final files = <(File, int, DateTime)>[];
      var total = 0;
      await for (final e in dir.list()) {
        if (e is File && !e.path.endsWith('.tmp')) {
          final len = await e.length();
          total += len;
          files.add((e, len, await e.lastModified()));
        }
      }
      if (total <= maxDiskBytes) return;
      files.sort((a, b) => a.$3.compareTo(b.$3));
      for (final (f, len, _) in files) {
        if (total <= maxDiskBytes - 5 * 1024 * 1024) break;
        await f.delete();
        total -= len;
      }
      AppLog.info('cover thumbs pruned to $total bytes');
    } catch (e) {
      AppLog.warn('cover thumb prune failed', e);
    }
  }

  static void _remember(String key, Uint8List? bytes) {
    final old = _cache.remove(key);
    if (old != null) _cacheBytes -= old.length;
    _cache[key] = bytes;
    _cacheBytes += bytes?.length ?? 0;
    while (_cache.length > _maxEntries || _cacheBytes > _maxCacheBytes) {
      final oldest = _cache.remove(_cache.keys.first);
      _cacheBytes -= oldest?.length ?? 0;
    }
  }

  /// 同步命中：内存缓存或磁盘缩略图（负缓存含在内）已建好时，
  /// 首帧直接给结果，不走 Future、不闪占位。返回 (是否命中, 字节)；
  /// 字节为 null 且命中 = 确认无封面，可直接显示占位。
  /// 同步读盘只读 ~10KB 缩略图且只发生在可见行构建时，
  /// 预建完成后跳字母/滚动新行都靠它首帧出真图。
  static (bool, Uint8List?) _peekSync(String key) {
    if (_cache.containsKey(key)) {
      final hit = _cache.remove(key);
      _cache[key] = hit; // LRU 触碰
      return (true, hit);
    }
    final dir = debugDiskDir ?? _resolvedDir;
    if (dir == null) return (false, null);
    try {
      final name = _diskName(key);
      if (File('${dir.path}/$name.none').existsSync()) {
        _remember(key, null);
        return (true, null);
      }
      final f = File('${dir.path}/$name.jpg');
      if (f.existsSync()) {
        final bytes = f.readAsBytesSync();
        if (bytes.isNotEmpty) {
          _remember(key, bytes);
          return (true, bytes);
        }
      }
    } catch (e) {
      AppLog.warn('cover thumb sync read failed', e);
    }
    return (false, null);
  }

  /// 曲库封面同步命中（见 [_peekSync]），参数与 [load] 一致。
  static (bool, Uint8List?) peekSync(
    String path,
    int sizeBytes, {
    int maxSize = 512,
    int mtime = 0,
  }) {
    final bucket = bucketOf(maxSize.clamp(64, 512));
    return _peekSync('$path|$mtime|$sizeBytes|$bucket');
  }

  /// 回收站封面同步命中（见 [_peekSync]），参数与 [loadTrash] 一致。
  static (bool, Uint8List?) peekTrashSync(
    String cacheKey, {
    int maxSize = 160,
  }) {
    final bucket = bucketOf(maxSize.clamp(64, 512));
    return _peekSync('trash|$cacheKey|$bucket');
  }

  static Future<Uint8List?> _load(
    String key,
    Future<Uint8List?> Function(int bucket) fetchNative,
    int bucket, {
    bool lowPriority = false,
  }) {
    if (_cache.containsKey(key)) {
      final hit = _cache.remove(key);
      _cache[key] = hit; // LRU 触碰
      return Future.value(hit);
    }
    return _inflight.putIfAbsent(key, () async {
      Uint8List? bytes;
      try {
        // 磁盘命中不占原生限流名额：旧写法读盘也排队，
        // 可见行要等前面几行读完才出图，逐行闪占位。
        final (disk, hit) = await _diskRead(key);
        if (hit) {
          bytes = disk;
        } else {
          await _acquire(lowPriority: lowPriority);
          try {
            bytes = await fetchNative(bucket);
          } finally {
            _release();
          }
          await _diskWrite(key, bytes);
        }
      } catch (e) {
        AppLog.warn('cover art load failed', e);
      }
      _remember(key, bytes);
      _inflight.remove(key);
      return bytes;
    });
  }

  static Future<Uint8List?> load(
    int id,
    String path,
    int sizeBytes, {
    int maxSize = 512,
    int mtime = 0,
    bool lowPriority = false,
  }) {
    final bucket = bucketOf(maxSize.clamp(64, 512));
    final key = '$path|$mtime|$sizeBytes|$bucket';
    return _load(
      key,
      (b) async {
        final r = await ScanChannel.channel
            .invokeMethod('coverArt', {'id': id, 'path': path, 'maxSize': b})
            .timeout(const Duration(seconds: 15));
        return (r is Uint8List && r.isNotEmpty) ? r : null;
      },
      bucket,
      lowPriority: lowPriority,
    );
  }

  /// 回收站封面：读回收站文件内嵌图，走同一限流与磁盘缓存。
  /// [source] 为 TrashService.coverSource 给的原生定位描述
  /// （{root,sub,name} 或本地 {path}），[cacheKey] 含文件名+大小。
  static Future<Uint8List?> loadTrash(
    Map<String, dynamic> source,
    String cacheKey, {
    int maxSize = 160,
  }) {
    final bucket = bucketOf(maxSize.clamp(64, 512));
    return _load('trash|$cacheKey|$bucket', (b) async {
      final r = await ScanChannel.channel
          .invokeMethod('trashCoverArt', {...source, 'maxSize': b})
          .timeout(const Duration(seconds: 15));
      return (r is Uint8List && r.isNotEmpty) ? r : null;
    }, bucket);
  }

  /// 后台预建全库 160 档缩略图：2 路低优先级，可见行永远先行；
  /// 新一轮（扫描完成/启动）自动作废旧一轮。已缓存的只查磁盘跳过。
  static Future<void> prebuild(
    List<SongFile> songs, {
    Duration delay = Duration.zero,
  }) async {
    final gen = ++_prebuildGen;
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    if (gen != _prebuildGen || songs.isEmpty) return;
    final list = List<SongFile>.of(songs);
    var next = 0;
    var done = 0;
    Future<void> worker() async {
      while (gen == _prebuildGen) {
        final i = next++;
        if (i >= list.length) return;
        final s = list[i];
        try {
          await load(
            s.id,
            s.path,
            s.sizeBytes,
            maxSize: 160,
            mtime: s.dateModified,
            lowPriority: true,
          );
        } catch (_) {}
        if (++done % 100 == 0) {
          // 让帧：预建绝不抢 UI
          await Future<void>.delayed(const Duration(milliseconds: 16));
        }
      }
    }

    await Future.wait([worker(), worker()]);
    if (gen == _prebuildGen) {
      AppLog.info('cover thumbs prebuilt for ${list.length} songs');
      await pruneDisk();
    }
  }
}
