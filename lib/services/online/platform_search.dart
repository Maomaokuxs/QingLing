import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../app_log.dart';
import 'lx_source.dart';
import 'online_models.dart';
import 'plugin_host.dart';

/// 内置平台曲库层：照落雪本体（lx-music-desktop 的
/// musicSdk）接各平台公开搜索/歌单/歌词接口，
/// 只负责「找歌」，不提供任何播放解析——播放地址
/// 仍只走用户导入的落雪源 / MusicFree 插件。
/// 没导入任何音源时在线入口不出（口径不变），
/// 本层只在已导入音源后作为搜索来源出现。
///
/// 网络全部走 [PluginHost.hostHttp] 宿主代发，
/// 与插件沙箱同口径：拦本机/局域网、日志只记域名。
/// 接口失效抛 [OnlineException] 明确报错，不崩。

/// 内置平台 key（与落雪协议一致）：wy/tx/kw/kg/mg。
const builtinPlatformKeys = ['wy', 'tx', 'kw', 'kg', 'mg'];

/// 内置平台歌曲的 sourceId 前缀，播放/歌词层据此
/// 识别「平台搜来的歌」并走落雪解析/平台歌词。
const builtinSourcePrefix = 'builtin_';

String builtinSourceId(String platform) => '$builtinSourcePrefix$platform';

bool isBuiltinSourceId(String? sourceId) =>
    sourceId != null &&
    sourceId.startsWith(builtinSourcePrefix) &&
    builtinPlatformKeys.contains(
      sourceId.substring(builtinSourcePrefix.length),
    );

String? builtinPlatformOf(String? sourceId) => isBuiltinSourceId(sourceId)
    ? sourceId!.substring(builtinSourcePrefix.length)
    : null;

String builtinPlatformLabel(String platform) =>
    lxPlatformLabels[platform] ?? platform;

// ---------- 通用小工具 ----------

String _s(Object? v) {
  if (v == null) return '';
  final t = '$v'.trim();
  return t.length > 8192 ? t.substring(0, 8192) : t;
}

/// 长文本取值：歌词全文/歌词 base64/响应全文这类
/// 本来就可能远超 8192 字，绝不能过 [_s] 截断
/// （截断后歌词断尾、base64 解码必炸）。上限只
/// 防异常巨包，宿主响应本身已有 16MiB 截断。
String platformLongText(Object? v) {
  if (v == null) return '';
  final t = '$v'.trim();
  return t.length > 1024 * 1024 ? t.substring(0, 1024 * 1024) : t;
}

int _i(Object? v) {
  if (v is num) return v.toInt();
  return int.tryParse(_s(v)) ?? 0;
}

Map<String, dynamic> _map(Object? v) =>
    v is Map ? Map<String, dynamic>.from(v) : const {};

List<dynamic> _list(Object? v) =>
    v is List ? (v.length > 2000 ? v.sublist(0, 2000) : v) : const [];

/// 平台返回的名字常带 HTML 实体（&amp; 等），解码后显示。
/// 数字实体含十六进制与代理对写法（emoji 常被写成
/// &#x1F600; 或 &#55357;&#56832;），都要还原；孤代理与
/// 控制字符清掉，免得渲染成问号菱形或截断后半个字符。
String decodePlatformName(String raw, {bool keepNewlines = false}) {
  var s = raw
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'")
      .replaceAll('&nbsp;', ' ');
  // 先拼代理对实体，再解单个数字实体。
  s = s.replaceAllMapped(RegExp(r'&#(\d+);&#(\d+);'), (m) {
    final hi = int.tryParse(m.group(1)!) ?? 0;
    final lo = int.tryParse(m.group(2)!) ?? 0;
    if (hi >= 0xD800 && hi <= 0xDBFF && lo >= 0xDC00 && lo <= 0xDFFF) {
      return String.fromCharCode(
        0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00),
      );
    }
    return m.group(0)!;
  });
  s = s.replaceAllMapped(RegExp(r'&#[xX]([0-9a-fA-F]+);'), (m) {
    final code = int.tryParse(m.group(1)!, radix: 16);
    return code == null || code > 0x10FFFF
        ? m.group(0)!
        : String.fromCharCode(code);
  });
  s = s.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
    final code = int.tryParse(m.group(1)!);
    return code == null || code > 0x10FFFF
        ? m.group(0)!
        : String.fromCharCode(code);
  });
  // 清孤代理与控制字符（保留正常符号/emoji/ZWJ 组合）。
  final buf = StringBuffer();
  final units = s.codeUnits;
  for (var i = 0; i < units.length; i++) {
    final u = units[i];
    if (u >= 0xD800 && u <= 0xDBFF) {
      if (i + 1 < units.length &&
          units[i + 1] >= 0xDC00 &&
          units[i + 1] <= 0xDFFF) {
        buf.writeCharCode(u);
        buf.writeCharCode(units[++i]);
      }
      continue;
    }
    if (u >= 0xDC00 && u <= 0xDFFF) continue;
    if (u < 0x20 && u != 0x09 && !(keepNewlines && (u == 0x0A || u == 0x0D))) {
      continue;
    }
    buf.writeCharCode(u);
  }
  return buf.toString().trim();
}

/// 按码点安全截断：不切半个 emoji/增补平面字符。
String truncateRunes(String s, int maxRunes) {
  final runes = s.runes;
  if (runes.length <= maxRunes) return s;
  return String.fromCharCodes(runes.take(maxRunes));
}

/// 落雪 sizeFormate 同口径：字节 → 「10.29 MiB」。
String formatPlatformSize(num size) {
  if (size <= 0) return '0 B';
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
  var number = (log(size) / log(1024)).floor();
  if (number < 0) number = 0;
  if (number >= units.length) number = units.length - 1;
  final value = size / pow(1024, number);
  return '${value.toStringAsFixed(2)} ${units[number]}';
}

/// 落雪 interval 同口径：秒 → mm:ss。
String formatPlatformInterval(int seconds) {
  if (seconds <= 0) return '';
  final m = seconds ~/ 60;
  final s = seconds % 60;
  return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}

String _singerNames(Object? raw, [String key = 'name']) => [
  for (final item in _list(raw))
    if (_s(_map(item)[key]).isNotEmpty) decodePlatformName(_s(_map(item)[key])),
].join('、');

/// 音质档位收集：types 列表 + _types 表，
/// 形状与落雪 musicInfo 一致，落雪源可直接读。
class _Types {
  final list = <Map<String, dynamic>>[];
  final map = <String, dynamic>{};

  void add(String type, {String? size, String? hash}) {
    if (map.containsKey(type)) return;
    final entry = <String, dynamic>{'type': type, 'size': ?size, 'hash': ?hash};
    list.add(entry);
    map[type] = <String, dynamic>{'size': ?size, 'hash': ?hash};
  }
}

/// 组装统一 OnlineSong：raw 同时带 MusicFree 形状
/// （id/title/artist/album/artwork/duration）与落雪
/// musicInfo 形状（songmid/name/singer/albumName/
/// interval/img/source/types/_types），解析时透传。
OnlineSong _song({
  required String platform,
  required Object songmid,
  required String name,
  required String singer,
  String albumName = '',
  Object? albumId,
  String img = '',
  int durationSec = 0,
  required _Types types,
  Map<String, dynamic> extra = const {},
}) {
  final artwork = PluginHost.validateDirectUrl(img) ?? '';
  final raw = <String, dynamic>{
    'id': songmid,
    'title': name,
    'artist': singer,
    'album': albumName,
    'artwork': artwork,
    'duration': durationSec,
    'platform': platform,
    'source': platform,
    'songmid': songmid,
    'name': name,
    'singer': singer,
    'albumName': albumName,
    if (albumId != null && '$albumId'.isNotEmpty) 'albumId': albumId,
    'interval': formatPlatformInterval(durationSec),
    'img': artwork,
    'types': types.list,
    '_types': types.map,
    'typeUrl': <String, dynamic>{},
    ...extra,
  };
  return OnlineSong(
    sourceId: builtinSourceId(platform),
    sourceName: builtinPlatformLabel(platform),
    onlineId: '$songmid',
    title: name.isEmpty ? '未知歌曲' : truncateRunes(name, 500),
    artist: truncateRunes(singer, 500),
    album: truncateRunes(albumName, 500),
    artworkUrl: artwork.isEmpty ? null : artwork,
    durationMs: durationSec < 0 || durationSec > 12 * 3600
        ? 0
        : durationSec * 1000,
    raw: raw,
  );
}

OnlineException _fail(String platform, String what) =>
    OnlineException('${builtinPlatformLabel(platform)}$what失败，平台接口可能已失效或网络不通');

/// 分页歌单是否拉到末页：本页不满一页，或 total
/// 已知且已拉够。total 缺失（0）时满页绝不算拉完，
/// 否则第一页满页就被误判结束、后面的歌全丢。
bool playlistPageIsEnd({
  required int itemCount,
  required int pageSize,
  required int fetched,
  required int total,
}) => itemCount < pageSize || (total > 0 && fetched >= total);

// ---------- HTTP（宿主代发） ----------

Future<Map<String, dynamic>> _request(
  String platform,
  String what, {
  required String method,
  required String url,
  Map<String, String>? headers,
  String? body,
  int timeoutMs = 15000,
  bool allowShortTimeout = false,
}) async {
  final Map<String, dynamic> resp;
  try {
    resp = await PluginHost.hostHttp(
      {
        'method': method,
        'url': url,
        'headers': ?headers,
        'body': ?body,
        'timeout': timeoutMs,
      },
      // 内置调用可信短超时：封面补齐传总时限剩余，
      // 不被插件路径的 15 秒下限架空。
      allowShortTimeout: allowShortTimeout,
    );
  } on OnlineException {
    rethrow;
  } catch (_) {
    throw _fail(platform, what);
  }
  final status = _i(resp['status']);
  if (status < 200 || status >= 300) throw _fail(platform, what);
  return resp;
}

Future<Map<String, dynamic>> _getJson(
  String platform,
  String what,
  String url, {
  Map<String, String>? headers,
}) async {
  final resp = await _request(
    platform,
    what,
    method: 'GET',
    url: url,
    headers: headers,
  );
  final data = resp['data'];
  if (data is! Map) throw _fail(platform, what);
  return Map<String, dynamic>.from(data);
}

Future<Map<String, dynamic>> _postJson(
  String platform,
  String what,
  String url,
  Map<String, dynamic> body, {
  Map<String, String>? headers,
}) async {
  final resp = await _request(
    platform,
    what,
    method: 'POST',
    url: url,
    headers: {'Content-Type': 'application/json', ...?headers},
    body: jsonEncode(body),
  );
  final data = resp['data'];
  if (data is! Map) throw _fail(platform, what);
  return Map<String, dynamic>.from(data);
}

