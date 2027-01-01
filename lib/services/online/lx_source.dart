import 'online_models.dart';
import 'plugin_host.dart';

/// 落雪（LX）自定义源的纯逻辑：脚本头注释解析、插件类型
/// 识别、inited 声明白名单过滤、平台推断、musicInfo 组装、
/// 音质选择与返回 URL 校验。全部无副作用，可单测；
/// 真正执行脚本在 lx_runtime.dart。
///
/// 接口-only 口径不变：这里只有协议适配，不内置、不推荐
/// 任何具体音源。

/// 落雪协议认的平台 key（官方 inited sources 的键）。
const lxPlatformKeys = {'kw', 'kg', 'tx', 'wy', 'mg', 'local'};

/// 平台 key 的显示名（音源管理页标注支持平台用）。
const lxPlatformLabels = <String, String>{
  'kw': '酷我',
  'kg': '酷狗',
  'tx': 'QQ音乐',
  'wy': '网易云',
  'mg': '咪咕',
  'local': '本地',
};

/// 落雪协议认的音质档位。
const lxQualityKeys = {'128k', '320k', 'flac', 'flac24bit'};

/// 脚本头注释（/** @name ... */）解析结果。
class LxScriptInfo {
  const LxScriptInfo({
    this.name = '',
    this.description = '',
    this.version = '',
    this.author = '',
    this.homepage = '',
  });

  final String name;
  final String description;
  final String version;
  final String author;
  final String homepage;
}

/// 解析文件开头的块注释里的 @name/@description/@version/
/// @author/@homepage。只认第一个块注释；开头可以是
/// /**、/*! 或 /*（星海等源用 /*!，只认 /** 会漏掉）。
/// 没有块注释或没有对应标签时字段为空串。
LxScriptInfo parseLxHeader(String code) {
  var text = code;
  if (text.startsWith('\uFEFF')) text = text.substring(1);
  final start = text.indexOf('/*');
  if (start < 0 || start > 200) return const LxScriptInfo();
  final end = text.indexOf('*/', start + 2);
  if (end < 0) return const LxScriptInfo();
  final block = text.substring(start + 2, end);
  String tag(String name) {
    final match = RegExp(r'@' + name + r'\s+([^\n\r*]+)').firstMatch(block);
    if (match == null) return '';
    final value = match.group(1)!.trim();
    return value.length > 200 ? value.substring(0, 200) : value;
  }

  return LxScriptInfo(
    name: tag('name'),
    description: tag('description'),
    version: tag('version'),
    author: tag('author'),
    homepage: tag('homepage'),
  );
}

/// 落雪源显示名兜底：头注释有 @name 用它，没有就用
/// 导入文件名（去扩展名），再没有给个通用名。
/// 缺 @name 不再拒绝导入，其他校验不变。
String lxNameOrFallback(String headerName, String filePath) {
  final name = headerName.trim();
  if (name.isNotEmpty) return name;
  var base = filePath.replaceAll('\\', '/').split('/').last.trim();
  final dot = base.lastIndexOf('.');
  if (dot > 0) base = base.substring(0, dot).trim();
  return base.isEmpty ? '落雪源' : base;
}

/// 导入时自动识别插件类型：落雪脚本的特征是头注释 @name +
/// globalThis.lx/window.lx（或 lx.on/lx.send）+ inited/
/// EVENT_NAMES；MusicFree 是 module.exports 导出 platform。
/// 两边特征都不明显返回 null，由导入流程给明确错误。
SourceKind? detectSourceKind(String code) {
  final header = parseLxHeader(code);
  final hasLxObject =
      code.contains('globalThis.lx') ||
      code.contains('window.lx') ||
      RegExp(r'\blx\s*\.\s*(on|send|request)\s*\(').hasMatch(code);
  final hasInited =
      code.contains('EVENT_NAMES') ||
      code.contains("'inited'") ||
      code.contains('"inited"');
  if (hasLxObject && hasInited) return SourceKind.lx;
  if (header.name.isNotEmpty && hasLxObject) return SourceKind.lx;
  if (code.contains('module.exports') || code.contains('exports.platform')) {
    return SourceKind.musicfree;
  }
  if (header.name.isNotEmpty && hasInited) return SourceKind.lx;
  return null;
}

