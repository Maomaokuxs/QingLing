import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../models/song_file.dart';
import '../app_log.dart';
import '../cache_service.dart';
import 'link_platform.dart';
import 'lx_runtime.dart';
import 'lx_source.dart';
import 'musicfree_runtime.dart';
import 'online_models.dart';
import 'plugin_store.dart';

/// 在线音源门面：界面与播放层只跟这里打交道，统一模型进出；
/// MusicFree 协议细节（方法名、参数形状、结果映射）收在
/// 这一层与运行时里。没导入音源时 [hasAnySource] 为假，
/// 全应用无在线入口（边栏据此显隐）。
class OnlineService {
  OnlineService._();

  static final PluginStore _store = PluginStore.instance;
  static final MusicFreeRuntimePool _pool = MusicFreeRuntimePool();
  static final LxRuntimePool _lxPool = LxRuntimePool();

  static ValueNotifier<List<OnlineSourceMeta>> get sourcesNotifier =>
      _store.sources;
  static List<OnlineSourceMeta> get sources => _store.sources.value;
  static List<OnlineSourceMeta> get enabledSources => _store.enabled;

  /// 已启用的曲库型插件（MusicFree）：在线首页只认这类。
  static List<OnlineSourceMeta> get enabledLibrarySources =>
      librarySourcesOf(sources);

  /// 已启用的落雪源：只负责播放解析，优先于曲库插件自身解析。
  static List<OnlineSourceMeta> get enabledLxSources => lxSourcesOf(sources);

  static bool get hasAnySource => _store.hasAny;
  static bool get hasLibrarySource => enabledLibrarySources.isNotEmpty;

  /// 已解析播放 URL 缓存有效期：插件给的直链多有时效，
  /// 超过就重新解析，不拿过期链接喂引擎。
  static const mediaUrlTtl = Duration(minutes: 20);

  static Future<void> load() => _store.load();

  /// 导入音源插件文件：自动识别 MusicFree / 落雪源，
  /// 探针验证后落盘进索引。失败抛 [OnlineException]，
  /// 不留半成品。本体不内置、不推荐任何具体音源。
  static Future<OnlineSourceMeta> importPluginFile(String path) async {
    final file = File(path);
    if (!await file.exists()) {
      throw const OnlineException('插件文件不存在');
    }
    final code = await file.readAsString();
    if (code.trim().isEmpty) throw const OnlineException('插件文件是空的');
    if (code.length > 8 * 1024 * 1024) {
      throw const OnlineException('插件文件过大，不像音源插件');
    }
    final kind = detectSourceKind(code);
    if (kind == null) {
      throw const OnlineException('无法识别的音源插件：既不是 MusicFree 插件，也不是落雪源脚本');
    }
    final id = 'src_${DateTime.now().microsecondsSinceEpoch}';
    final OnlineSourceMeta meta;
    if (kind == SourceKind.lx) {
      final header = parseLxHeader(code);
      if (header.name.isEmpty) {
        throw const OnlineException('落雪源缺少头注释 @name，无法导入');
      }
      final inited = await LxRuntime.probe(code, header);
      final lxSources = filterLxInitedSources(inited);
      if (lxSources.isEmpty) {
        throw const OnlineException(
          '落雪源没有声明可用的平台（需要 kw/kg/tx/wy/mg/local 之一的 musicUrl）',
        );
      }
      meta = OnlineSourceMeta.fromLx(
        id: id,
        fileName: '$id.js',
        name: header.name,
        version: header.version,
        author: header.author,
        description: header.description,
        homepage: header.homepage,
        lxSources: lxSources,
      );
    } else {
      final probe = await MusicFreeRuntime.probe(code);
      meta = OnlineSourceMeta.fromProbe(
        id: id,
        fileName: '$id.js',
        probe: probe,
      );
    }
    final saved = await _store.save(meta, code);
    _pool.invalidate(saved.id);
    _lxPool.invalidate(saved.id);
    AppLog.info(
      'online source imported kind=${saved.kind.name} '
      'platform=${saved.platform} caps=${saved.capabilities.length}'
      '${saved.isLx ? ' lxPlatforms=${saved.lxSources.keys.join(',')}' : ''}',
    );
    return saved;
  }