// ---------- 网易云 wy ----------

_Types _wyTypes(Map<String, dynamic> item, Map<String, dynamic> privilege) {
  final types = _Types();
  String? sizeOf(String key) {
    final size = _i(_map(item[key])['size']);
    return size > 0 ? formatPlatformSize(size) : null;
  }

  // 与落雪 handleResult 同口径：按 maxbr 逐档往下收，
  // hires 额外一档；顺序低→高。
  final maxbr = _i(privilege['maxbr']);
  if (maxbr >= 128000) types.add('128k', size: sizeOf('l'));
  if (maxbr >= 320000) types.add('320k', size: sizeOf('h'));
  if (maxbr >= 999000) types.add('flac', size: sizeOf('sq'));
  if (_s(privilege['maxBrLevel']) == 'hires') {
    types.add('flac24bit', size: sizeOf('hr'));
  }
  if (types.list.isEmpty) types.add('128k', size: sizeOf('l'));
  return types;
}

OnlineSong? _wySong(Map<String, dynamic> item, {Map? privilege}) {
  final id = item['id'];
  if (id == null) return null;
  final al = _map(item['al'].runtimeType == Null ? item['album'] : item['al']);
  final ar = item['ar'] ?? item['artists'];
  final priv = privilege != null
      ? Map<String, dynamic>.from(privilege)
      : _map(item['privilege']);
  final pc = _map(item['pc']);
  final durationMs = _i(item['dt']) > 0 ? _i(item['dt']) : _i(item['duration']);
  return _song(
    platform: 'wy',
    songmid: id as Object,
    name: decodePlatformName(pc.isNotEmpty ? _s(pc['sn']) : _s(item['name'])),
    singer: pc.isNotEmpty ? _s(pc['ar']) : _singerNames(ar),
    albumName: decodePlatformName(
      pc.isNotEmpty ? _s(pc['alb']) : _s(al['name']),
    ),
    albumId: al['id'],
    img: _s(al['picUrl']),
    durationSec: (durationMs / 1000).round(),
    types: _wyTypes(item, priv),
  );
}

/// 网易云搜索解析（cloudsearch 形状，落雪注释里的
/// 备选接口；eapi 版需 AES 加密，明文版字段等价）。
OnlinePage<OnlineSong> parseWySearch(
  Map<String, dynamic> body, {
  required int page,
  required int limit,
}) {
  if (_i(body['code']) != 200) throw _fail('wy', '搜索');
  final result = _map(body['result']);
  final songs = [
    for (final item in _list(result['songs'])) ?_wySong(_map(item)),
  ];
  final total = _i(result['songCount']);
  return OnlinePage(
    items: songs,
    isEnd: songs.isEmpty || page * limit >= total,
  );
}

Future<OnlinePage<OnlineSong>> _searchWy(
  String query,
  int page,
  int limit,
) async {
  final body = await _getJson(
    'wy',
    '搜索',
    'https://music.163.com/api/cloudsearch/pc'
        '?s=${Uri.encodeComponent(query)}&type=1'
        '&offset=${limit * (page - 1)}&total=true&limit=$limit',
    headers: const {'Referer': 'https://music.163.com/'},
  );
  return parseWySearch(body, page: page, limit: limit);
}

/// 网易云歌单详情解析（v3 playlist/detail 明文版）。
({List<OnlineSong> songs, List<int> trackIds}) parseWyPlaylist(
  Map<String, dynamic> body,
) {
  if (_i(body['code']) != 200) throw _fail('wy', '歌单解析');
  final playlist = _map(body['playlist']);
  final privileges = {
    for (final p in _list(body['privileges'])) _i(_map(p)['id']): _map(p),
  };
  final songs = [
    for (final item in _list(playlist['tracks']))
      ?_wySong(_map(item), privilege: privileges[_i(_map(item)['id'])]),
  ];
  final trackIds = [
    for (final t in _list(playlist['trackIds'])) _i(_map(t)['id']),
  ];
  return (songs: songs, trackIds: trackIds);
}

/// 旧版 song/detail 形状（album/artists/duration，
/// 音质在 hMusic/sqMusic/hrMusic/lMusic 的 size）。
OnlineSong? _wyDetailSong(Map<String, dynamic> item) {
  final id = item['id'];
  if (id == null) return null;
  final album = _map(item['album']);
  final types = _Types();
  void add(String type, String key) {
    final size = _i(_map(item[key])['size']);
    if (size > 0) types.add(type, size: formatPlatformSize(size));
  }

  add('128k', 'lMusic');
  add('320k', 'hMusic');
  add('flac', 'sqMusic');
  add('flac24bit', 'hrMusic');
  if (types.list.isEmpty) types.add('128k');
  return _song(
    platform: 'wy',
    songmid: id as Object,
    name: decodePlatformName(_s(item['name'])),
    singer: _singerNames(item['artists']),
    albumName: decodePlatformName(_s(album['name'])),
    albumId: album['id'],
    img: _s(album['picUrl']),
    durationSec: (_i(item['duration']) / 1000).round(),
    types: types,
  );
}

Future<({List<OnlineSong> items, bool complete})> _wyPlaylist(String id) async {
  final body = await _getJson(
    'wy',
    '歌单解析',
    'https://music.163.com/api/v3/playlist/detail?id=$id&n=1000&s=8',
    headers: const {'Referer': 'https://music.163.com/'},
  );
  final parsed = parseWyPlaylist(body);
  if (parsed.trackIds.length <= parsed.songs.length) {
    return (items: parsed.songs, complete: true);
  }
  // 大歌单 tracks 会截断：按 trackIds 顺序用歌曲详情
  // 补齐（落雪 musicDetail 同思路），上限 2000 首。
  final have = {for (final s in parsed.songs) s.onlineId: s};
  final missing = [
    for (final tid in parsed.trackIds.take(2000))
      if (!have.containsKey('$tid')) tid,
  ];
  for (var i = 0; i < missing.length; i += 500) {
    final batch = missing.skip(i).take(500).toList();
    try {
      final detail = await _getJson(
        'wy',
        '歌单解析',
        'https://music.163.com/api/song/detail/'
            '?ids=${Uri.encodeComponent(jsonEncode(batch))}',
        headers: const {'Referer': 'https://music.163.com/'},
      );
      for (final item in _list(detail['songs'])) {
        final song = _wyDetailSong(_map(item));
        if (song != null) have[song.onlineId] = song;
      }
    } catch (_) {
      break;
    }
  }
  final items = [for (final tid in parsed.trackIds.take(2000)) ?have['$tid']];
  // 补齐批次失败或歌单超过 2000 首上限：只拉到
  // 一部分，明示不完整，不报拉完。
  return (
    items: items,
    complete:
        parsed.trackIds.length <= 2000 &&
        items.length >= parsed.trackIds.length,
  );
}

Future<({String rawLrc, String translation})> _wyLyric(String songmid) async {
  final body = await _getJson(
    'wy',
    '歌词获取',
    'https://music.163.com/api/song/lyric'
        '?id=$songmid&lv=-1&kv=-1&tv=-1',
    headers: const {'Referer': 'https://music.163.com/'},
  );
  return (
    rawLrc: platformLongText(_map(body['lrc'])['lyric']),
    translation: platformLongText(_map(body['tlyric'])['lyric']),
  );
}

// ---------- QQ音乐 tx ----------

/// QQ 搜索签名 zzcSign（落雪 tx/utils/crypto 同算法）：
/// sha1 后按索引挑字符 + scramble 异或 base64。
/// 索引 40 超出 sha1 十六进制长度，JS 里取到 undefined
/// 拼接时被吞，这里同样跳过，保持签名形状一致。
String txZzcSign(String text) {
  final hash = sha1.convert(utf8.encode(text)).toString();
  String pick(List<int> indexes) => [
    for (final i in indexes)
      if (i < hash.length) hash[i],
  ].join();
  const scramble = [
    89,
    39,
    179,
    150,
    218,
    82,
    58,
    252,
    177,
    52,
    186,
    123,
    120,
    64,
    242,
    133,
    143,
    161,
    121,
    179,
  ];
  final part3 = [
    for (var i = 0; i < scramble.length; i++)
      scramble[i] ^ int.parse(hash.substring(i * 2, i * 2 + 2), radix: 16),
  ];
  final b64 = base64Encode(part3).replaceAll(RegExp(r'[\\/+=]'), '');
  return 'zzc${pick([23, 14, 6, 36, 16, 40, 7, 19])}$b64'
          '${pick([16, 1, 32, 12, 19, 27, 8, 5])}'
      .toLowerCase();
}

OnlineSong? _txSong(Map<String, dynamic> item) {
  final file = _map(item['file']);
  final mediaMid = _s(file['media_mid']);
  final mid = _s(item['mid']);
  if (mid.isEmpty || mediaMid.isEmpty) return null;
  final types = _Types();
  void add(String type, String key) {
    final size = _i(file[key]);
    if (size != 0) types.add(type, size: formatPlatformSize(size));
  }

  add('128k', 'size_128mp3');
  add('320k', 'size_320mp3');
  add('flac', 'size_flac');
  add('flac24bit', 'size_hires');
  final album = _map(item['album']);
  final albumMid = _s(album['mid']);
  final singers = _list(item['singer']);
  final img = (albumMid.isEmpty || albumMid == '空')
      ? (singers.isEmpty
            ? ''
            : 'https://y.gtimg.cn/music/photo_new/'
                  'T001R500x500M000${_s(_map(singers.first)['mid'])}.jpg')
      : 'https://y.gtimg.cn/music/photo_new/'
            'T002R500x500M000$albumMid.jpg';
  return _song(
    platform: 'tx',
    songmid: mid,
    name: decodePlatformName(_s(item['title'])),
    singer: _singerNames(item['singer']),
    albumName: decodePlatformName(_s(album['name'])),
    albumId: albumMid,
    img: img,
    durationSec: _i(item['interval']),
    types: types,
    extra: {
      'songId': item['id'],
      'albumMid': albumMid,
      'strMediaMid': mediaMid,
    },
  );
}

OnlinePage<OnlineSong> parseTxSearch(
  Map<String, dynamic> body, {
  required int page,
  required int limit,
}) {
  final req = _map(body['music.search.SearchCgiService'] ?? body['req']);
  if (_i(body['code']) != 0 || _i(req['code']) != 0) {
    throw _fail('tx', '搜索');
  }
  final data = _map(req['data']);
  final list = _list(_map(_map(data['body'])['song'])['list']);
  final songs = [for (final item in list) ?_txSong(_map(item))];
  final total = _i(_map(data['meta'])['sum']);
  return OnlinePage(
    items: songs,
    isEnd: songs.isEmpty || page * limit >= total,
  );
}