/// inited 声明白名单过滤：只收官方平台 key、只收声明了
/// musicUrl 的平台、qualitys 只收协议档位。返回
/// 平台 key → qualitys；无有效平台返回空表（导入拒绝）。
Map<String, List<String>> filterLxInitedSources(Object? initedData) {
  final result = <String, List<String>>{};
  if (initedData is! Map) return result;
  final sources = initedData['sources'];
  if (sources is! Map) return result;
  for (final entry in sources.entries) {
    final key = '${entry.key}';
    if (!lxPlatformKeys.contains(key)) continue;
    final value = entry.value;
    if (value is! Map) continue;
    // type 声明了就必须是 music（local 也是 music 型）。
    final type = value['type'];
    if (type != null && type != 'music') continue;
    final actions = value['actions'];
    if (actions is! List || !actions.contains('musicUrl')) continue;
    final qualitys = <String>[];
    final rawQualitys = value['qualitys'];
    if (rawQualitys is List) {
      for (final q in rawQualitys) {
        if (q is String && lxQualityKeys.contains(q) && !qualitys.contains(q)) {
          qualitys.add(q);
        }
      }
    }
    result[key] = qualitys;
  }
  return result;
}

/// 由在线歌的来源推断落雪平台 key：先看 raw 里的
/// platform/source 字段，再看曲库插件名关键词，最后用
/// hash（酷狗特征字段）兜底。推断不出返回 null，
/// 调用方跳过落雪解析、回退曲库插件自身解析。
String? inferLxPlatform({required String sourceName, required Map raw}) {
  String? matchName(String name) {
    final lower = name.trim().toLowerCase();
    if (lower.isEmpty) return null;
    // 短代码只认整串相等，避免误伤含字母的插件名。
    if (lxPlatformKeys.contains(lower)) return lower;
    if (lower.contains('网易') || lower.contains('netease')) return 'wy';
    if (lower.contains('qq') ||
        lower.contains('腾讯') ||
        lower.contains('tencent')) {
      return 'tx';
    }
    if (lower.contains('酷我') || lower.contains('kuwo')) return 'kw';
    if (lower.contains('酷狗') || lower.contains('kugou')) return 'kg';
    if (lower.contains('咪咕') || lower.contains('migu')) return 'mg';
    return null;
  }

  for (final field in ['platform', 'source', 'origin']) {
    final value = raw[field];
    if (value is String) {
      final matched = matchName(value);
      if (matched != null) return matched;
    }
  }
  final byName = matchName(sourceName);
  if (byName != null) return byName;
  final hash = raw['hash'];
  if (hash is String && hash.isNotEmpty) return 'kg';
  return null;
}

/// 音质选择：standard 口径优先 320k、其次 128k，
/// 不默认 flac 拖慢起播；只有无损档时才用无损。
/// 声明为空（local 源）按 128k 传，脚本自行忽略。
/// 音质档位顺序：用户默认档优先，失败降档兜底。
List<String> lxQualityOrder(String preferred) => switch (preferred) {
  'flac' => ['flac', 'flac24bit', '320k', '128k'],
  '128k' => ['128k', '320k', 'flac', 'flac24bit'],
  _ => ['320k', '128k', 'flac', 'flac24bit'],
};

String pickLxQuality(List<String> qualitys, [String preferred = '320k']) {
  for (final q in lxQualityOrder(preferred)) {
    if (qualitys.contains(q)) return q;
  }
  return '128k';
}

/// 解析失败分类：平台限制（版权/会员/地区）与后端故障分开提示。
enum ResolveFailKind { restricted, timeout, backend, unknown }

ResolveFailKind classifyResolveError(String? detail) {
  final d = (detail ?? '').toLowerCase();
  if (d.isEmpty) return ResolveFailKind.unknown;
  const restricted = [
    '版权',
    '会员',
    'vip',
    '地区',
    '下架',
    '无版权',
    '付费',
    '403',
    '451',
    'not available',
    'copyright',
  ];
  if (restricted.any(d.contains)) return ResolveFailKind.restricted;
  if (d.contains('timeout') || d.contains('超时') || d.contains('timed out')) {
    return ResolveFailKind.timeout;
  }
  const backend = [
    '500',
    '502',
    '503',
    '504',
    '后端',
    '服务器',
    'server error',
    'bad gateway',
  ];
  if (backend.any(d.contains)) return ResolveFailKind.backend;
  return ResolveFailKind.unknown;
}

String _formatInterval(int durationMs) {
  if (durationMs <= 0) return '';
  final totalSeconds = durationMs ~/ 1000;
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  return '${minutes.toString().padLeft(2, '0')}:'
      '${seconds.toString().padLeft(2, '0')}';
}