  static Future<void> setEnabled(String id, bool enabled) async {
    await _store.setEnabled(id, enabled);
    if (!enabled) {
      _pool.invalidate(id);
      _lxPool.invalidate(id);
    }
  }

  static Future<void> deleteSource(String id) async {
    _pool.invalidate(id);
    _lxPool.invalidate(id);
    await _store.delete(id);
  }

  static Future<void> setUserVariableValues(
    String id,
    Map<String, String> values,
  ) async {
    await _store.setUserVariableValues(id, values);
    _pool.invalidate(id);
    _lxPool.invalidate(id);
  }

  static OnlineSourceMeta _metaOf(String sourceId) {
    final meta = _store.byId(sourceId);
    if (meta == null) throw const OnlineException('音源已被移除');
    if (!meta.enabled) throw OnlineException('音源「${meta.platform}」已停用');
    return meta;
  }

  static Future<Object?> _call(
    String sourceId,
    String method,
    List<Object?> args,
  ) async {
    final meta = _metaOf(sourceId);
    if (meta.isLx) {
      throw OnlineException('落雪源「${meta.platform}」只负责播放解析，没有曲库功能');
    }
    final runtime = await _pool.obtain(meta, () => _store.readCode(meta.id));
    return runtime.call(method, args);
  }

  static List<Map<String, dynamic>> _mapList(Object? raw) => [
    if (raw is List)
      for (final e in raw.take(2000))
        if (e is Map) Map<String, dynamic>.from(e),
  ];

  static List<OnlineSong> _songs(Object? raw, OnlineSourceMeta meta) => [
    for (final m in _mapList(raw))
      ?OnlineSong.fromRaw(m, sourceId: meta.id, sourceName: meta.platform),
  ];

  static List<OnlinePlaylist> _playlists(
    Object? raw,
    OnlineSourceMeta meta,
  ) => [
    for (final m in _mapList(raw))
      ?OnlinePlaylist.fromRaw(m, sourceId: meta.id, sourceName: meta.platform),
  ];

  /// 搜索歌曲（type 固定 music；歌单搜索走 [searchSheets]）。
  static Future<OnlinePage<OnlineSong>> searchSongs(
    String sourceId,
    String query, {
    int page = 1,
  }) async {
    final meta = _metaOf(sourceId);
    final raw = await _call(sourceId, 'search', [query, page, 'music']);
    if (raw is! Map) return const OnlinePage(items: [], isEnd: true);
    return OnlinePage(
      items: _songs(raw['data'], meta),
      isEnd: raw['isEnd'] == true,
    );
  }

  static Future<OnlinePage<OnlinePlaylist>> searchSheets(
    String sourceId,
    String query, {
    int page = 1,
  }) async {
    final meta = _metaOf(sourceId);
    final raw = await _call(sourceId, 'search', [query, page, 'sheet']);
    if (raw is! Map) return const OnlinePage(items: [], isEnd: true);
    return OnlinePage(
      items: _playlists(raw['data'], meta),
      isEnd: raw['isEnd'] == true,
    );
  }

  /// 推荐歌单（无标签取默认推荐；插件没实现返回空页）。
  static Future<OnlinePage<OnlinePlaylist>> recommendSheets(
    String sourceId, {
    int page = 1,
  }) async {
    final meta = _metaOf(sourceId);
    if (!meta.has(SourceCapability.recommendSheets)) {
      return const OnlinePage(items: [], isEnd: true);
    }
    Object? tag;
    try {
      final tags = await _call(sourceId, 'getRecommendSheetTags', []);
      if (tags is Map) {
        final pinned = tags['pinned'];
        final data = tags['data'];
        if (pinned is List && pinned.isNotEmpty) {
          tag = pinned.first;
        } else if (data is List && data.isNotEmpty) {
          final first = data.first;
          // 标签可能是分组 {title, data:[tag...]} 或直接 tag。
          if (first is Map &&
              first['data'] is List &&
              (first['data'] as List).isNotEmpty) {
            tag = (first['data'] as List).first;
          } else {
            tag = first;
          }
        }
      }
    } catch (_) {
      tag = null;
    }
    final raw = await _call(sourceId, 'getRecommendSheetsByTag', [tag, page]);
    if (raw is! Map) return const OnlinePage(items: [], isEnd: true);
    return OnlinePage(
      items: _playlists(raw['data'], meta),
      isEnd: raw['isEnd'] == true,
    );
  }

