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
  /// 解析原生检测结果（纯逻辑可测）：两字段必须是 bool，
  /// 缺字段/类型不对返回 null 表示未知（#19），
  /// 不默认 false 冒充「确认没有封面/歌词」。
  static Map<String, bool>? parseTagsResult(Object? r) {
    if (r is! Map) return null;
    final cover = r['hasCover'];
    final lyrics = r['hasLyrics'];
    if (cover is! bool || lyrics is! bool) return null;
    return {'hasCover': cover, 'hasLyrics': lyrics};
  }

  /// 返回 {'hasCover': bool, 'hasLyrics': bool}，失败返回 null
  static Future<Map<String, bool>?> checkTags(int id, String path) async {
    try {
      final r = await ScanChannel.channel
          .invokeMethod('mediaTags', {'id': id, 'path': path})
          .timeout(const Duration(seconds: 15));
      return parseTagsResult(r);
    } catch (e) {
      AppLog.warn('media_tags_service error', e);
      return null;
    }
  }
}

/// 封面/歌词检测结果缓存：key=path，
/// value={size, mtime, lrcSig, hasCover, hasLyrics}。
/// 命中必须 size+mtime+lrcSig 全对（M27）：外部改封面
/// （mtime 变）或同名 .lrc 新增/变化（lrcSig 变）不再
/// 命中旧结果；mtime 未知（<=0）不查不用。单例共享 +
/// 写入串行队列 + 代次：失效后旧代次在途结果不写回。
class MediaTagsCache {
  static const _fileName = 'media_tags_cache.json';
  final Map<String, Map<String, dynamic>> _map;
  int _generation = 0;
  Future<void>? _writeQueue;
  int _writesPending = 0;

  MediaTagsCache(this._map);

  static MediaTagsCache? _instance;
  static Future<MediaTagsCache>? _loading;

  int get generation => _generation;

  static void debugResetSingleton() {
    _instance = null;
    _loading = null;
  }

  static Future<MediaTagsCache> load() {
    if (_instance != null) return Future.value(_instance);
    return _loading ??= _loadFromDisk().then((c) {
      _instance = c;
      _loading = null;
      return c;
    });
  }

  static Future<MediaTagsCache> _loadFromDisk() async {
    try {
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      if (!await f.exists()) return MediaTagsCache({});
      final m = Map<String, dynamic>.from(json.decode(await f.readAsString()));
      final map = <String, Map<String, dynamic>>{};
      for (final e in m.entries) {
        // 坏条目逐条隔离，不拖垮整表
        if (e.value is Map) {
          map[e.key] = Map<String, dynamic>.from(e.value as Map);
        }
      }
      return MediaTagsCache(map);
    } catch (e) {
      AppLog.warn('media_tags_service error', e);
      return MediaTagsCache({});
    }
  }

  /// 同名 .lrc 状态签名：两个候选名（换扩展名/追加扩展名）
  /// 的存在性+大小+mtime。异步 stat，不卡界面。
  static Future<String> lrcSignature(String path) async {
    final dot = path.lastIndexOf('.');
    final slash = path.lastIndexOf('/');
    final stem = dot > slash ? path.substring(0, dot) : path;
    final parts = <String>[];
    for (final candidate in ['$stem.lrc', '$path.lrc']) {
      try {
        final st = await File(candidate).stat();
        if (st.type == FileSystemEntityType.notFound) {
          parts.add('0');
        } else {
          parts.add('1:${st.size}:${st.modified.millisecondsSinceEpoch}');
        }
      } catch (_) {
        parts.add('?');
      }
    }
    return parts.join('|');
  }

  /// 命中返回 {'hasCover':bool,'hasLyrics':bool}，未命中返回 null。
  /// mtime<=0 或 lrcSig 缺失视为未知，不命中（M27）。
  Map<String, bool>? get(
    String path,
    int size, {
    int mtime = 0,
    String? lrcSig,
  }) {
    if (size <= 0 || mtime <= 0 || lrcSig == null) return null;
    final e = _map[path];
    if (e == null) return null;
    if (e['size'] != size || e['mtime'] != mtime || e['lrcSig'] != lrcSig) {
      return null;
    }
    // 缓存条目缺字段同样算未知不命中（#19）。
    return MediaTagsService.parseTagsResult(e);
  }

  Future<void> put(
    String path,
    int size,
    bool hasCover,
    bool hasLyrics, {
    int mtime = 0,
    String? lrcSig,
    int? generation,
  }) async {
    putMemory(
      path,
      size,
      hasCover,
      hasLyrics,
      mtime: mtime,
      lrcSig: lrcSig,
      generation: generation,
    );
    await _save();
  }