Future<OnlinePage<OnlineSong>> _searchTx(
  String query,
  int page,
  int limit,
) async {
  final random = Random.secure();
  final searchId =
      '${[for (var i = 0; i < 32; i++) random.nextInt(16).toRadixString(16)].join().toUpperCase()}'
      '${random.nextInt(100000).toString().padLeft(5, '0')}';
  // 字段与顺序照落雪 musicSearch，签名对 JSON 全文算。
  final data = <String, dynamic>{
    'comm': {
      '_channelid': '0',
      '_os_version': '6.2.9200-2',
      'ct': '19',
      'cv': '2151',
      'guid': '1F70E520B2EAA7D25E11760783C53CA9',
      'patch': '118',
      'psrf_access_token_expiresAt': 0,
      'psrf_qqaccess_token': '',
      'psrf_qqopenid': '',
      'psrf_qqunionid': '',
      'tmeAppID': 'qqmusic',
      'tmeLoginType': 0,
      'uin': '0',
      'wid': '7223299733393904640',
    },
    'music.search.SearchCgiService': {
      'module': 'music.search.SearchCgiService',
      'method': 'DoSearchForQQMusicDesktop',
      'param': {
        'grp': 1,
        'num_per_page': limit,
        'page_num': page,
        'query': query,
        'remoteplace': 'txt.newclient.top',
        'search_type': 0,
        'searchid': searchId,
      },
    },
  };
  final sign = txZzcSign(jsonEncode(data));
  final body = await _postJson(
    'tx',
    '搜索',
    'https://u.y.qq.com/cgi-bin/musics.fcg?sign=$sign',
    data,
    headers: const {'User-Agent': 'QQMusic 14090508(android 12)'},
  );
  return parseTxSearch(body, page: page, limit: limit);
}

/// QQ 歌单详情解析（cdlist 形状，落雪 getListDetail）。
List<OnlineSong> parseTxPlaylist(Map<String, dynamic> body) {
  if (_i(body['code']) != 0 || _list(body['cdlist']).isEmpty) {
    throw _fail('tx', '歌单解析');
  }
  final cdlist = _map(_list(body['cdlist']).first);
  return [for (final item in _list(cdlist['songlist'])) ?_txSong(_map(item))];
}

Future<({List<OnlineSong> items, bool complete})> _txPlaylist(String id) async {
  final body = await _getJson(
    'tx',
    '歌单解析',
    'https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg'
        '?type=1&json=1&utf8=1&onlysong=0&new_format=1&disstid=$id'
        '&loginUin=0&hostUin=0&format=json&inCharset=utf8'
        '&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0',
    headers: {
      'Origin': 'https://y.qq.com',
      'Referer': 'https://y.qq.com/n/yqq/playsquare/$id.html',
    },
  );
  return (items: parseTxPlaylist(body), complete: true);
}

/// 歌词换行归一：字面转义与网页换行标签还原成真换行，
/// 免得整首挤成一行、逐行解析只剩首行。
String normalizeLyricNewlines(String raw) => raw
    .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
    .replaceAll(r'\r\n', '\n')
    .replaceAll(r'\n', '\n')
    .replaceAll(r'\r', '\n')
    .replaceAll('\r\n', '\n')
    .replaceAll('\r', '\n');

Future<({String rawLrc, String translation})> _txLyric(String songmid) async {
  // 整行歌词走旧版明文接口（落雪注释里的备选）；
  // 逐字 QRC 需 3DES 解密，暂不接，见汇报缺口。
  final body = await _getJson(
    'tx',
    '歌词获取',
    'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg'
        '?songmid=${Uri.encodeComponent(songmid)}&g_tk=5381&loginUin=0'
        '&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&platform=yqq',
    headers: const {'Referer': 'https://y.qq.com/portal/player.html'},
  );
  String decode(String key) {
    final raw = platformLongText(body[key]);
    if (raw.isEmpty) return '';
    try {
      return normalizeLyricNewlines(
        decodePlatformName(utf8.decode(base64Decode(raw)), keepNewlines: true),
      );
    } catch (_) {
      return '';
    }
  }

  return (rawLrc: decode('lyric'), translation: decode('trans'));
}

// ---------- 酷我 kw ----------

_Types _kwTypes(String minfo) {
  final types = _Types();
  final reg = RegExp(r'level:(\w+),bitrate:(\d+),format:(\w+),size:([\w.]+)');
  for (final m in reg.allMatches(minfo)) {
    final size = m.group(4)!.toUpperCase();
    switch (m.group(2)) {
      case '4000':
        types.add('flac24bit', size: size);
      case '2000':
        types.add('flac', size: size);
      case '320':
        types.add('320k', size: size);
      case '128':
        types.add('128k', size: size);
    }
  }
  // 低→高排序与落雪 types.reverse() 后一致。
  const order = ['128k', '320k', 'flac', 'flac24bit'];
  types.list.sort(
    (a, b) => order.indexOf('${a['type']}') - order.indexOf('${b['type']}'),
  );
  return types;
}

OnlineSong? _kwSearchSong(Map<String, dynamic> info) {
  final rid = _s(info['MUSICRID']).replaceFirst('MUSIC_', '');
  if (rid.isEmpty) return null;
  final albumPic = _s(info['web_albumpic_short']);
  final img = albumPic.isNotEmpty
      ? 'https://img1.kuwo.cn/star/albumcover/500/'
            '${albumPic.replaceFirst(RegExp(r'^\d+/'), '')}'
      : _s(info['hts_MVPIC']);
  return _song(
    platform: 'kw',
    songmid: int.tryParse(rid) ?? rid,
    name: decodePlatformName(_s(info['SONGNAME'])),
    singer: decodePlatformName(_s(info['ARTIST'])).replaceAll('&', '、'),
    albumName: decodePlatformName(_s(info['ALBUM'])),
    albumId: _s(info['ALBUMID']),
    img: img,
    durationSec: _i(info['DURATION']),
    types: _kwTypes(_s(info['N_MINFO'])),
  );
}

OnlinePage<OnlineSong> parseKwSearch(
  Map<String, dynamic> body, {
  required int page,
  required int limit,
}) {
  final total = _i(body['TOTAL']);
  if (total != 0 && _i(body['SHOW']) == 0) throw _fail('kw', '搜索');
  final songs = [
    for (final item in _list(body['abslist'])) ?_kwSearchSong(_map(item)),
  ];
  return OnlinePage(
    items: songs,
    isEnd: songs.isEmpty || page * limit >= total,
  );
}

Future<OnlinePage<OnlineSong>> _searchKw(
  String query,
  int page,
  int limit,
) async {
  final body = await _getJson(
    'kw',
    '搜索',
    'http://search.kuwo.cn/r.s?client=kt'
        '&all=${Uri.encodeComponent(query)}&pn=${page - 1}&rn=$limit'
        '&uid=794762570&ver=kwplayer_ar_9.2.2.1&vipver=1'
        '&show_copyright_off=1&newver=1&ft=music&cluster=0'
        '&strategy=2012&encoding=utf8&rformat=json&vermerge=1'
        '&mobi=1&issubtitle=1',
  );
  return parseKwSearch(body, page: page, limit: limit);
}

/// 榜单条目本身不带封面字段（实测只有 id/name/albumid），
/// 歌单详情条目带 albumpic；统一在这里兜底取图字段。
String _kwCoverOf(Map<String, dynamic> item) {
  for (final k in ['albumpic', 'pic', 'img', 'cover']) {
    final v = _s(item[k]);
    if (v.startsWith('http')) return v.replaceFirst('/120/', '/500/');
  }
  return '';
}

/// 给没有封面的歌曲补封面：逐首问图片服务要专辑图地址
/// （返回纯文本链接），并发限流、失败只记日志不拖列表。
/// 每档尺寸返回的链接当场过直链校验，不合规继续降档，
/// 不等三档试完才发现全不可用；整批有总时限，超时
/// 返回已补到的部分，剩余行灰占位兜底。
/// [fetchCoverText] 仅供测试注入（rid、尺寸、单次时限）。
Future<List<OnlineSong>> fillKwCovers(
  List<OnlineSong> songs, {
  Duration deadline = const Duration(seconds: 20),
  Future<String> Function(String rid, int size, Duration timeout)?
  fetchCoverText,
}) async {
  final missing = [
    for (var i = 0; i < songs.length; i++)
      if (songs[i].artworkUrl == null || songs[i].artworkUrl!.isEmpty) i,
  ];
  if (missing.isEmpty) return songs;
  final out = List<OnlineSong>.of(songs);
  final watch = Stopwatch()..start();
  Duration remaining() => deadline - watch.elapsed;
  var filled = 0;
  for (var start = 0; start < missing.length; start += 8) {
    if (remaining() <= Duration.zero) break;
    final batch = missing.skip(start).take(8);
    await Future.wait([
      for (final i in batch)
        () async {
          try {
            // 部分 rid 的 500 图不存在/接口返空/链接不合规：
            // 依次降 300、120 再放弃，小图也比灰占位强。
            var url = '';
            for (final size in [500, 300, 120]) {
              final left = remaining();
              if (left <= Duration.zero) break;
              final timeout = left < const Duration(seconds: 15)
                  ? left
                  : const Duration(seconds: 15);
              final String text;
              if (fetchCoverText != null) {
                text = await fetchCoverText(out[i].onlineId, size, timeout);
              } else {
                final resp = await _request(
                  'kw',
                  '封面获取',
                  method: 'GET',
                  url:
                      'https://artistpicserver.kuwo.cn/pic.web?corp=kuwo'
                      '&type=rid_pic&pictype=$size&size=$size'
                      '&rid=${out[i].onlineId}',
                  timeoutMs: timeout.inMilliseconds,
                  allowShortTimeout: true,
                );
                text = _s(resp['dataText']);
              }
              // 接口返回只当数据：每档当场过直链校验，
              // 不合规不放弃整首，继续降档再试。
              final candidate = PluginHost.validateDirectUrl(text.trim());
              if (candidate != null) {
                url = candidate;
                break;
              }
            }
            if (url.startsWith('http')) {
              final o = out[i];
              out[i] = OnlineSong(
                sourceId: o.sourceId,
                sourceName: o.sourceName,
                onlineId: o.onlineId,
                title: o.title,
                artist: o.artist,
                album: o.album,
                artworkUrl: url,
                durationMs: o.durationMs,
                raw: {...o.raw, 'artwork': url, 'img': url},
              );
              filled++;
            }
          } catch (_) {
            // 单首封面失败不影响整列，行内灰占位兜底。
          }
        }(),
    ]);
  }
  AppLog.event(
    'online',
    'cover_fill',
    fields: {'platform': 'kw', 'missing': missing.length, 'filled': filled},
    warn: filled < missing.length,
  );
  return out;
}