  /// 排行榜分组列表；插件没实现返回空。
  static Future<List<OnlineTopListGroup>> topLists(String sourceId) async {
    final meta = _metaOf(sourceId);
    if (!meta.has(SourceCapability.topLists)) return const [];
    final raw = await _call(sourceId, 'getTopLists', []);
    final groups = <OnlineTopListGroup>[];
    for (final group in _mapList(raw)) {
      final lists = _playlists(group['data'], meta);
      if (lists.isEmpty) continue;
      groups.add(
        OnlineTopListGroup(
          title: group['title'] is String ? group['title'] as String : '',
          lists: lists,
        ),
      );
    }
    return groups;
  }

  /// 歌单详情歌曲（推荐/搜索歌单下钻）。
  static Future<OnlinePage<OnlineSong>> sheetSongs(
    OnlinePlaylist sheet, {
    int page = 1,
  }) async {
    final meta = _metaOf(sheet.sourceId);
    final raw = await _call(sheet.sourceId, 'getMusicSheetInfo', [
      sheet.raw,
      page,
    ]);
    if (raw is! Map) return const OnlinePage(items: [], isEnd: true);
    return OnlinePage(
      items: _songs(raw['musicList'], meta),
      isEnd: raw['isEnd'] == true,
    );
  }

  /// 排行榜详情歌曲。
  static Future<OnlinePage<OnlineSong>> topListSongs(
    OnlinePlaylist topList, {
    int page = 1,
  }) async {
    final meta = _metaOf(topList.sourceId);
    final raw = await _call(topList.sourceId, 'getTopListDetail', [
      topList.raw,
      page,
    ]);
    if (raw is! Map) return const OnlinePage(items: [], isEnd: true);
    return OnlinePage(
      items: _songs(raw['musicList'], meta),
      isEnd: raw['isEnd'] == true,
    );
  }

  /// 解析播放直链：命中未过期缓存直接用，否则调插件
  /// getMediaSource 并回写缓存到歌曲对象（落盘随播放状态）。
  /// 音源被删/停用/解析失败抛 [OnlineException]，
  /// 播放层据此跳过该曲不崩。
  static Future<({String url, Map<String, String>? headers})> resolveMedia(
    SongFile song, {
    bool force = false,
  }) async {
    if (!song.isOnline) throw const OnlineException('不是在线歌曲');
    final cachedAt = song.onlineUrlAtMs;
    if (!force &&
        song.onlineUrl != null &&
        song.onlineUrl!.isNotEmpty &&
        DateTime.now().millisecondsSinceEpoch - cachedAt <
            mediaUrlTtl.inMilliseconds) {
      return (url: song.onlineUrl!, headers: song.onlineHeaders);
    }
    final online = OnlineSong.fromSongFile(song);
    if (online == null) throw const OnlineException('在线歌曲数据不完整');
    // 落雪源优先解析：按歌曲来源平台推断 lx 平台 key，
    // 逐个试已启用且声明了该平台的落雪源；全失败再回退
    // 曲库插件自身 getMediaSource。日志记解析走了哪条路，
    // 不记 URL 本身。
    final lxUrl = await _resolveViaLx(song, online);
    if (lxUrl != null) {
      song.onlineUrl = lxUrl;
      song.onlineHeaders = null;
      song.onlineUrlAtMs = DateTime.now().millisecondsSinceEpoch;
      return (url: lxUrl, headers: null);
    }
    final raw = await _call(song.sourceId!, 'getMediaSource', [
      online.raw,
      'standard',
    ]);
    if (raw is! Map ||
        raw['url'] is! String ||
        (raw['url'] as String).isEmpty) {
      throw OnlineException('音源「${song.sourceName ?? ''}」没有返回播放地址');
    }
    final url = raw['url'] as String;
    Map<String, String>? headers;
    if (raw['headers'] is Map) {
      headers = {
        for (final e in (raw['headers'] as Map).entries)
          if (e.value != null) '${e.key}': '${e.value}',
      };
      if (headers.isEmpty) headers = null;
    }
    AppLog.info('online resolve via musicfree source=${song.sourceName ?? ''}');
    song.onlineUrl = url;
    song.onlineHeaders = headers;
    song.onlineUrlAtMs = DateTime.now().millisecondsSinceEpoch;
    return (url: url, headers: headers);
  }

