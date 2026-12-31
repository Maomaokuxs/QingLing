import 'dart:convert';

import '../../models/song_file.dart';

/// 在线音源统一模型：内部只认这一套，对外兼容 MusicFree 插件
/// 协议（适配层把插件返回的媒体项映射到这里）。插件的扩展
/// 字段整项保存在 [OnlineSong.raw]，后续调用原样传回插件，
/// 统一模型只抽界面与播放需要的字段，不丢插件私有数据。

/// 音源插件类型：MusicFree 是曲库型（搜索/推荐/歌单/解析
/// 全套），落雪（LX）源只负责播放解析（musicUrl），
/// 没有曲库能力。旧索引没有 kind 字段，一律按 MusicFree 读。
enum SourceKind { musicfree, lx }

extension SourceKindLabel on SourceKind {
  String get label => switch (this) {
    SourceKind.musicfree => 'MusicFree',
    SourceKind.lx => '落雪源',
  };
}

/// 音源能力：插件实际实现了哪些方法，界面按能力显隐入口
/// （没实现推荐歌单的音源，首页就不出推荐区）。
enum SourceCapability {
  search,
  mediaSource,
  lyric,
  musicSheet,
  importSheet,
  importItem,
  topLists,
  recommendSheets,
  albumInfo,
  artistWorks,
  musicInfo,
}

/// 插件方法名 → 能力，探针读插件导出对象时用。
const musicFreeMethodCapabilities = <String, SourceCapability>{
  'search': SourceCapability.search,
  'getMediaSource': SourceCapability.mediaSource,
  'getLyric': SourceCapability.lyric,
  'getMusicSheetInfo': SourceCapability.musicSheet,
  'importMusicSheet': SourceCapability.importSheet,
  'importMusicItem': SourceCapability.importItem,
  'getTopLists': SourceCapability.topLists,
  'getRecommendSheetsByTag': SourceCapability.recommendSheets,
  'getAlbumInfo': SourceCapability.albumInfo,
  'getArtistWorks': SourceCapability.artistWorks,
  'getMusicInfo': SourceCapability.musicInfo,
};

/// 插件声明的用户变量（MusicFree userVariables）：导入后在
/// 音源管理里可填，运行时经 env.getUserVariables() 给插件。
class SourceUserVariable {
  const SourceUserVariable({required this.key, this.name = '', this.hint = ''});
  final String key;
  final String name;
  final String hint;

  Map<String, dynamic> toJson() => {'key': key, 'name': name, 'hint': hint};

  factory SourceUserVariable.fromJson(Map<String, dynamic> j) =>
      SourceUserVariable(
        key: j['key'] is String ? j['key'] as String : '',
        name: j['name'] is String ? j['name'] as String : '',
        hint: j['hint'] is String ? j['hint'] as String : '',
      );
}

/// 一个已导入音源的元数据（插件文件本体另存 plugins/ 目录）。
class OnlineSourceMeta {
  const OnlineSourceMeta({
    required this.id,
    required this.platform,
    this.kind = SourceKind.musicfree,
    this.version = '',
    this.author = '',
    this.description = '',
    this.srcUrl = '',
    this.fileName = '',
    this.enabled = true,
    this.capabilities = const {},
    this.userVariables = const [],
    this.userVariableValues = const {},
    this.lxSources = const {},
  });

  /// 本地存储 id（导入时生成，与插件 platform 无关，
  /// 同平台多个插件靠它区分；在线歌 path 里嵌的就是它）。
  final String id;

  /// 插件 platform（必填），界面显示的音源名。
  /// 落雪源没有 platform 概念，这里放脚本头注释的 @name。
  final String platform;

  /// 插件类型（曲库型 / 落雪解析型）。
  final SourceKind kind;
  final String version;
  final String author;
  final String description;
  final String srcUrl;

  /// plugins/ 目录里的文件名。
  final String fileName;
  final bool enabled;
  final Set<SourceCapability> capabilities;
  final List<SourceUserVariable> userVariables;
  final Map<String, String> userVariableValues;

  /// 落雪源声明的平台与音质：平台 key（kw/kg/tx/wy/mg/local）
  /// → qualitys 列表（如 ['128k', '320k', 'flac']）。
  /// 只收声明了 musicUrl 的平台；MusicFree 插件恒为空。
  final Map<String, List<String>> lxSources;