/// 酷我歌单详情解析（nplserver musiclist 形状）。
List<OnlineSong> parseKwPlaylist(Map<String, dynamic> body) {
  if (_s(body['result']) != 'ok') throw _fail('kw', '歌单解析');
  final songs = <OnlineSong>[];
  for (final raw in _list(body['musiclist'])) {
    final item = _map(raw);
    final id = _s(item['id']);
    if (id.isEmpty) continue;
    songs.add(
      _song(
        platform: 'kw',
        songmid: int.tryParse(id) ?? id,
        name: decodePlatformName(_s(item['name'])),
        singer: decodePlatformName(_s(item['artist'])).replaceAll('&', '、'),
        albumName: decodePlatformName(_s(item['album'])),
        albumId: _s(item['albumid']),
        img: _kwCoverOf(item),
        durationSec: _i(item['song_duration']) > 0
            ? _i(item['song_duration'])
            : _i(item['duration']),
        types: _kwTypes(_s(item['N_MINFO'])),
      ),
    );
  }
  return songs;
}

Future<({List<OnlineSong> items, bool complete})> _kwPlaylist(String id) async {
  final songs = <OnlineSong>[];
  // nplserver 单页上限按落雪 limit_song=1000，
  // 大歌单分页拉完（上限 5000 首防失控）。
  for (var page = 1; page <= 5; page++) {
    final Map<String, dynamic> body;
    final List<OnlineSong> items;
    try {
      body = await _getJson(
        'kw',
        '歌单解析',
        'http://nplserver.kuwo.cn/pl.svc?op=getlistinfo&pid=$id'
            '&pn=${page - 1}&rn=1000&encode=utf8&keyset=pl2012'
            '&identity=kuwo&pcmp4=1&vipver=MUSIC_9.0.5.0_W1&newver=1',
      );
      items = parseKwPlaylist(body);
    } catch (_) {
      // 后页失败保留已拉部分并标不完整，不整单丢弃。
      if (songs.isEmpty) rethrow;
      return (items: songs, complete: false);
    }
    songs.addAll(items);
    final total = _i(body['total']);
    if (items.isEmpty) {
      return (
        items: songs,
        complete: page == 1 || total <= 0 || songs.length >= total,
      );
    }
    if (playlistPageIsEnd(
      // 按接口原始条数判满页，解析丢弃的坏条目
      // 不让满页被误判成末页。
      itemCount: _list(body['musiclist']).length,
      pageSize: 1000,
      fetched: songs.length,
      total: total,
    )) {
      return (items: songs, complete: true);
    }
  }
  return (items: songs, complete: false);
}

/// 酷我逐字歌词（lrcx）解码：TP=content 头 + zlib
/// inflate + base64 + 'yeelion' 异或（落雪 kw/util）。
String decodeKwLyricx(List<int> bytes) {
  final head = utf8
      .decode(bytes.take(10).toList(), allowMalformed: true)
      .toLowerCase();
  if (head != 'tp=content') return '';
  final sep = _indexOfBytes(bytes, [13, 10, 13, 10]);
  if (sep < 0) return '';
  final inflated = PluginHost.zlibTransform(
    'inflate',
    bytes.sublist(sep + 4),
    maxOutput: 4 * 1024 * 1024,
  );
  final raw = base64Decode(utf8.decode(inflated).trim());
  const key = 'yeelion';
  final out = [
    for (var i = 0; i < raw.length; i++)
      raw[i] ^ key.codeUnitAt(i % key.length),
  ];
  return utf8.decode(out, allowMalformed: true);
}

int _indexOfBytes(List<int> haystack, List<int> needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var ok = true;
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        ok = false;
        break;
      }
    }
    if (ok) return i;
  }
  return -1;
}

/// 酷我 lrcx 词时间是混淆对 `<a,b>`：真实开始 =
/// |(a+b)/2|，结束 = |(a-b)/2| + 开始（落雪 lrcTools
/// getWordInfo，offset 恒 1 时）。转成增强型 LRC
/// `<mm:ss.mmm>词` 供现有歌词解析逐字扫过。
String convertKwLyricx(String text) {
  final wordTag = RegExp(r'<(-?\d+),(-?\d+)(?:,-?\d+)?>');
  final out = <String>[];
  for (final line in text.split(RegExp(r'\r?\n'))) {
    if (!wordTag.hasMatch(line)) {
      out.add(line);
      continue;
    }
    final converted = line.replaceAllMapped(wordTag, (m) {
      final a = int.parse(m.group(1)!);
      final b = int.parse(m.group(2)!);
      final start = ((a + b) / 2).abs().round();
      return '<${_stamp(start)}>';
    });
    out.add(converted);
  }
  return out.join('\n');
}

String _stamp(int ms) {
  final m = ms ~/ 60000;
  final s = (ms % 60000) ~/ 1000;
  final milli = ms % 1000;
  return '${m.toString().padLeft(2, '0')}:'
      '${s.toString().padLeft(2, '0')}.'
      '${milli.toString().padLeft(3, '0')}';
}

Future<({String rawLrc, String translation})> _kwLyric(String songmid) async {
  final resp = await _request(
    'kw',
    '歌词获取',
    method: 'GET',
    url:
        'http://mlyric.kuwo.cn/mobi.s?f=web&type=lyric'
        '&lrcx=1&rid=$songmid&encode=utf8',
  );
  final base64 = platformLongText(resp['dataBase64']);
  if (base64.isEmpty) return (rawLrc: '', translation: '');
  try {
    final text = decodeKwLyricx(base64Decode(base64));
    if (text.isEmpty) return (rawLrc: '', translation: '');
    return (rawLrc: convertKwLyricx(text), translation: '');
  } catch (_) {
    return (rawLrc: '', translation: '');
  }
}

// ---------- 酷狗 kg ----------

OnlineSong? _kgSearchSong(Map<String, dynamic> item) {
  final audioId = item['Audioid'];
  final hash = _s(item['FileHash']);
  if (audioId == null || hash.isEmpty) return null;
  final types = _Types();
  void add(String type, String sizeKey, String hashKey) {
    final size = _i(item[sizeKey]);
    if (size != 0) {
      types.add(type, size: formatPlatformSize(size), hash: _s(item[hashKey]));
    }
  }

  add('128k', 'FileSize', 'FileHash');
  add('320k', 'HQFileSize', 'HQFileHash');
  add('flac', 'SQFileSize', 'SQFileHash');
  add('flac24bit', 'ResFileSize', 'ResFileHash');
  final img = _s(item['Image']).replaceAll('{size}', '400');
  final suffix = _s(item['Suffix']);
  return _song(
    platform: 'kg',
    songmid: audioId as Object,
    name: decodePlatformName(
      '${_s(item['OriSongName'])}${suffix.isEmpty ? '' : ' $suffix'}',
    ),
    singer: decodePlatformName(_singerNames(item['Singers'])),
    albumName: decodePlatformName(_s(item['AlbumName'])),
    albumId: item['AlbumID'],
    img: img,
    durationSec: _i(item['Duration']),
    types: types,
    extra: {
      'hash': hash,
      'albumAudioId': item['MixSongID'],
      '_interval': _i(item['Duration']),
    },
  );
}

OnlinePage<OnlineSong> parseKgSearch(
  Map<String, dynamic> body, {
  required int page,
  required int limit,
}) {
  if (_i(body['error_code']) != 0) throw _fail('kg', '搜索');
  final data = _map(body['data']);
  final seen = <String>{};
  final songs = <OnlineSong>[];
  for (final raw in _list(data['lists'])) {
    final item = _map(raw);
    for (final candidate in [item, ..._list(item['Grp']).map(_map)]) {
      final key = '${candidate['Audioid']}${candidate['FileHash']}';
      if (!seen.add(key)) continue;
      final song = _kgSearchSong(candidate);
      if (song != null) songs.add(song);
    }
  }
  final total = _i(data['total']);
  return OnlinePage(
    items: songs,
    isEnd: songs.isEmpty || page * limit >= total,
  );
}

Future<OnlinePage<OnlineSong>> _searchKg(
  String query,
  int page,
  int limit,
) async {
  final body = await _getJson(
    'kg',
    '搜索',
    'http://songsearch.kugou.com/song_search_v2'
        '?platform=AndroidFilter&iscorrection=1'
        '&keyword=${Uri.encodeComponent(query)}&hifiquality=0'
        '&pagesize=$limit&PrivilegeFilter=0&page=$page',
  );
  return parseKgSearch(body, page: page, limit: limit);
}

/// 酷狗歌单详情解析（m.kugou plist json 形状；
/// 落雪现行走签名接口，这里用公开 plist 接口，
/// filename 是「歌手 - 歌名」需拆分）。
List<OnlineSong> parseKgPlaylist(Map<String, dynamic> body) {
  final list = _map(_map(body['list'])['list']);
  final info = _list(list['info']);
  if (info.isEmpty) throw _fail('kg', '歌单解析');
  final songs = <OnlineSong>[];
  for (final raw in info) {
    final item = _map(raw);
    final hash = _s(item['hash']);
    if (hash.isEmpty) continue;
    final filename = decodePlatformName(_s(item['filename']));
    final splitAt = filename.indexOf(' - ');
    final singer = splitAt > 0 ? filename.substring(0, splitAt) : '';
    final name = splitAt > 0 ? filename.substring(splitAt + 3) : filename;
    final types = _Types();
    void add(String type, String sizeKey, String hashKey) {
      final size = _i(item[sizeKey]);
      if (size != 0) {
        types.add(
          type,
          size: formatPlatformSize(size),
          hash: _s(item[hashKey]),
        );
      }
    }

    add('128k', 'filesize', 'hash');
    add('320k', '320filesize', '320hash');
    add('flac', 'sqfilesize', 'sqhash');
    final cover = _s(
      _map(item['trans_param'])['union_cover'],
    ).replaceAll('{size}', '400');
    songs.add(
      _song(
        platform: 'kg',
        songmid: item['audio_id'] as Object? ?? hash,
        name: name,
        singer: singer,
        albumId: item['album_id'],
        img: cover,
        durationSec: _i(item['duration']),
        types: types,
        extra: {
          'hash': hash,
          'albumAudioId': item['album_audio_id'],
          '_interval': _i(item['duration']),
        },
      ),
    );
  }
  return songs;
}