/// 组装落雪 musicInfo：raw 原字段透传（脚本可能要 hash/
/// albumId/strMediaMid 等私有字段），再叠上协议字段
/// songmid/name/singer/albumName/interval/img/source。
/// 超长字符串字段不透传，避免把歌词之类大字段塞进调用。
Map<String, dynamic> buildLxMusicInfo({
  required String lxPlatform,
  required String onlineId,
  required String title,
  required String artist,
  required String album,
  required String? artworkUrl,
  required int durationMs,
  required Map<String, dynamic> raw,
}) {
  final info = <String, dynamic>{};
  for (final entry in raw.entries) {
    final value = entry.value;
    if (value is String && value.length > 4000) continue;
    if (value is num || value is String || value is bool || value == null) {
      info[entry.key] = value;
    } else if (value is List || value is Map) {
      info[entry.key] = value;
    }
  }
  Object? firstOf(List<String> keys) {
    for (final key in keys) {
      final value = raw[key];
      if (value != null && '$value'.isNotEmpty) return value;
    }
    return null;
  }

  info['songmid'] = firstOf(['songmid', 'id']) ?? onlineId;
  info['name'] = firstOf(['name', 'title']) ?? title;
  info['singer'] = firstOf(['singer', 'artist']) ?? artist;
  info['albumName'] = firstOf(['albumName', 'album']) ?? album;
  final albumId = firstOf(['albumId', 'album_id', 'albumMid']);
  if (albumId != null) info['albumId'] = albumId;
  final rawInterval = raw['interval'];
  if (rawInterval is String && rawInterval.isNotEmpty) {
    info['interval'] = rawInterval;
  } else if (rawInterval is num && rawInterval > 0) {
    info['interval'] = _formatInterval((rawInterval * 1000).round());
  } else {
    info['interval'] = _formatInterval(durationMs);
  }
  final img = firstOf(['img', 'artwork', 'cover', 'pic']);
  info['img'] = img ?? artworkUrl ?? '';
  info['source'] = lxPlatform;
  return info;
}

/// 本路实际尝试的音质档：源声明档位 ∩ 歌曲自带
/// types 档位，按用户偏好顺序。歌曲 types 只有
/// 128k（如酷狗排行）时不再先试 320k——脚本对
/// 没有的档常报受限，旧逻辑受限即认输本路，
/// 128k 根本没机会试，多源竞速看着像没找。
/// 歌曲没带 types 时按源声明档位试；交集为空
/// 时退回歌曲档位里源支持的最低档兜底。
List<String> lxAttemptQualities({
  required List<String> preferredOrder,
  required List<String> sourceSupported,
  required Set<String> songTypes,
}) {
  final declared = [
    for (final q in preferredOrder)
      if (sourceSupported.contains(q)) q,
  ];
  if (songTypes.isEmpty) return declared.isEmpty ? const ['128k'] : declared;
  final both = [
    for (final q in declared)
      if (songTypes.contains(q)) q,
  ];
  if (both.isNotEmpty) return both;
  for (final q in const ['128k', '320k', 'flac', 'flac24bit']) {
    if (songTypes.contains(q) && sourceSupported.contains(q)) return [q];
  }
  return declared.isEmpty ? const ['128k'] : declared;
}

/// 从 musicInfo raw 抽歌曲自带音质档位集合。
Set<String> lxSongTypesOf(Map<String, dynamic> raw) {
  final out = <String>{};
  final types = raw['types'];
  if (types is List) {
    for (final e in types) {
      if (e is Map && e['type'] is String) out.add(e['type'] as String);
    }
  }
  final map = raw['_types'];
  if (map is Map) {
    for (final k in map.keys) {
      if (k is String) out.add(k);
    }
  }
  return out;
}

/// 校验落雪 musicUrl 返回：必须是 http(s) 字符串且
/// 长度 ≤2048（官方宿主口径），合格返回原串，否则 null。
String? validateLxMusicUrl(Object? value) {
  if (value is! String) return null;
  final url = value.trim();
  if (url.isEmpty || url.length > 2048) return null;
  if (url.contains(' ') || url.contains('\n') || url.contains('\r')) {
    return null;
  }
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  if (uri.host.isEmpty || PluginHost.isPrivateHost(uri.host)) return null;
  return url;
}

/// 已启用音源里的曲库型（在线首页搜索/推荐只认这类）。
List<OnlineSourceMeta> librarySourcesOf(List<OnlineSourceMeta> sources) => [
  for (final s in sources)
    if (s.enabled && s.isLibrary) s,
];

/// 已启用音源里的落雪型（播放解析优先用这类）。
List<OnlineSourceMeta> lxSourcesOf(List<OnlineSourceMeta> sources) => [
  for (final s in sources)
    if (s.enabled && s.isLx) s,
];