  bool has(SourceCapability c) => capabilities.contains(c);

  bool get isLx => kind == SourceKind.lx;

  /// 曲库型插件（能搜索/推荐/歌单）：在线首页只认这类。
  bool get isLibrary => kind == SourceKind.musicfree;

  OnlineSourceMeta copyWith({
    bool? enabled,
    Map<String, String>? userVariableValues,
  }) => OnlineSourceMeta(
    id: id,
    platform: platform,
    kind: kind,
    version: version,
    author: author,
    description: description,
    srcUrl: srcUrl,
    fileName: fileName,
    enabled: enabled ?? this.enabled,
    capabilities: capabilities,
    userVariables: userVariables,
    userVariableValues: userVariableValues ?? this.userVariableValues,
    lxSources: lxSources,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'platform': platform,
    'kind': kind.name,
    'version': version,
    'author': author,
    'description': description,
    'srcUrl': srcUrl,
    'fileName': fileName,
    'enabled': enabled,
    'capabilities': [for (final c in capabilities) c.name],
    'userVariables': [for (final v in userVariables) v.toJson()],
    'userVariableValues': userVariableValues,
    'lxSources': lxSources,
  };

  factory OnlineSourceMeta.fromJson(Map<String, dynamic> j) {
    String str(String k) => j[k] is String ? j[k] as String : '';
    final caps = <SourceCapability>{};
    if (j['capabilities'] is List) {
      for (final name in j['capabilities'] as List) {
        for (final c in SourceCapability.values) {
          if (c.name == name) caps.add(c);
        }
      }
    }
    return OnlineSourceMeta(
      id: str('id'),
      platform: str('platform'),
      // 旧索引无 kind：默认 MusicFree，向后兼容。
      kind: j['kind'] == SourceKind.lx.name
          ? SourceKind.lx
          : SourceKind.musicfree,
      version: str('version'),
      author: str('author'),
      description: str('description'),
      srcUrl: str('srcUrl'),
      fileName: str('fileName'),
      enabled: j['enabled'] != false,
      capabilities: caps,
      userVariables: [
        if (j['userVariables'] is List)
          for (final v in j['userVariables'] as List)
            if (v is Map)
              SourceUserVariable.fromJson(Map<String, dynamic>.from(v)),
      ],
      userVariableValues: {
        if (j['userVariableValues'] is Map)
          for (final e in (j['userVariableValues'] as Map).entries)
            if (e.value is String) '${e.key}': e.value as String,
      },
      lxSources: {
        if (j['lxSources'] is Map)
          for (final e in (j['lxSources'] as Map).entries)
            if (e.value is List)
              '${e.key}': [
                for (final q in e.value as List)
                  if (q is String) q,
              ],
      },
    );
  }

  /// 从落雪脚本头注释 + inited 声明（已白名单过滤）建元数据。
  /// platform 显示名用脚本 @name；能力只有播放解析。
  factory OnlineSourceMeta.fromLx({
    required String id,
    required String fileName,
    required String name,
    String version = '',
    String author = '',
    String description = '',
    String homepage = '',
    required Map<String, List<String>> lxSources,
  }) => OnlineSourceMeta(
    id: id,
    platform: name,
    kind: SourceKind.lx,
    version: version,
    author: author,
    description: description,
    srcUrl: homepage,
    fileName: fileName,
    capabilities: const {SourceCapability.mediaSource},
    lxSources: lxSources,
  );

  /// 从插件探针结果（JS 侧挑出的导出字段）建元数据。
  /// platform 缺失视为不是 MusicFree 插件，抛 [FormatException]。
  factory OnlineSourceMeta.fromProbe({
    required String id,
    required String fileName,
    required Map<String, dynamic> probe,
  }) {
    final platform = probe['platform'];
    if (platform is! String || platform.trim().isEmpty) {
      throw const FormatException('插件缺少 platform，不是 MusicFree 音源');
    }
    String str(String k) => probe[k] is String ? probe[k] as String : '';
    final caps = <SourceCapability>{};
    if (probe['methods'] is List) {
      for (final m in probe['methods'] as List) {
        final cap = musicFreeMethodCapabilities[m];
        if (cap != null) caps.add(cap);
      }
    }
    return OnlineSourceMeta(
      id: id,
      platform: platform.trim(),
      version: str('version'),
      author: str('author'),
      description: str('description'),
      srcUrl: str('srcUrl'),
      fileName: fileName,
      capabilities: caps,
      userVariables: [
        if (probe['userVariables'] is List)
          for (final v in probe['userVariables'] as List)
            if (v is Map && v['key'] is String)
              SourceUserVariable(
                key: v['key'] as String,
                name: v['name'] is String ? v['name'] as String : '',
                hint: v['hint'] is String ? v['hint'] as String : '',
              ),
      ],
    );
  }
}