  /// 只写内存不落盘，攒批后 [flush]。代次不符（期间已
  /// 失效）或键不完整时拒绝写入返回 false。
  bool putMemory(
    String path,
    int size,
    bool hasCover,
    bool hasLyrics, {
    int mtime = 0,
    String? lrcSig,
    int? generation,
  }) {
    if (generation != null && generation != _generation) return false;
    if (size <= 0 || mtime <= 0 || lrcSig == null) return false;
    _map[path] = {
      'size': size,
      'mtime': mtime,
      'lrcSig': lrcSig,
      'hasCover': hasCover,
      'hasLyrics': hasLyrics,
    };
    return true;
  }

  /// 失效一条并递增代次：旧代次在途检测结果不再写回。
  void invalidate(String path) {
    _map.remove(path);
    _generation++;
  }

  void removeMemory(String path) => invalidate(path);

  Future<void> flush() => _save();

  Future<void> _save() {
    // 写入串行：无在途写时直接启动，不链到已完成的旧
    // future（跨 zone 时回调可能永不触发）；有在途才排队。
    if (_writesPending == 0) {
      _writesPending++;
      _writeQueue = _doSave().whenComplete(() => _writesPending--);
      return _writeQueue!;
    }
    _writesPending++;
    _writeQueue = _writeQueue!
        .then((_) => _doSave())
        .whenComplete(() => _writesPending--);
    return _writeQueue!;
  }