Future<({List<OnlineSong> items, bool complete})> _kgPlaylist(String id) async {
  // plist 接口每页 10 首，分页拉完（上限 100 页）。
  final songs = <OnlineSong>[];
  for (var page = 1; page <= 100; page++) {
    final Map<String, dynamic> body;
    try {
      body = await _getJson(
        'kg',
        '歌单解析',
        'https://m.kugou.com/plist/list/$id/?json=true&page=$page',
      );
    } catch (_) {
      if (songs.isEmpty) rethrow;
      return (items: songs, complete: false);
    }
    final total = _i(_map(_map(body['list'])['list'])['total']);
    // 后页空 info：已拉部分保留。total 说还有更多
    // 才标不完整，否则空页就是末页信号。
    final info = _list(_map(_map(body['list'])['list'])['info']);
    if (info.isEmpty && songs.isNotEmpty) {
      return (items: songs, complete: total <= 0 || songs.length >= total);
    }
    final List<OnlineSong> items;
    try {
      items = parseKgPlaylist(body);
    } catch (_) {
      if (songs.isEmpty) rethrow;
      return (items: songs, complete: false);
    }
    songs.addAll(items);
    if (playlistPageIsEnd(
      itemCount: info.length,
      pageSize: 10,
      fetched: songs.length,
      total: total,
    )) {
      return (items: songs, complete: true);
    }
  }
  return (items: songs, complete: false);
}

/// 酷狗 KRC 解码：base64 去头 4 字节 + 固定密钥异或
/// + zlib inflate（落雪 lyricUtils/kg 同算法）。
String decodeKgKrc(String content) {
  final raw = base64Decode(content);
  if (raw.length <= 4) return '';
  const key = [
    0x40,
    0x47,
    0x61,
    0x77,
    0x5e,
    0x32,
    0x74,
    0x47,
    0x51,
    0x36,
    0x31,
    0x2d,
    0xce,
    0xd2,
    0x6e,
    0x69,
  ];
  final body = [
    for (var i = 4; i < raw.length; i++) raw[i] ^ key[(i - 4) % 16],
  ];
  return utf8.decode(
    PluginHost.zlibTransform('inflate', body, maxOutput: 4 * 1024 * 1024),
    allowMalformed: true,
  );
}

/// KRC 明文 [行开始ms,行时长]<词偏移,词时长,0>词
/// 转增强型 LRC，译文 language 段一并抽出。
({String rawLrc, String translation}) convertKgKrc(String text) {
  var body = text.replaceAll('\r', '');
  body = body.replaceFirst(RegExp(r'^.*\[id:\$\w+\]\n'), '');
  var translationLines = <String>[];
  final langMatch = RegExp(r'\[language:([\w=\\/+-]+)\]').firstMatch(body);
  if (langMatch != null) {
    body = body.replaceFirst(RegExp(r'\[language:[\w=\\/+-]+\]\n?'), '');
    try {
      final json = jsonDecode(utf8.decode(base64Decode(langMatch.group(1)!)));
      for (final item in _list(_map(json)['content'])) {
        if (_i(_map(item)['type']) == 1) {
          translationLines = [
            for (final line in _list(_map(item)['lyricContent']))
              _list(line).join(),
          ];
        }
      }
    } catch (_) {
      translationLines = [];
    }
  }
  final lineTag = RegExp(r'^\[(\d+),\d+\]');
  final wordTag = RegExp(r'<(\d+),(\d+)(?:,\d+)?>');
  final out = <String>[];
  final transOut = <String>[];
  var index = 0;
  for (final line in body.split('\n')) {
    final m = lineTag.firstMatch(line.trim());
    if (m == null) {
      if (line.trim().isNotEmpty) out.add(line.trim());
      continue;
    }
    final startMs = int.parse(m.group(1)!);
    final words = line.trim().substring(m.end).replaceAllMapped(wordTag, (wm) {
      final offset = int.parse(wm.group(1)!);
      return '<${_stamp(startMs + offset)}>';
    });
    out.add('[${_stamp(startMs)}]$words');
    if (index < translationLines.length &&
        translationLines[index].trim().isNotEmpty) {
      transOut.add('[${_stamp(startMs)}]${translationLines[index].trim()}');
    }
    index++;
  }
  return (rawLrc: out.join('\n'), translation: transOut.join('\n'));
}

Future<({String rawLrc, String translation})> _kgLyric(OnlineSong song) async {
  final hash = _s(song.raw['hash']);
  if (hash.isEmpty) return (rawLrc: '', translation: '');
  const headers = {
    'KG-RC': '1',
    'KG-THash': 'expand_search_manager.cpp:852736169:451',
    'User-Agent': 'KuGou2012-9020-ExpandSearchManager',
  };
  final keyword = '${song.artist} - ${song.title}';
  final search = await _getJson(
    'kg',
    '歌词获取',
    'http://lyrics.kugou.com/search?ver=1&man=yes&client=pc'
        '&keyword=${Uri.encodeComponent(keyword)}&hash=$hash'
        '&timelength=${song.durationMs}&lrctxt=1',
    headers: headers,
  );
  final candidates = _list(search['candidates']);
  if (candidates.isEmpty) return (rawLrc: '', translation: '');
  final info = _map(candidates.first);
  final fmt = (_i(info['krctype']) == 1 && _i(info['contenttype']) != 1)
      ? 'krc'
      : 'lrc';
  final download = await _getJson(
    'kg',
    '歌词获取',
    'http://lyrics.kugou.com/download?ver=1&client=pc'
        '&id=${info['id']}&accesskey=${info['accesskey']}'
        '&fmt=$fmt&charset=utf8',
    headers: headers,
  );
  final content = platformLongText(download['content']);
  if (content.isEmpty) return (rawLrc: '', translation: '');
  try {
    if (_s(download['fmt']) == 'krc') {
      return convertKgKrc(decodeKgKrc(content));
    }
    return (
      rawLrc: utf8.decode(base64Decode(content), allowMalformed: true),
      translation: '',
    );
  } catch (_) {
    return (rawLrc: '', translation: '');
  }
}

// ---------- 咪咕 mg ----------

/// 咪咕搜索签名（落雪 mg/musicSearch createSignature）。
({String sign, String deviceId}) mgSignature(String time, String keyword) {
  const deviceId = '963B7AA0D21511ED807EE5846EC87D20';
  final sign = md5
      .convert(
        utf8.encode(
          '$keyword'
          '6cdc72a439cef99a3418d2a78aa28c73'
          'yyapp2d16148780a1dcc7408e06336b98cfd50'
          '$deviceId$time',
        ),
      )
      .toString();
  return (sign: sign, deviceId: deviceId);
}

_Types _mgTypes(Object? audioFormats) {
  final types = _Types();
  for (final raw in _list(audioFormats)) {
    final format = _map(raw);
    final sizeRaw = format['asize'] ?? format['isize'] ?? format['size'];
    final size = _i(sizeRaw);
    final sizeText = size > 0 ? formatPlatformSize(size) : null;
    switch (_s(format['formatType'])) {
      case 'PQ':
        types.add('128k', size: sizeText);
      case 'HQ':
        types.add('320k', size: sizeText);
      case 'SQ':
        types.add('flac', size: sizeText);
      case 'ZQ':
      case 'ZQ24':
        types.add('flac24bit', size: sizeText);
    }
  }
  const order = ['128k', '320k', 'flac', 'flac24bit'];
  types.list.sort(
    (a, b) => order.indexOf('${a['type']}') - order.indexOf('${b['type']}'),
  );
  return types;
}

String _mgImg(Map<String, dynamic> item) {
  var img = _s(item['img3']).isNotEmpty
      ? _s(item['img3'])
      : _s(item['img2']).isNotEmpty
      ? _s(item['img2'])
      : _s(item['img1']);
  if (img.isNotEmpty && !img.startsWith('http')) {
    img = 'http://d.musicapp.migu.cn$img';
  }
  return img;
}

OnlineSong? _mgSong(Map<String, dynamic> data, {bool playlist = false}) {
  final songId = _s(data['songId']);
  if (songId.isEmpty) return null;
  return _song(
    platform: 'mg',
    songmid: songId,
    name: decodePlatformName(_s(playlist ? data['songName'] : data['name'])),
    singer: _singerNames(data['singerList']),
    albumName: decodePlatformName(_s(data['album'])),
    albumId: data['albumId'],
    img: _mgImg(data),
    durationSec: _i(data['duration']),
    types: _mgTypes(data['audioFormats']),
    extra: {
      'copyrightId': _s(data['copyrightId']),
      'lrcUrl': _s(data['lrcUrl']),
      'mrcUrl': _s(data['mrcUrl'] ?? data['mrcurl']),
      'trcUrl': _s(data['trcUrl']),
    },
  );
}

OnlinePage<OnlineSong> parseMgSearch(
  Map<String, dynamic> body, {
  required int page,
  required int limit,
}) {
  if (_s(body['code']) != '000000') throw _fail('mg', '搜索');
  final data = _map(body['songResultData']);
  final seen = <String>{};
  final songs = <OnlineSong>[];
  for (final group in _list(data['resultList'])) {
    for (final raw in _list(group)) {
      final item = _map(raw);
      final copyrightId = _s(item['copyrightId']);
      if (copyrightId.isEmpty || !seen.add(copyrightId)) continue;
      final song = _mgSong(item);
      if (song != null) songs.add(song);
    }
  }
  final total = _i(data['totalCount']);
  return OnlinePage(
    items: songs,
    isEnd: songs.isEmpty || page * limit >= total,
  );
}

Future<OnlinePage<OnlineSong>> _searchMg(
  String query,
  int page,
  int limit,
) async {
  final time = '${DateTime.now().millisecondsSinceEpoch}';
  final signData = mgSignature(time, query);
  final body = await _getJson(
    'mg',
    '搜索',
    'https://jadeite.migu.cn/music_search/v3/search/searchAll'
        '?isCorrect=0&isCopyright=1'
        '&searchSwitch=%7B%22song%22%3A1%2C%22album%22%3A0%2C%22singer%22%3A0'
        '%2C%22tagSong%22%3A1%2C%22mvSong%22%3A0%2C%22bestShow%22%3A1'
        '%2C%22songlist%22%3A0%2C%22lyricSong%22%3A0%7D'
        '&pageSize=$limit&text=${Uri.encodeComponent(query)}'
        '&pageNo=$page&sort=0&sid=USS',
    headers: {
      'uiVersion': 'A_music_3.6.1',
      'deviceId': signData.deviceId,
      'timestamp': time,
      'sign': signData.sign,
      'channel': '0146921',
      'User-Agent':
          'Mozilla/5.0 (Linux; U; Android 11.0.0; zh-cn; MI 11 '
          'Build/OPR1.170623.032) AppleWebKit/534.30 (KHTML, like Gecko) '
          'Version/4.0 Mobile Safari/534.30',
    },
  );
  return parseMgSearch(body, page: page, limit: limit);
}

