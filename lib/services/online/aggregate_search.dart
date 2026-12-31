import 'online_models.dart';

/// 聚合搜索去重：同歌名+歌手+时长容差合成一条，
/// 版本词不同不合并；保留多平台来源供播放兜底。
class AggregatedSong {
  const AggregatedSong(this.primary, this.alternatives);
  final OnlineSong primary;
  final List<OnlineSong> alternatives;
  List<OnlineSong> get all => [primary, ...alternatives];
  List<String> get sourceLabels => {for (final s in all) s.sourceName}.toList();
}

const _versionWords = [
  'live',
  'remix',
  '伴奏',
  '翻唱',
  'demo',
  '不插电',
  '现场',
  'dj',
  'sped up',
  'slowed',
  '纯音乐',
  '钢琴版',
  '吉他版',
];

String normalizeAggText(String s) => s
    .toLowerCase()
    .replaceAll(RegExp(r'[\s\-_·・,，。:：;；!！?？\(\)（）\[\]]'), '')
    .trim();

String _versionTag(String title) {
  final t = title.toLowerCase();
  return _versionWords.where(t.contains).join('|');
}

String _baseTitle(String title) {
  var t = title;
  // 去掉括号内版本说明后比对主体，版本差异由 _versionTag 区分。
  t = t.replaceAll(RegExp(r'[\(（\[][^\)）\]]*[\)）\]]'), '');
  return normalizeAggText(t);
}

bool sameAggregatedSong(OnlineSong a, OnlineSong b) {
  if (_baseTitle(a.title) != _baseTitle(b.title)) return false;
  if (_versionTag(a.title) != _versionTag(b.title)) return false;
  final aa = normalizeAggText(a.artist);
  final ba = normalizeAggText(b.artist);
  if (aa.isNotEmpty && ba.isNotEmpty && aa != ba) {
    // 多歌手顺序/分隔差异：一方包含另一方也算同。
    if (!aa.contains(ba) && !ba.contains(aa)) return false;
  }
  if (a.durationMs > 0 && b.durationMs > 0) {
    if ((a.durationMs - b.durationMs).abs() > 8000) return false;
  }
  return true;
}

/// 输入按相关度已排序（各平台结果交错合并后传入），
/// 输出保持首次出现顺序，重复项收进 alternatives。
List<AggregatedSong> aggregateSongs(List<OnlineSong> songs) {
  final groups = <List<OnlineSong>>[];
  for (final s in songs) {
    var placed = false;
    for (final g in groups) {
      if (sameAggregatedSong(g.first, s)) {
        if (!g.any((e) => e.path == s.path)) g.add(s);
        placed = true;
        break;
      }
    }
    if (!placed) groups.add([s]);
  }
  return [for (final g in groups) AggregatedSong(g.first, g.skip(1).toList())];
}

/// 交错合并各平台结果：每平台第 i 条轮流出，
/// 保证靠前结果来自各平台头部而非单平台刷屏。
List<OnlineSong> interleaveSongs(List<List<OnlineSong>> perPlatform) {
  final out = <OnlineSong>[];
  var i = 0;
  while (true) {
    var any = false;
    for (final list in perPlatform) {
      if (i < list.length) {
        out.add(list[i]);
        any = true;
      }
    }
    if (!any) break;
    i++;
  }
  return out;
}

/// 把 alternatives 写进 primary.raw，入队/入歌单后
/// 解析失败仍能换来源（rawJson 随 SongFile 保存）。
OnlineSong withAlternatives(AggregatedSong agg) {
  final p = agg.primary;
  // 主来源没封面时借同组其他来源的封面，列表不空白。
  final cover = (p.artworkUrl != null && p.artworkUrl!.isNotEmpty)
      ? p.artworkUrl
      : agg.alternatives
            .map((a) => a.artworkUrl)
            .firstWhere((u) => u != null && u.isNotEmpty, orElse: () => null);
  if (agg.alternatives.isEmpty) {
    if (cover == p.artworkUrl) return p;
    return OnlineSong(
      sourceId: p.sourceId,
      sourceName: p.sourceName,
      onlineId: p.onlineId,
      title: p.title,
      artist: p.artist,
      album: p.album,
      artworkUrl: cover,
      durationMs: p.durationMs,
      raw: {...p.raw, 'artwork': cover ?? '', 'img': cover ?? ''},
    );
  }
  return OnlineSong(
    sourceId: p.sourceId,
    sourceName: p.sourceName,
    onlineId: p.onlineId,
    title: p.title,
    artist: p.artist,
    album: p.album,
    artworkUrl: cover,
    durationMs: p.durationMs,
    raw: {
      ...p.raw,
      'artwork': cover ?? '',
      'img': cover ?? '',
      '__alternatives': [
        for (final a in agg.alternatives)
          {
            'sourceId': a.sourceId,
            'sourceName': a.sourceName,
            'onlineId': a.onlineId,
            'title': a.title,
            'artist': a.artist,
            'album': a.album,
            'artworkUrl': a.artworkUrl,
            'durationMs': a.durationMs,
            'raw': a.raw,
          },
      ],
    },
  );
}

List<OnlineSong> alternativesOf(OnlineSong song) {
  final raw = song.raw['__alternatives'];
  if (raw is! List) return const [];
  return [
    for (final e in raw)
      if (e is Map && e['sourceId'] is String && e['onlineId'] is String)
        OnlineSong(
          sourceId: e['sourceId'] as String,
          sourceName: '${e['sourceName'] ?? ''}',
          onlineId: e['onlineId'] as String,
          title: '${e['title'] ?? song.title}',
          artist: '${e['artist'] ?? ''}',
          album: '${e['album'] ?? ''}',
          artworkUrl: e['artworkUrl'] as String?,
          durationMs: (e['durationMs'] as num?)?.toInt() ?? 0,
          raw: e['raw'] is Map
              ? Map<String, dynamic>.from(e['raw'] as Map)
              : const {},
        ),
  ];
}