  Future<void> _doSave() async {
    final trimmed = CacheService.trimMap(_map);
    if (trimmed.length != _map.length) {
      _map
        ..clear()
        ..addAll(trimmed);
    }
    try {
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(json.encode(_map), flush: true);
      await tmp.rename(f.path);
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

  // 负缓存/失败区分（M28）：原生 coverArt 对无封面、异常、
  // OOM、缩略图失败一律返回 null，Dart 侧无法区分 noCover
  // 与 error。口径：超时/平台异常/非字节返回 = error，不写
  // .none 负缓存、不记内存负结果，只记失败时间短时后重试；
  // 原生正常返回 null = noCover，写负缓存但 7 天过期，
  // 避免瞬时失败永久无图。
  static const negativeCacheTtl = Duration(days: 7);
  static const coverFailRetryDelay = Duration(seconds: 60);
  static final _negativeAt = <String, DateTime>{};
  static final _failAt = <String, DateTime>{};
  // per-path 代次（M27）：失效后旧在途结果不写回缓存
  static final _pathGenerations = <String, int>{};

  static bool isNegativeExpired(DateTime modified, DateTime now) =>
      now.difference(modified) >= negativeCacheTtl;

  static bool shouldRetryCoverFail(DateTime? lastFailAt, DateTime now) =>
      lastFailAt == null || now.difference(lastFailAt) >= coverFailRetryDelay;

  /// 失效某路径全部档位封面（外部编辑后调用）。
  static void invalidatePath(String path) {
    _pathGenerations[path] = (_pathGenerations[path] ?? 0) + 1;
    final prefix = '$path|';
    for (final key in _cache.keys.where((k) => k.startsWith(prefix)).toList()) {
      final removed = _cache.remove(key);
      _cacheBytes -= removed?.length ?? 0;
      _negativeAt.remove(key);
      _failAt.remove(key);
    }
    _inflight.removeWhere((k, _) => k.startsWith(prefix));
  }

  /// 测试观测：历史最大并发。
  static var debugMaxConcurrent = 0;

  /// 测试注入磁盘缓存目录；生产为 null 走 cache/cover_thumbs。
  static Directory? debugDiskDir;

  /// 已解析的磁盘缓存目录：同步命中（peekSync）靠它首帧出图。
  static Directory? _resolvedDir;

  static void debugReset() {
    _cache.clear();
    _inflight.clear();
    _negativeAt.clear();
    _failAt.clear();
    _pathGenerations.clear();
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
      if (await none.exists()) {
        final modified = await none.lastModified();
        if (!isNegativeExpired(modified, DateTime.now())) {
          return (null, true);
        }
        await none.delete().catchError((_) => none);
        return (null, false);
      }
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

  /// 清除全部磁盘缩略图与内存缓存（数据概览用）。
  /// 只删缩略图目录内的普通文件，不跟随符号链接；
  /// 目录本身是链接时拒绝。返回释放字节数。
  static Future<int> clearDiskCache({Directory? dirOverride}) async {
    _cache.clear();
    _negativeAt.clear();
    _failAt.clear();
    _cacheBytes = 0;
    final dir = dirOverride ?? await _diskDir();
    if (dir == null) return 0;
    var freed = 0;
    Object? failure;
    try {
      if (!await dir.exists()) return 0;
      final type = await FileSystemEntity.type(dir.path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw StateError('cover thumb dir is a link, refused');
      }
      await for (final e in dir.list(followLinks: false)) {
        if (e is File) {
          try {
            final len = await e.length();
            await e.delete();
            freed += len;
          } catch (err) {
            failure ??= err;
          }
        }
      }
    } catch (e) {
      AppLog.warn('cover thumb clear failed', e);
      failure ??= e;
    }
    // 清缓存失败不吞（#35）：已释放的照实计，失败抛给调用方。
    if (failure != null) throw failure;
    return freed;
  }

  static void _remember(String key, Uint8List? bytes) {
    final old = _cache.remove(key);
    if (old != null) _cacheBytes -= old.length;
    _cache[key] = bytes;
    if (bytes == null) {
      _negativeAt[key] = DateTime.now();
    } else {
      _negativeAt.remove(key);
      _failAt.remove(key);
    }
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
      if (hit == null) {
        final at = _negativeAt[key];
        if (at != null && isNegativeExpired(at, DateTime.now())) {
          _negativeAt.remove(key);
          return (false, null);
        }
      }
      _cache[key] = hit; // LRU 触碰
      return (true, hit);
    }
    if (!shouldRetryCoverFail(_failAt[key], DateTime.now())) {
      return (true, null);
    }
    final dir = debugDiskDir ?? _resolvedDir;
    if (dir == null) return (false, null);
    try {
      final name = _diskName(key);
      final none = File('${dir.path}/$name.none');
      if (none.existsSync()) {
        if (!isNegativeExpired(none.lastModifiedSync(), DateTime.now())) {
          _remember(key, null);
          return (true, null);
        }
        try {
          none.deleteSync();
        } catch (_) {}
        return (false, null);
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
    String pathKey,
    Future<Uint8List?> Function(int bucket) fetchNative,
    int bucket, {
    bool lowPriority = false,
  }) {
    if (_cache.containsKey(key)) {
      final hit = _cache[key];
      if (hit != null ||
          !isNegativeExpired(
            _negativeAt[key] ?? DateTime.now(),
            DateTime.now(),
          )) {
        _cache.remove(key);
        _cache[key] = hit;
        return Future.value(hit);
      }
      _cache.remove(key);
      _negativeAt.remove(key);
    }
    if (!shouldRetryCoverFail(_failAt[key], DateTime.now())) {
      return Future.value(null);
    }
    final generation = _pathGenerations[pathKey] ?? 0;
    late final Future<Uint8List?> future;
    future = _inflight.putIfAbsent(key, () async {
      Uint8List? bytes;
      var isError = false;
      try {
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
          // 代次已变（期间失效）：结果照常返回但不写回
          if ((_pathGenerations[pathKey] ?? 0) == generation) {
            await _diskWrite(key, bytes);
          }
        }
      } catch (e) {
        // error（超时/平台异常/非字节）：不写负缓存（M28）
        isError = true;
        AppLog.warn('cover art load failed', e);
      }
      if ((_pathGenerations[pathKey] ?? 0) == generation) {
        if (isError) {
          _failAt[key] = DateTime.now();
        } else {
          _remember(key, bytes);
        }
      }
      if (identical(_inflight[key], future)) _inflight.remove(key);
      return isError ? null : bytes;
    });
    return future;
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
      path,
      (b) async {
        final r = await ScanChannel.channel
            .invokeMethod('coverArt', {'id': id, 'path': path, 'maxSize': b})
            .timeout(const Duration(seconds: 15));
        if (r == null) return null;
        if (r is Uint8List && r.isNotEmpty) return r;
        throw const FormatException('coverArt returned non-bytes');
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
    return _load('trash|$cacheKey|$bucket', 'trash|$cacheKey', (b) async {
      final r = await ScanChannel.channel
          .invokeMethod('trashCoverArt', {...source, 'maxSize': b})
          .timeout(const Duration(seconds: 15));
      if (r == null) return null;
      if (r is Uint8List && r.isNotEmpty) return r;
      throw const FormatException('trashCoverArt returned non-bytes');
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