/// 在线歌曲（统一模型）。[raw] 是插件媒体项整项，
/// 播放/歌词调用时原样传回。
class OnlineSong {
  const OnlineSong({
    required this.sourceId,
    required this.sourceName,
    required this.onlineId,
    required this.title,
    this.artist = '',
    this.album = '',
    this.artworkUrl,
    this.durationMs = 0,
    this.raw = const {},
  });

  final String sourceId;
  final String sourceName;
  final String onlineId;
  final String title;
  final String artist;
  final String album;
  final String? artworkUrl;
  final int durationMs;
  final Map<String, dynamic> raw;

  String get path => SongFile.onlinePath(sourceId, onlineId);

  /// 转成队列/歌单/收藏共用的 [SongFile]（在线形态）。
  SongFile toSongFile() => SongFile(
    id: 0,
    path: path,
    displayName: title,
    title: title,
    artist: artist,
    album: album,
    durationMs: durationMs,
    sizeBytes: 0,
    extension: '',
    sourceId: sourceId,
    sourceName: sourceName,
    onlineId: onlineId,
    artworkUrl: artworkUrl,
    rawJson: jsonEncode(raw),
  );

  /// 插件媒体项 → 统一模型。id 必填（协议要求），缺 id 的
  /// 条目返回 null 由调用方跳过，不因一条坏数据整页失败。
  /// duration 协议里是秒（部分插件给毫秒量级时按毫秒识别）。
  static OnlineSong? fromRaw(
    Map<String, dynamic> raw, {
    required String sourceId,
    required String sourceName,
  }) {
    final id = raw['id'];
    if (id == null || '$id'.isEmpty) return null;
    // 插件返回只当数据：字段类型校验 + 长度截断，
    // artwork 只认 http/https，异常值一律丢弃。
    String str(String k) {
      final v = raw[k];
      if (v is! String) return '';
      final t = v.trim();
      return t.runes.length > 500 ? String.fromCharCodes(t.runes.take(500)) : t;
    }

    final title = str('title');
    var durationMs = 0;
    final duration = raw['duration'];
    if (duration is num && duration > 0) {
      // 协议口径秒；超过 2 小时的秒数不合常理，按毫秒读。
      durationMs = duration > 7200
          ? duration.round()
          : (duration * 1000).round();
    }
    var artwork = str('artwork');
    if (!artwork.startsWith('http://') && !artwork.startsWith('https://')) {
      artwork = '';
    }
    return OnlineSong(
      sourceId: sourceId,
      sourceName: sourceName,
      onlineId: '$id',
      title: title.isEmpty ? '未知歌曲' : title,
      artist: str('artist'),
      album: str('album'),
      artworkUrl: artwork.isEmpty ? null : artwork,
      durationMs: durationMs,
      raw: raw,
    );
  }

  /// 从已入队/入歌单的在线 [SongFile] 还原（raw 快照在 rawJson）。
  static OnlineSong? fromSongFile(SongFile s) {
    if (!s.isOnline) return null;
    Map<String, dynamic> raw = const {};
    if (s.rawJson != null && s.rawJson!.isNotEmpty) {
      try {
        final decoded = jsonDecode(s.rawJson!);
        if (decoded is Map) raw = Map<String, dynamic>.from(decoded);
      } catch (_) {
        raw = const {};
      }
    }
    if (raw.isEmpty) {
      raw = {
        'id': s.onlineId,
        'title': s.title,
        'artist': s.artist,
        'album': s.album,
        if (s.artworkUrl != null) 'artwork': s.artworkUrl,
        'platform': s.sourceName,
      };
    }
    return OnlineSong(
      sourceId: s.sourceId!,
      sourceName: s.sourceName ?? '',
      onlineId: s.onlineId ?? '',
      title: s.title,
      artist: s.artist,
      album: s.album,
      artworkUrl: s.artworkUrl,
      durationMs: s.durationMs,
      raw: raw,
    );
  }
}