/// 咪咕歌单详情解析（MIGUM3.0 playlist/song 形状）。
List<OnlineSong> parseMgPlaylist(Map<String, dynamic> body) {
  if (_s(body['code']) != '000000') throw _fail('mg', '歌单解析');
  final seen = <String>{};
  final songs = <OnlineSong>[];
  for (final raw in _list(_map(body['data'])['songList'])) {
    final song = _mgSong(_map(raw), playlist: true);
    if (song != null && seen.add(song.onlineId)) songs.add(song);
  }
  return songs;
}

Future<({List<OnlineSong> items, bool complete})> _mgPlaylist(String id) async {
  const headers = {
    'User-Agent':
        'Mozilla/5.0 (iPhone; CPU iPhone OS 13_2_3 like Mac OS X) '
        'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/13.0.3 '
        'Mobile/15E148 Safari/604.1',
    'Referer': 'https://m.music.migu.cn/',
  };
  final songs = <OnlineSong>[];
  for (var page = 1; page <= 20; page++) {
    final Map<String, dynamic> body;
    final List<OnlineSong> items;
    try {
      body = await _getJson(
        'mg',
        '歌单解析',
        'https://app.c.nf.migu.cn/MIGUM3.0/resource/playlist/song/v2.0'
            '?pageNo=$page&pageSize=100&playlistId=$id',
        headers: headers,
      );
      items = parseMgPlaylist(body);
    } catch (_) {
      if (songs.isEmpty) rethrow;
      return (items: songs, complete: false);
    }
    songs.addAll(items);
    final total = _i(_map(body['data'])['totalCount']);
    if (items.isEmpty) {
      return (
        items: songs,
        complete: page == 1 || total <= 0 || songs.length >= total,
      );
    }
    if (playlistPageIsEnd(
      itemCount: _list(_map(body['data'])['songList']).length,
      pageSize: 100,
      fetched: songs.length,
      total: total,
    )) {
      return (items: songs, complete: true);
    }
  }
  return (items: songs, complete: false);
}

/// 榜单歌词回退挑候选：标识对上优先；标识对不上时
/// 只认歌名与歌手都完全一致且唯一的那首，防错词。
OnlineSong? pickLyricCandidate(OnlineSong song, List<OnlineSong> cands) {
  for (final c in cands) {
    final cid = _s(c.raw['copyrightId']);
    if (c.onlineId == song.onlineId ||
        (cid.isNotEmpty && cid == _s(song.raw['copyrightId']))) {
      return c;
    }
  }
  final exact = cands
      .where((c) => c.title == song.title && c.artist == song.artist)
      .toList();
  return exact.length == 1 ? exact.single : null;
}

Future<({String rawLrc, String translation})> _mgLyric(OnlineSong song) async {
  // 整行歌词走搜索结果自带 lrcUrl（逐字 mrc 需 TEA
  // 解密，暂不接）；译文 trcUrl 有则一并取。
  const headers = {
    'Referer': 'https://app.c.nf.migu.cn/',
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 5.1.1; Nexus 6 Build/LYZ28E) '
        'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/59.0.3071.115 '
        'Mobile Safari/537.36',
    'channel': '0146921',
  };
  Future<String> fetchText(String url) async {
    if (!url.startsWith('http')) return '';
    try {
      final resp = await _request(
        'mg',
        '歌词获取',
        method: 'GET',
        url: url,
        headers: headers,
      );
      return platformLongText(resp['dataText']);
    } catch (_) {
      return '';
    }
  }

  var lrcUrl = _s(song.raw['lrcUrl']);
  var trcUrl = _s(song.raw['trcUrl']);
  if (lrcUrl.isEmpty) {
    // 榜单歌不带 lrcUrl：按歌名+歌手同平台搜索回退，
    // 只认 copyrightId/onlineId 对上的那首，防错词。
    try {
      var page = await _searchMg('${song.title} ${song.artist}', 1, 20);
      var cand = pickLyricCandidate(song, page.items);
      if (cand == null) {
        page = await _searchMg(song.title, 1, 20);
        cand = pickLyricCandidate(song, page.items);
      }
      if (cand != null) {
        lrcUrl = _s(cand.raw['lrcUrl']);
        if (trcUrl.isEmpty) trcUrl = _s(cand.raw['trcUrl']);
      }
    } catch (_) {}
  }
  final rawLrc = await fetchText(lrcUrl);
  final translation = await fetchText(trcUrl);
  return (rawLrc: rawLrc, translation: translation);
}

// ---------- 对外门面 ----------

/// 内置平台歌曲搜索：platform 为 wy/tx/kw/kg/mg。
Future<OnlinePage<OnlineSong>> searchPlatformSongs(
  String platform,
  String query, {
  int page = 1,
  int limit = 30,
}) {
  return switch (platform) {
    'wy' => _searchWy(query, page, limit),
    'tx' => _searchTx(query, page, limit),
    'kw' => _searchKw(query, page, limit),
    'kg' => _searchKg(query, page, limit),
    'mg' => _searchMg(query, page, 20),
    _ => throw OnlineException('不支持的平台：$platform'),
  };
}

/// 从歌单链接抽平台歌单 id（抽不出返回 null，
/// 调用方回退插件解析或明确报错）。
String? extractPlatformPlaylistId(String platform, String url) {
  String? group(RegExp reg) => reg.firstMatch(url)?.group(1);
  return switch (platform) {
    'wy' =>
      group(RegExp(r'[?&#]id=(\d+)')) ?? group(RegExp(r'/playlist/(\d+)')),
    'tx' =>
      group(RegExp(r'/playlist/(\d+)')) ??
          group(RegExp(r'[?&#]id=(\d+)')) ??
          group(RegExp(r'disstid=(\d+)')),
    'kw' =>
      group(RegExp(r'/playlist(?:_detail)?/(\d+)')) ??
          group(RegExp(r'[?&#]pid=(\d+)')),
    'kg' =>
      group(RegExp(r'/plist/list/(\d+)')) ??
          group(RegExp(r'/special/single/(\d+)')) ??
          group(RegExp(r'/(\d+)\.html')),
    'mg' =>
      group(RegExp(r'[?&#](?:playlistId|id)=(\d+)')) ??
          group(RegExp(r'/playlist/(\d+)')),
    _ => null,
  };
}

/// 内置平台歌单详情（链接导入/加入/同步用）。
/// complete=false 表示只拉到一部分（后页失败或
/// 触上限），调用方必须明示，不能报拉完。
Future<({List<OnlineSong> items, bool complete})> platformPlaylistSongs(
  String platform,
  String playlistId,
) async {
  final result = await switch (platform) {
    'wy' => _wyPlaylist(playlistId),
    'tx' => _txPlaylist(playlistId),
    'kw' => _kwPlaylist(playlistId),
    'kg' => _kgPlaylist(playlistId),
    // mg 歌单页是榜单聚合：rank:hot / rank:new 直达榜单歌曲。
    'mg' =>
      playlistId.startsWith('rank:')
          ? browseRankSongsOf(
              'mg',
              hot: playlistId == 'rank:hot',
            ).then((items) => (items: items, complete: true))
          : _mgPlaylist(playlistId),
    _ => throw OnlineException('不支持的平台：$platform'),
  };
  if (result.items.isEmpty) {
    throw OnlineException(
      '${builtinPlatformLabel(platform)}歌单没有解析出歌曲，'
      '链接可能已失效或歌单为空',
    );
  }
  return result;
}

/// 内置平台歌词：酷我/酷狗逐字，其余整行+译文。
/// 无歌词返回空串，不抛错打断播放页。
Future<({String rawLrc, String translation})> platformLyric(
  OnlineSong song,
) async {
  final platform = builtinPlatformOf(song.sourceId);
  if (platform == null) return (rawLrc: '', translation: '');
  try {
    return await switch (platform) {
      'wy' => _wyLyric(song.onlineId),
      'tx' => _txLyric(song.onlineId),
      'kw' => _kwLyric(song.onlineId),
      'kg' => _kgLyric(song),
      'mg' => _mgLyric(song),
      _ => Future.value((rawLrc: '', translation: '')),
    };
  } catch (_) {
    return (rawLrc: '', translation: '');
  }
}

// ---------- 浏览（热门/推荐/歌手/排行） ----------
// 接口 2026-12-30 电脑逐个实测；通不了的平台抛
// OnlineException 明确说明，界面出空状态，不造假数据。
// kw 推荐歌单有免登录接口（wapi getRcmPlayList 实测通，
// 歌单详情走既有 nplserver 通路）；kw 热门歌手、mg
// 推荐歌单与热门歌手无免登录公开接口（www 歌手列表
// 返回 illegal、mg 歌单/歌手路由不支持，均实测），
// 退而用该平台榜单聚合，界面标注「榜单聚合」。

OnlinePlaylist _sheet(
  String platform,
  Object id,
  String title, {
  String img = '',
  num? playCount,
  int? songCount,
}) {
  if (title.isEmpty || title.contains('\uFFFD')) {
    AppLog.event(
      'online',
      'playlist_title_bad',
      fields: {
        'platform': platform,
        'empty': title.isEmpty,
        'len': title.length,
      },
      warn: true,
    );
  }
  return OnlinePlaylist(
    sourceId: builtinSourceId(platform),
    sourceName: builtinPlatformLabel(platform),
    onlineId: '$id',
    title: title.isEmpty ? '未命名歌单' : title,
    artworkUrl: PluginHost.validateDirectUrl(img),
    playCount: playCount,
    songCount: songCount,
    raw: {'id': id, 'title': title, 'platform': platform},
  );
}

OnlineArtist _artist(
  String platform,
  Object id,
  String name, {
  String img = '',
  int? songCount,
}) => OnlineArtist(
  sourceId: builtinSourceId(platform),
  sourceName: builtinPlatformLabel(platform),
  onlineId: '$id',
  name: name,
  artworkUrl: img.startsWith('http') ? img : null,
  songCount: songCount,
);

const _wyHeaders = {'Referer': 'https://music.163.com/'};
const _txHeaders = {'Referer': 'https://y.qq.com/'};
const _kgHeaders = {'Referer': 'https://www.kugou.com/'};
const _mgHeaders = {
  'Referer': 'http://music.migu.cn/',
  'appid': 'h5',
  'channel': '014X031',
  'platform': 'H5',
  'ua': 'Android_migu',
  'version': '6.8.8',
};

/// 酷狗排行响应取条目：https 新接口宿主已解析成
/// data 映射，老 http 接口带 KG_TAG 包裹只能解析
/// dataText 全文。全文约 86KB，绝不能过 _s 的
/// 8192 字截断（截断后 jsonDecode 必炸、两榜全挂，
/// 歌单/歌手走 _getJson 的 data 映射所以没事）。
List<dynamic> parseKgRankItems(Map<String, dynamic> resp) {
  var body = _map(resp['data']);
  if (body.isEmpty) {
    final raw = resp['dataText'];
    final text = (raw is String ? raw : '')
        .replaceAll('<!--KG_TAG_RES_START-->', '')
        .replaceAll('<!--KG_TAG_RES_END-->', '')
        .trim();
    if (text.isEmpty) return const [];
    body = _map(jsonDecode(text));
  }
  final items = _list(_map(body['songs'])['list']);
  return items.isNotEmpty ? items : _list(_map(body['data'])['info']);
}