  /// 落雪解析：成功返回校验过的 http(s) URL，推断不出平台/
  /// 无匹配落雪源/全部失败返回 null（调用方回退曲库插件）。
  static Future<String?> _resolveViaLx(SongFile song, OnlineSong online) async {
    final lxPlatform = inferLxPlatform(
      sourceName: song.sourceName ?? online.sourceName,
      raw: online.raw,
    );
    if (lxPlatform == null) return null;
    final candidates = enabledLxSources
        .where((s) => s.lxSources.containsKey(lxPlatform))
        .toList();
    if (candidates.isEmpty) return null;
    final musicInfo = buildLxMusicInfo(
      lxPlatform: lxPlatform,
      onlineId: online.onlineId,
      title: online.title,
      artist: online.artist,
      album: online.album,
      artworkUrl: online.artworkUrl,
      durationMs: online.durationMs,
      raw: online.raw,
    );
    for (final meta in candidates) {
      final quality = pickLxQuality(meta.lxSources[lxPlatform] ?? const []);
      try {
        final runtime = await _lxPool.obtain(
          meta,
          () => _store.readCode(meta.id),
        );
        final result = await runtime.callMusicUrl(
          source: lxPlatform,
          quality: quality,
          musicInfo: musicInfo,
        );
        // 协议返回 URL 字符串；少数脚本包一层 {url}，一并认，
        // 但最终都过同一道 http(s)/长度校验。
        final url = validateLxMusicUrl(result is Map ? result['url'] : result);
        if (url == null) {
          AppLog.warn(
            'online resolve lx invalid url source=${meta.platform} '
            'lxPlatform=$lxPlatform',
          );
          continue;
        }
        AppLog.info(
          'online resolve via lx source=${meta.platform} '
          'lxPlatform=$lxPlatform quality=$quality',
        );
        return url;
      } catch (e) {
        AppLog.warn(
          'online resolve lx failed source=${meta.platform} '
          'lxPlatform=$lxPlatform',
          e,
        );
      }
    }
    return null;
  }

  /// 在线歌词：插件 getLyric 的 rawLrc + translation，
  /// 交现有歌词解析渲染（逐字/译文成组同本地）。
  /// 没实现或无歌词返回空串，不抛错打断播放页。
  static Future<({String rawLrc, String translation})> lyricOf(
    SongFile song,
  ) async {
    const empty = (rawLrc: '', translation: '');
    if (!song.isOnline) return empty;
    final meta = _store.byId(song.sourceId!);
    if (meta == null || !meta.enabled || !meta.has(SourceCapability.lyric)) {
      return empty;
    }
    final online = OnlineSong.fromSongFile(song);
    if (online == null) return empty;
    try {
      final raw = await _call(song.sourceId!, 'getLyric', [online.raw]);
      if (raw is! Map) return empty;
      return (
        rawLrc: raw['rawLrc'] is String ? raw['rawLrc'] as String : '',
        translation: raw['translation'] is String
            ? raw['translation'] as String
            : '',
      );
    } catch (e) {
      AppLog.warn('online lyric failed', e);
      return empty;
    }
  }

  /// 链接导入歌单：识别链接平台 → 交用户已导入的对应插件
  /// importMusicSheet 解析；无对应插件时逐个试已启用且支持
  /// 导入的插件，全失败才报错。本体不提供任何音源。
  static Future<({LinkPlatform platform, List<OnlineSong> songs})>
  importSheetByLink(String text) async {
    final detected = detectLinkPlatform(text);
    if (detected == null) {
      throw const OnlineException('没识别出歌单链接，请粘贴完整的歌单分享链接');
    }
    final candidates = enabledLibrarySources
        .where((s) => s.has(SourceCapability.importSheet))
        .toList();
    if (candidates.isEmpty) {
      if (enabledLxSources.isNotEmpty) {
        throw const OnlineException(
          '落雪源只负责播放解析，不能解析歌单链接；'
          '请再导入支持歌单导入的曲库型音源插件',
        );
      }
      throw const OnlineException('还没有可解析歌单链接的音源插件，请先在设置里导入音源插件');
    }
    final matched = candidates
        .where((s) => detected.platform.matchesPluginName(s.platform))
        .toList();
    final ordered = matched.isNotEmpty ? matched : candidates;
    OnlineException? lastError;
    for (final meta in ordered) {
      try {
        final raw = await _call(meta.id, 'importMusicSheet', [detected.url]);
        final songs = _songs(raw, meta);
        if (songs.isNotEmpty) {
          return (platform: detected.platform, songs: songs);
        }
        lastError = OnlineException('音源「${meta.platform}」没有解析出歌曲');
      } on OnlineException catch (e) {
        lastError = e;
      }
    }
    if (matched.isEmpty) {
      throw const OnlineException('已导入的音源插件解析不了这个链接，请确认插件与链接匹配');
    }
    throw lastError ?? const OnlineException('歌单链接解析失败');
  }