/// 在线歌单（推荐歌单/搜索歌单/排行榜条目共用）。
class OnlinePlaylist {
  const OnlinePlaylist({
    required this.sourceId,
    required this.sourceName,
    required this.onlineId,
    required this.title,
    this.artworkUrl,
    this.description = '',
    this.playCount,
    this.songCount,
    this.raw = const {},
  });

  final String sourceId;
  final String sourceName;
  final String onlineId;
  final String title;
  final String? artworkUrl;
  final String description;

  /// 播放量（插件 playCount，可能是数字或带万/亿的字符串）。
  final num? playCount;
  final int? songCount;
  final Map<String, dynamic> raw;

  static OnlinePlaylist? fromRaw(
    Map<String, dynamic> raw, {
    required String sourceId,
    required String sourceName,
  }) {
    final id = raw['id'];
    if (id == null || '$id'.isEmpty) return null;
    String str(String k) {
      final v = raw[k];
      if (v is! String) return '';
      final t = v.trim();
      return t.runes.length > 500 ? String.fromCharCodes(t.runes.take(500)) : t;
    }

    var artwork = str('artwork').isNotEmpty ? str('artwork') : str('coverImg');
    if (!artwork.startsWith('http://') && !artwork.startsWith('https://')) {
      artwork = '';
    }
    num? playCount;
    final pc = raw['playCount'];
    if (pc is num) {
      playCount = pc;
    } else if (pc is String) {
      playCount = parsePlayCount(pc);
    }
    int? songCount;
    for (final k in ['worksNum', 'songCount', 'trackCount', 'musicCount']) {
      if (raw[k] is num) {
        songCount = (raw[k] as num).toInt();
        break;
      }
    }
    final title = str('title').isNotEmpty ? str('title') : str('name');
    return OnlinePlaylist(
      sourceId: sourceId,
      sourceName: sourceName,
      onlineId: '$id',
      title: title.isEmpty ? '未命名歌单' : title,
      artworkUrl: artwork.isEmpty ? null : artwork,
      description: str('description'),
      playCount: playCount,
      songCount: songCount,
      raw: raw,
    );
  }
}

/// 在线歌手（浏览/搜索共用）。
class OnlineArtist {
  const OnlineArtist({
    required this.sourceId,
    required this.sourceName,
    required this.onlineId,
    required this.name,
    this.artworkUrl,
    this.songCount,
  });
  final String sourceId;
  final String sourceName;
  final String onlineId;
  final String name;
  final String? artworkUrl;
  final int? songCount;
}

/// 排行榜分组（getTopLists 的一组，如「官方榜」下多个榜单）。
class OnlineTopListGroup {
  const OnlineTopListGroup({this.title = '', required this.lists});
  final String title;
  final List<OnlinePlaylist> lists;
}

/// 播放量文本解析：「1.2亿」「345万」「12,345」→ 数值；
/// 解析不了返回 null（界面不显示播放量）。
num? parsePlayCount(String raw) {
  var s = raw.trim().replaceAll(',', '').replaceAll(' ', '');
  if (s.isEmpty) return null;
  var factor = 1.0;
  if (s.endsWith('亿')) {
    factor = 100000000;
    s = s.substring(0, s.length - 1);
  } else if (s.endsWith('万')) {
    factor = 10000;
    s = s.substring(0, s.length - 1);
  }
  final v = double.tryParse(s);
  return v == null ? null : v * factor;
}

/// 播放量显示：≥1亿用亿、≥1万用万，保留一位小数去尾零。
String formatPlayCount(num count) {
  String trim(double v) {
    final s = v.toStringAsFixed(1);
    return s.endsWith('.0') ? s.substring(0, s.length - 2) : s;
  }

  if (count >= 100000000) return '${trim(count / 100000000)}亿';
  if (count >= 10000) return '${trim(count / 10000)}万';
  return '${count.round()}';
}

/// 分页结果（搜索/歌单详情/排行榜详情共用形状）。
class OnlinePage<T> {
  const OnlinePage({required this.items, required this.isEnd});
  final List<T> items;
  final bool isEnd;
}

/// 在线调用失败（插件抛错/超时/不支持）：message 给界面直显，
/// 不带插件堆栈与请求细节。
class OnlineException implements Exception {
  const OnlineException(this.message);
  final String message;
  @override
  String toString() => message;
}
