import 'dart:convert';

import 'online_models.dart';
import 'plugin_host.dart';

/// 聚合搜索去重：同歌名+歌手+时长容差合成一条，
/// 版本词不同不合并；保留多来源供播放兜底。
/// 备选数量封顶、字段校验、来源标识形态校验，
/// 防伪造条目冒充其它来源混进备选。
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
const maxAlternatives = 8;
const _maxAggregateInput = 500;

bool _isValidSourceId(String id) =>
    id.isNotEmpty &&
    id.length <= 128 &&
    RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(id);

bool _isValidOnlineId(String id) =>
    id.isNotEmpty &&
    id.length <= 512 &&
    !id.codeUnits.any((u) => u < 0x20 || u == 0x7f);

List<AggregatedSong> aggregateSongs(List<OnlineSong> songs) {
  final groups = <List<OnlineSong>>[];
  for (final s in songs.take(_maxAggregateInput)) {
    if (!_isValidSourceId(s.sourceId) || !_isValidOnlineId(s.onlineId)) {
      continue;
    }
    var placed = false;
    for (final g in groups) {
      if (sameAggregatedSong(g.first, s)) {
        if (g.length <= maxAlternatives && !g.any((e) => e.path == s.path)) {
          g.add(s);
        }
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
  while (out.length < _maxAggregateInput) {
    var any = false;
    for (final list in perPlatform.take(32)) {
      if (i < list.length && out.length < _maxAggregateInput) {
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
  // 主条目自带的 __alternatives 不认（可能被伪造），
  // 只写聚合层校验过的备选。
  final cleanRaw = Map<String, dynamic>.from(p.raw)..remove('__alternatives');
  final seen = <String>{p.path};
  final alternatives = <OnlineSong>[];
  for (final a in agg.alternatives) {
    if (alternatives.length >= maxAlternatives) break;
    if (!_isValidSourceId(a.sourceId) || !_isValidOnlineId(a.onlineId)) {
      continue;
    }
    if (!seen.add(a.path)) continue;
    alternatives.add(a);
  }
  // 主来源没封面时借同组其他来源的封面，列表不空白；
  // 封面过直链校验，私网/怪形态不用。
  String? validCover(String? u) =>
      u == null ? null : PluginHost.validateDirectUrl(u);
  final cover =
      validCover(p.artworkUrl) ??
      alternatives
          .map((a) => validCover(a.artworkUrl))
          .firstWhere((u) => u != null, orElse: () => null);
  if (alternatives.isEmpty) {
    return OnlineSong(
      sourceId: p.sourceId,
      sourceName: p.sourceName,
      onlineId: p.onlineId,
      title: p.title,
      artist: p.artist,
      album: p.album,
      artworkUrl: cover,
      durationMs: p.durationMs,
      raw: {...cleanRaw, 'artwork': cover ?? '', 'img': cover ?? ''},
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
      ...cleanRaw,
      'artwork': cover ?? '',
      'img': cover ?? '',
      '__alternatives': [
        for (final a in alternatives)
          {
            'sourceId': a.sourceId,
            'sourceName': a.sourceName,
            'onlineId': a.onlineId,
            'title': a.title,
            'artist': a.artist,
            'album': a.album,
            'artworkUrl': validCover(a.artworkUrl),
            'durationMs': a.durationMs,
            'raw': Map<String, dynamic>.from(a.raw)..remove('__alternatives'),
          },
      ],
    },
  );
}

/// 读回备选：逐字段校验、数量封顶、去重、排除与
/// 主条目相同者；[allowedSourceIds] 给定时只认
/// 现存来源，防旧快照/伪造条目冒充已删来源。
List<OnlineSong> alternativesOf(
  OnlineSong song, {
  Set<String>? allowedSourceIds,
}) {
  final raw = song.raw['__alternatives'];
  if (raw is! List) return const [];
  String cap(Object? v, int max) {
    if (v is! String) return '';
    final t = v.trim();
    return t.length > max ? t.substring(0, max) : t;
  }

  final out = <OnlineSong>[];
  final seen = <String>{song.path};
  for (final e in raw) {
    if (out.length >= maxAlternatives) break;
    if (e is! Map) continue;
    final sourceId = e['sourceId'];
    final onlineId = e['onlineId'];
    if (sourceId is! String || onlineId is! String) continue;
    if (!_isValidSourceId(sourceId) || !_isValidOnlineId(onlineId)) {
      continue;
    }
    if (allowedSourceIds != null && !allowedSourceIds.contains(sourceId)) {
      continue;
    }
    final title = cap(e['title'], 500);
    var durationMs = 0;
    final duration = e['durationMs'];
    if (duration is num && duration > 0) {
      durationMs = duration.round();
      if (durationMs > 12 * 3600 * 1000) durationMs = 0;
    }
    var altRaw = const <String, dynamic>{};
    if (e['raw'] is Map) {
      final candidate = Map<String, dynamic>.from(e['raw'] as Map)
        ..remove('__alternatives');
      // 备选 raw 过大整份丢弃，只留统一字段。
      try {
        if (candidate.length <= 64 &&
            jsonEncode(candidate).length <= 64 * 1024) {
          altRaw = candidate;
        }
      } catch (_) {
        altRaw = const {};
      }
    }
    final alt = OnlineSong(
      sourceId: sourceId,
      sourceName: cap(e['sourceName'], 200),
      onlineId: onlineId,
      title: title.isEmpty ? song.title : title,
      artist: cap(e['artist'], 500),
      album: cap(e['album'], 500),
      artworkUrl: e['artworkUrl'] is String
          ? PluginHost.validateDirectUrl(e['artworkUrl'] as String)
          : null,
      durationMs: durationMs,
      raw: altRaw,
    );
    if (!seen.add(alt.path)) continue;
    out.add(alt);
  }
  return out;
}