  /// 链接导入预览的本地对齐：歌名+歌手（规范化后）对上曲库
  /// 就标本地已有并换成本地文件，其余保持在线歌。
  /// 返回与 [songs] 等长的列表，元素为对上的本地歌或 null。
  static List<SongFile?> matchLocal(
    List<OnlineSong> songs,
    List<SongFile> library,
  ) {
    String keyOf(String title, String artist) =>
        '${_normalize(title)}|${_normalize(artist)}';
    final byKey = <String, SongFile>{};
    for (final s in library) {
      if (s.isOnline) continue;
      byKey.putIfAbsent(
        keyOf(s.title.isEmpty ? s.displayName : s.title, s.artist),
        () => s,
      );
    }
    return [for (final song in songs) byKey[keyOf(song.title, song.artist)]];
  }

  static String _normalize(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r'[\s\-_·・,，。:：;；!！?？\(\)（）\[\]]'), '')
      .trim();

  // ---- 在线封面下载缓存（列表/播放页/通知栏共用） ----
  static final _coverCache = <String, Uint8List?>{};
  static final _coverInflight = <String, Future<Uint8List?>>{};

  /// 同步读封面缓存：命中（含确认无图）返回 (true, bytes)，
  /// 未下载过返回 (false, null)，首帧不闪占位口径同本地封面。
  static (bool, Uint8List?) peekCoverSync(String? artworkUrl) {
    if (artworkUrl == null || artworkUrl.isEmpty) return (true, null);
    if (_coverCache.containsKey(artworkUrl)) {
      return (true, _coverCache[artworkUrl]);
    }
    return (false, null);
  }

  static Future<Uint8List?> coverBytes(String? artworkUrl) {
    if (artworkUrl == null || artworkUrl.isEmpty) {
      return Future.value(null);
    }
    if (_coverCache.containsKey(artworkUrl)) {
      return Future.value(_coverCache[artworkUrl]);
    }
    return _coverInflight.putIfAbsent(artworkUrl, () async {
      Uint8List? bytes;
      try {
        bytes = await _downloadCover(artworkUrl);
      } catch (e) {
        AppLog.warn('online cover failed', e);
      }
      if (_coverCache.length >= 300) _coverCache.remove(_coverCache.keys.first);
      _coverCache[artworkUrl] = bytes;
      _coverInflight.remove(artworkUrl);
      return bytes;
    });
  }

  static Future<Uint8List?> _downloadCover(String url) async {
    final dir = await CacheService.cacheDir();
    final coverDir = Directory('${dir.path}/online_cover');
    if (!await coverDir.exists()) await coverDir.create(recursive: true);
    final name = sha1.convert(utf8.encode(url)).toString();
    final file = File('${coverDir.path}/$name.img');
    if (await file.exists()) {
      final bytes = await file.readAsBytes();
      if (bytes.isNotEmpty) return bytes;
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set(
        'User-Agent',
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
      );
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return null;
      }
      final chunks = <int>[];
      await for (final chunk in response) {
        chunks.addAll(chunk);
        if (chunks.length > 4 * 1024 * 1024) break;
      }
      if (chunks.isEmpty) return null;
      final bytes = Uint8List.fromList(chunks);
      await file.writeAsBytes(bytes, flush: true);
      return bytes;
    } finally {
      client.close(force: true);
    }
  }
}