/// 热门歌曲（各平台热歌榜前 30）。
Future<List<OnlineSong>> browseHotSongsOf(String platform) =>
    browseRankSongsOf(platform, hot: true);

/// 排行榜歌曲：hot 热歌榜 / 新歌榜。
Future<List<OnlineSong>> browseRankSongsOf(
  String platform, {
  required bool hot,
}) async {
  switch (platform) {
    case 'wy':
      final id = hot ? '3778678' : '3779629';
      final body = await _getJson(
        'wy',
        '排行榜加载',
        'https://music.163.com/api/playlist/detail?id=$id',
        headers: _wyHeaders,
      );
      final tracks = _list(_map(body['result'])['tracks']);
      final songs = [for (final t in tracks.take(50)) ?_wyDetailSong(_map(t))];
      if (songs.isEmpty) throw _fail('wy', '排行榜加载');
      return songs;
    case 'tx':
      final topid = hot ? 26 : 27;
      final body = await _getJson(
        'tx',
        '排行榜加载',
        'https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg'
            '?tpl=3&page=detail&topid=$topid&type=top&song_begin=0'
            '&song_num=30&g_tk=5381&format=json&platform=yqq.json'
            '&needNewCode=0',
        headers: _txHeaders,
      );
      final songs = <OnlineSong>[];
      for (final raw in _list(body['songlist'])) {
        final d = _map(_map(raw)['data']);
        final mid = _s(d['songmid']);
        if (mid.isEmpty) continue;
        final types = _Types()..add('128k');
        final albumMid = _s(d['albummid']);
        songs.add(
          _song(
            platform: 'tx',
            songmid: mid,
            name: decodePlatformName(_s(d['songname'])),
            singer: _singerNames(d['singer']),
            albumName: decodePlatformName(_s(d['albumname'])),
            albumId: albumMid,
            img: albumMid.isEmpty
                ? ''
                : 'https://y.gtimg.cn/music/photo_new/'
                      'T002R500x500M000$albumMid.jpg',
            durationSec: _i(d['interval']),
            types: types,
            extra: {'albumMid': albumMid, 'strMediaMid': _s(d['strMediaMid'])},
          ),
        );
      }
      if (songs.isEmpty) throw _fail('tx', '排行榜加载');
      return songs;
    case 'kw':
      final id = hot ? 16 : 17;
      final body = await _getJson(
        'kw',
        '排行榜加载',
        'http://kbangserver.kuwo.cn/ksong.s?from=pc&fmt=json&pn=0&rn=30'
            '&type=bang&data=content&id=$id&show_copyright_off=0'
            '&pcmp4=1&isbang=1',
      );
      final songs = parseKwPlaylist({
        'result': 'ok',
        'musiclist': body['musiclist'],
      });
      if (songs.isEmpty) throw _fail('kw', '排行榜加载');
      return fillKwCovers(songs);
    case 'kg':
      final rankid = hot ? 8888 : 74534;
      // 老 http 接口在部分网络下不可达：先走 https 新接口，
      // 失败再回退老接口；两边条目形状一致（songs.list /
      // data.info），解析共用下面一段。
      List<dynamic> rankItems = const [];
      Object? rankError;
      for (final url in [
        'https://m.kugou.com/rank/info/?rankid=$rankid&page=1&json=true',
        'http://mobilecdn.kugou.com/api/v3/rank/song?version=9108'
            '&ranktype=1&plat=0&pagesize=30&area_code=1&page=1'
            '&rankid=$rankid&with_res_tag=1',
      ]) {
        try {
          final resp = await _request(
            'kg',
            '排行榜加载',
            method: 'GET',
            url: url,
            headers: _kgHeaders,
          );
          rankItems = parseKgRankItems(resp);
          if (rankItems.isNotEmpty) break;
        } catch (e) {
          rankError = e;
        }
      }
      if (rankItems.isEmpty && rankError != null) throw rankError;
      final songs = <OnlineSong>[];
      for (final raw in rankItems) {
        final item = _map(raw);
        final hash = _s(item['hash']);
        if (hash.isEmpty) continue;
        final filename = decodePlatformName(_s(item['filename']));
        final at = filename.indexOf(' - ');
        // 排行条目自带各档 hash/大小，全给上：只给
        // 128k 时源只能解析低档，且与搜索页同歌的
        // musicInfo 形状不一致。
        final types = _Types();
        void addRankType(String type, String sizeKey, String hashKey) {
          final h = _s(item[hashKey]);
          if (h.isEmpty) return;
          final size = _i(item[sizeKey]);
          types.add(
            type,
            size: size == 0 ? null : formatPlatformSize(size),
            hash: h,
          );
        }

        addRankType('128k', 'filesize', 'hash');
        addRankType('320k', '320filesize', '320hash');
        addRankType('flac', 'sqfilesize', 'sqhash');
        if (types.list.isEmpty) types.add('128k', hash: hash);
        songs.add(
          _song(
            platform: 'kg',
            songmid: item['audio_id'] as Object? ?? hash,
            albumId: item['album_id'],
            name: _s(item['songname']).isNotEmpty
                ? decodePlatformName(_s(item['songname']))
                : (at > 0 ? filename.substring(at + 3) : filename),
            singer: at > 0 ? filename.substring(0, at) : '',
            albumName: decodePlatformName(_s(item['album_name'])),
            img:
                (_s(item['imgurl']).isNotEmpty
                        ? _s(item['imgurl'])
                        : _s(item['album_sizable_cover']))
                    .replaceAll('{size}', '400'),
            durationSec: _i(item['duration']),
            types: types,
            extra: {
              'hash': hash,
              'albumAudioId': item['album_audio_id'],
              '_interval': _i(item['duration']),
            },
          ),
        );
      }
      if (songs.isEmpty) throw _fail('kg', '排行榜加载');
      return songs;
    case 'mg':
      final rankId = hot ? '83048887' : '27553319';
      final body = await _getJson(
        'mg',
        '排行榜加载',
        'https://app.c.nf.migu.cn/pc/bmw/rank/rank-info/v1.0'
            '?rankId=$rankId&pageNo=1&pageSize=30',
        headers: _mgHeaders,
      );
      final songs = <OnlineSong>[];
      for (final raw in _list(_map(body['data'])['contents'])) {
        final item = _map(raw);
        final resId = _s(item['resId']);
        if (resId.isEmpty) continue;
        final types = _Types()..add('128k');
        songs.add(
          _song(
            platform: 'mg',
            songmid: resId,
            name: decodePlatformName(_s(item['txt'])),
            singer: decodePlatformName(_s(item['txt2'])),
            albumName: decodePlatformName(_s(item['txt3'])),
            img: _s(item['img']),
            types: types,
            extra: {'copyrightId': resId},
          ),
        );
      }
      if (songs.isEmpty) throw _fail('mg', '排行榜加载');
      return songs;
    default:
      throw OnlineException('不支持的平台：$platform');
  }
}

/// 热榜+新歌榜成对取：单榜失败降级为空、另一榜照常，
/// 两榜都失败才抛第一个错误（不整页陪葬）。
/// [fetch] 仅供测试注入单榜结果/失败。
Future<(List<OnlineSong>, List<OnlineSong>)> rankPairOrDegrade(
  String platform, {
  Future<List<OnlineSong>> Function(bool hot)? fetch,
}) async {
  Future<(List<OnlineSong>, Object?)> one(bool hot) async {
    try {
      final songs = fetch != null
          ? await fetch(hot)
          : await browseRankSongsOf(platform, hot: hot);
      return (songs, null);
    } catch (e) {
      return (<OnlineSong>[], e);
    }
  }

  final results = await Future.wait([one(true), one(false)]);
  if (results[0].$1.isEmpty && results[1].$1.isEmpty) {
    throw results[0].$2 ?? _fail(platform, '排行榜加载');
  }
  return (results[0].$1, results[1].$1);
}

/// 推荐歌单（mg 无免登录接口，用榜单聚合，界面标注）。
Future<List<OnlinePlaylist>> browseRecommendPlaylistsOf(String platform) async {
  switch (platform) {
    case 'wy':
      final body = await _getJson(
        'wy',
        '推荐歌单加载',
        'https://music.163.com/api/personalized/playlist?limit=30',
        headers: _wyHeaders,
      );
      return [
        for (final raw in _list(body['result']))
          _sheet(
            'wy',
            _map(raw)['id'] as Object,
            decodePlatformName(_s(_map(raw)['name'])),
            img: _s(_map(raw)['picUrl']),
            playCount: _map(raw)['playCount'] as num?,
            songCount: _i(_map(raw)['trackCount']),
          ),
      ];
    case 'tx':
      final body = await _getJson(
        'tx',
        '推荐歌单加载',
        'https://c.y.qq.com/splcloud/fcgi-bin/fcg_get_diss_by_tag.fcg'
            '?picmid=1&g_tk=5381&format=json&categoryId=10000000'
            '&sortId=5&sin=0&ein=29&platform=yqq&hostUin=0&needNewCode=0'
            '&inCharset=utf8&outCharset=utf-8',
        headers: const {'Referer': 'https://y.qq.com/portal/playlist.html'},
      );
      return [
        for (final raw in _list(_map(body['data'])['list']))
          _sheet(
            'tx',
            _map(raw)['dissid'] as Object,
            decodePlatformName(_s(_map(raw)['dissname'])),
            img: _s(_map(raw)['imgurl']),
            playCount: _map(raw)['listennum'] as num?,
          ),
      ];
    case 'kg':
      final body = await _getJson(
        'kg',
        '推荐歌单加载',
        'https://m.kugou.com/plist/index?json=true',
        headers: _kgHeaders,
      );
      final info = _list(_map(_map(body['plist'])['list'])['info']);
      return [
        for (final raw in info)
          _sheet(
            'kg',
            _map(raw)['specialid'] as Object,
            decodePlatformName(_s(_map(raw)['specialname'])),
            img: _s(_map(raw)['imgurl']).replaceAll('{size}', '400'),
            playCount: _map(raw)['playcount'] as num?,
            songCount: _i(_map(raw)['songcount']),
          ),
      ];
    case 'kw':
      final body = await _getJson(
        'kw',
        '推荐歌单加载',
        'https://wapi.kuwo.cn/api/pc/classify/playlist/getRcmPlayList'
            '?loginUid=0&loginSid=0&appUid=76039576&pn=1&rn=30&order=hot',
      );
      final list = _list(_map(body['data'])['data']);
      final sheets = [
        for (final raw in list)
          if (_s(_map(raw)['id']).isNotEmpty)
            _sheet(
              'kw',
              _s(_map(raw)['id']),
              decodePlatformName(_s(_map(raw)['name'])),
              img: _s(_map(raw)['img']),
              playCount: num.tryParse(_s(_map(raw)['listencnt'])),
              songCount: _i(_map(raw)['total']),
            ),
      ];
      if (sheets.isEmpty) throw _fail('kw', '推荐歌单加载');
      return sheets;
    case 'mg':
      // 无免登录推荐歌单接口：用热歌/新歌榜作可逛列表，
      // 标题与分区如实标注榜单聚合，不冒充推荐歌单。
      // 单榜失败降级只出另一榜，不整页报错；两榜都挂才抛。
      final ranks = await rankPairOrDegrade('mg');
      return [
        if (ranks.$1.isNotEmpty)
          _sheet(
            'mg',
            'rank:hot',
            '热歌榜',
            img: ranks.$1.firstOrNull?.artworkUrl ?? '',
            songCount: ranks.$1.length,
          ),
        if (ranks.$2.isNotEmpty)
          _sheet(
            'mg',
            'rank:new',
            '新歌榜',
            img: ranks.$2.firstOrNull?.artworkUrl ?? '',
            songCount: ranks.$2.length,
          ),
      ];
    default:
      throw OnlineException(
        '${builtinPlatformLabel(platform)}暂无可用的推荐歌单接口，'
        '可切换其他平台浏览，或用搜索找歌',
      );
  }
}

/// 榜单歌曲聚合歌手（纯逻辑可测）：按歌手名拆分去重，
/// 榜单内出现次数多者在前、同次数按首次出现顺序；
/// 头像借该歌手第一首歌的封面。id 用歌手名，点开走
/// 按名搜索（与无歌手接口平台的既有回退一致）。
List<OnlineArtist> aggregateArtistsFromSongs(
  String platform,
  List<OnlineSong> songs, {
  int limit = 30,
}) {
  final order = <String, int>{};
  final counts = <String, int>{};
  final covers = <String, String>{};
  for (final song in songs) {
    for (final name in song.artist.split(RegExp(r'[、&/]'))) {
      final n = name.trim();
      if (n.isEmpty) continue;
      order.putIfAbsent(n, () => order.length);
      counts[n] = (counts[n] ?? 0) + 1;
      final img = song.artworkUrl ?? '';
      if (img.isNotEmpty) covers.putIfAbsent(n, () => img);
    }
  }
  final names = order.keys.toList()
    ..sort((a, b) {
      final byCount = counts[b]!.compareTo(counts[a]!);
      return byCount != 0 ? byCount : order[a]!.compareTo(order[b]!);
    });
  return [
    for (final n in names.take(limit))
      _artist(platform, n, n, img: covers[n] ?? ''),
  ];
}

/// 热门歌手（kw/mg 无免登录接口，用榜单聚合，界面标注）。
Future<List<OnlineArtist>> browseHotArtistsOf(String platform) async {
  switch (platform) {
    case 'wy':
      final body = await _getJson(
        'wy',
        '热门歌手加载',
        'https://music.163.com/api/artist/list'
            '?type=-1&area=-1&initial=-1&offset=0&limit=30',
        headers: _wyHeaders,
      );
      return [
        for (final raw in _list(body['artists']))
          _artist(
            'wy',
            _map(raw)['id'] as Object,
            decodePlatformName(_s(_map(raw)['name'])),
            img: _s(_map(raw)['picUrl']),
            songCount: _i(_map(raw)['musicSize']),
          ),
      ];
    case 'tx':
      final body = await _postJson(
        'tx',
        '热门歌手加载',
        'https://u.y.qq.com/cgi-bin/musicu.fcg',
        {
          'comm': {'ct': 19, 'cv': 1859, 'uin': '0'},
          'singerList': {
            'module': 'Music.SingerListServer',
            'method': 'get_singer_list',
            'param': {
              'area': -100,
              'sex': -100,
              'genre': -100,
              'index': -100,
              'sin': 0,
              'cur_page': 1,
            },
          },
        },
        headers: _txHeaders,
      );
      final list = _list(_map(_map(body['singerList'])['data'])['singerlist']);
      return [
        for (final raw in list.take(30))
          _artist(
            'tx',
            _s(_map(raw)['singer_mid']),
            decodePlatformName(_s(_map(raw)['singer_name'])),
            img: _s(_map(raw)['singer_pic']),
          ),
      ];
    case 'kg':
      final body = await _getJson(
        'kg',
        '热门歌手加载',
        'http://mobilecdnbj.kugou.com/api/v5/singer/list?version=9108'
            '&showtype=1&plat=0&sextype=0&sort=1&pagesize=30&type=0'
            '&page=1&musician=0',
        headers: _kgHeaders,
      );
      return [
        for (final raw in _list(_map(body['data'])['info']))
          _artist(
            'kg',
            _map(raw)['singerid'] as Object,
            decodePlatformName(_s(_map(raw)['singername'])),
            img: _s(_map(raw)['imgurl']).replaceAll('{size}', '400'),
          ),
      ];
    case 'kw':
    case 'mg':
      final pair = await rankPairOrDegrade(platform);
      final ranks = [pair.$1, pair.$2];
      final artists = aggregateArtistsFromSongs(platform, [
        ...ranks[0],
        ...ranks[1],
      ]);
      if (artists.isEmpty) throw _fail(platform, '热门歌手加载');
      return artists;
    default:
      throw OnlineException(
        '${builtinPlatformLabel(platform)}暂无可用的热门歌手接口，'
        '可切换其他平台浏览，或用搜索找歌手',
      );
  }
}

/// 歌手歌曲：优先平台歌手接口，拿不到回退按歌手名搜索。
Future<List<OnlineSong>> browseArtistSongsOf(OnlineArtist artist) async {
  final platform = builtinPlatformOf(artist.sourceId) ?? '';
  try {
    switch (platform) {
      case 'wy':
        final body = await _getJson(
          'wy',
          '歌手歌曲加载',
          'https://music.163.com/api/artist/songs?id=${artist.onlineId}'
              '&offset=0&total=true&limit=50',
          headers: _wyHeaders,
        );
        final songs = [
          for (final t in _list(body['songs'])) ?_wyDetailSong(_map(t)),
        ];
        if (songs.isNotEmpty) return songs;
      case 'tx':
        final body = await _postJson(
          'tx',
          '歌手歌曲加载',
          'https://u.y.qq.com/cgi-bin/musicu.fcg',
          {
            'comm': {'ct': 19, 'cv': 1859, 'uin': '0'},
            'singerSongList': {
              'module': 'musichall.song_list_server',
              'method': 'GetSingerSongList',
              'param': {
                'singerMid': artist.onlineId,
                'begin': 0,
                'num': 50,
                'order': 1,
              },
            },
          },
          headers: _txHeaders,
        );
        final list = _list(
          _map(_map(body['singerSongList'])['data'])['songList'],
        );
        final songs = [
          for (final raw in list) ?_txSong(_map(_map(raw)['songInfo'])),
        ];
        if (songs.isNotEmpty) return songs;
    }
  } catch (_) {
    // 回退搜索
  }
  final page = await searchPlatformSongs(platform, artist.name, limit: 50);
  return page.items;
}

/// 平台歌单搜索（聚合歌单搜索用，单平台失败由调用方跳过）。
Future<List<OnlinePlaylist>> searchPlatformPlaylists(
  String platform,
  String query,
) async {
  switch (platform) {
    case 'wy':
      final body = await _getJson(
        'wy',
        '歌单搜索',
        'https://music.163.com/api/cloudsearch/pc'
            '?s=${Uri.encodeComponent(query)}&type=1000&offset=0'
            '&total=true&limit=30',
        headers: _wyHeaders,
      );
      return [
        for (final raw in _list(_map(body['result'])['playlists']))
          _sheet(
            'wy',
            _map(raw)['id'] as Object,
            decodePlatformName(_s(_map(raw)['name'])),
            img: _s(_map(raw)['coverImgUrl']),
            playCount: _map(raw)['playCount'] as num?,
            songCount: _i(_map(raw)['trackCount']),
          ),
      ];
    case 'kg':
      final body = await _getJson(
        'kg',
        '歌单搜索',
        'http://mobilecdn.kugou.com/api/v3/search/special'
            '?format=json&keyword=${Uri.encodeComponent(query)}'
            '&page=1&pagesize=30&showtype=1',
        headers: _kgHeaders,
      );
      return [
        for (final raw in _list(_map(body['data'])['info']))
          _sheet(
            'kg',
            _map(raw)['specialid'] as Object,
            decodePlatformName(_s(_map(raw)['specialname'])),
            img: _s(_map(raw)['imgurl']).replaceAll('{size}', '400'),
            playCount: _map(raw)['playcount'] as num?,
            songCount: _i(_map(raw)['songcount']),
          ),
      ];
    default:
      throw OnlineException('${builtinPlatformLabel(platform)}暂无歌单搜索接口');
  }
}

/// 平台歌手搜索（聚合歌手搜索用）。
Future<List<OnlineArtist>> searchPlatformArtists(
  String platform,
  String query,
) async {
  switch (platform) {
    case 'wy':
      final body = await _getJson(
        'wy',
        '歌手搜索',
        'https://music.163.com/api/cloudsearch/pc'
            '?s=${Uri.encodeComponent(query)}&type=100&offset=0'
            '&total=true&limit=30',
        headers: _wyHeaders,
      );
      return [
        for (final raw in _list(_map(body['result'])['artists']))
          _artist(
            'wy',
            _map(raw)['id'] as Object,
            decodePlatformName(_s(_map(raw)['name'])),
            img: _s(_map(raw)['picUrl']),
            songCount: _i(_map(raw)['musicSize']),
          ),
      ];
    case 'kg':
      final body = await _getJson(
        'kg',
        '歌手搜索',
        'http://mobilecdn.kugou.com/api/v3/search/singer'
            '?format=json&keyword=${Uri.encodeComponent(query)}'
            '&page=1&pagesize=30&showtype=1',
        headers: _kgHeaders,
      );
      return [
        for (final raw in _list(_map(body['data'])['info']))
          _artist(
            'kg',
            _map(raw)['singerid'] as Object,
            decodePlatformName(_s(_map(raw)['singername'])),
            img: _s(_map(raw)['imgurl']).replaceAll('{size}', '400'),
            songCount: _i(_map(raw)['songcount']),
          ),
      ];
    default:
      throw OnlineException('${builtinPlatformLabel(platform)}暂无歌手搜索接口');
  }
}
