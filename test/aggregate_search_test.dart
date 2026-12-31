import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/aggregate_search.dart';
import 'package:song_dedup/services/online/online_models.dart';
import 'package:song_dedup/services/online/lx_source.dart';
import 'package:song_dedup/services/online/online_service.dart';

OnlineSong s(String src, String id, String title, String artist, int sec) =>
    OnlineSong(
      sourceId: src,
      sourceName: src,
      onlineId: id,
      title: title,
      artist: artist,
      durationMs: sec * 1000,
      raw: {'id': id},
    );

void main() {
  test('聚合去重：同名同歌手时长容差内合并并保留来源', () {
    final agg = aggregateSongs([
      s('builtin_wy', '1', '晴天', '周杰伦', 269),
      s('builtin_tx', '2', '晴天', '周杰伦', 265),
      s('builtin_kw', '3', '海阔天空', 'Beyond', 326),
    ]);
    expect(agg.length, 2);
    expect(agg.first.alternatives.length, 1);
    expect(agg.first.sourceLabels.length, 2);
  });

  test('版本词不同不合并', () {
    final agg = aggregateSongs([
      s('builtin_wy', '1', '晴天', '周杰伦', 269),
      s('builtin_tx', '2', '晴天 (Live)', '周杰伦', 270),
    ]);
    expect(agg.length, 2);
  });

  test('时长差太多不合并', () {
    final agg = aggregateSongs([
      s('builtin_wy', '1', '晴天', '周杰伦', 269),
      s('builtin_tx', '2', '晴天', '周杰伦', 200),
    ]);
    expect(agg.length, 2);
  });

  test('alternatives 写入 raw 后可读回', () {
    final agg = aggregateSongs([
      s('builtin_wy', '1', '晴天', '周杰伦', 269),
      s('builtin_tx', '2', '晴天', '周杰伦', 269),
    ]).first;
    final merged = withAlternatives(agg);
    final back = alternativesOf(merged);
    expect(back.length, 1);
    expect(back.first.sourceId, 'builtin_tx');
    // 入队形态往返保留
    final restored = OnlineSong.fromSongFile(merged.toSongFile())!;
    expect(alternativesOf(restored).length, 1);
  });

  test('交错合并各平台头部优先', () {
    final out = interleaveSongs([
      [s('a', '1', '甲', '', 1), s('a', '2', '乙', '', 1)],
      [s('b', '3', '丙', '', 1)],
    ]);
    expect(out.map((e) => e.title).toList(), ['甲', '丙', '乙']);
  });

  test('音质顺序与失败分类', () {
    expect(pickLxQuality(['128k', 'flac'], 'flac'), 'flac');
    expect(pickLxQuality(['128k'], '320k'), '128k');
    expect(OnlineService.validQuality('flac'), 'flac');
    expect(OnlineService.validQuality('x'), '320k');
    expect(classifyResolveError('版权限制'), ResolveFailKind.restricted);
    expect(classifyResolveError('request timeout'), ResolveFailKind.timeout);
    expect(classifyResolveError('HTTP 503'), ResolveFailKind.backend);
  });

  test('平台选择校验：合法保持、非法回退默认', () {
    expect(OnlineService.validBrowsePlatform('kg'), 'kg');
    expect(OnlineService.validBrowsePlatform('xx'), 'kw');
    expect(OnlineService.validBrowsePlatform(null), 'kw');
  });

  test('聚合主来源无封面时借其他来源封面', () {
    const a = OnlineSong(
      sourceId: 'builtin_kw',
      sourceName: 'a',
      onlineId: '1',
      title: '晴天',
      artist: '周杰伦',
      durationMs: 269000,
    );
    const b = OnlineSong(
      sourceId: 'builtin_wy',
      sourceName: 'b',
      onlineId: '2',
      title: '晴天',
      artist: '周杰伦',
      artworkUrl: 'https://example.com/c.jpg',
      durationMs: 268000,
    );
    final merged = withAlternatives(aggregateSongs([a, b]).single);
    expect(merged.artworkUrl, 'https://example.com/c.jpg');
  });

  test('备选封顶、伪造条目与冒充来源被过滤', () {
    final many = [
      s('builtin_wy', '0', '晴天', '周杰伦', 269),
      for (var i = 1; i <= 20; i++) s('src_$i', '$i', '晴天', '周杰伦', 269),
    ];
    final agg = aggregateSongs(many).single;
    expect(agg.alternatives.length, maxAlternatives);
    // 主条目自带伪造备选不认。
    const forged = OnlineSong(
      sourceId: 'builtin_wy',
      sourceName: 'a',
      onlineId: '1',
      title: '晴天',
      raw: {
        '__alternatives': [
          {'sourceId': 'builtin_tx', 'onlineId': '9', 'title': 'x'},
        ],
      },
    );
    final merged = withAlternatives(const AggregatedSong(forged, []));
    expect(alternativesOf(merged), isEmpty);
    // 读回校验：坏形态、重复、与主条目相同、白名单外全过滤。
    const song = OnlineSong(
      sourceId: 'builtin_wy',
      sourceName: 'a',
      onlineId: '1',
      title: '晴天',
      raw: {
        '__alternatives': [
          {'sourceId': 'builtin_wy', 'onlineId': '1'},
          {'sourceId': 'bad id!', 'onlineId': '2'},
          {'sourceId': 'builtin_tx', 'onlineId': '3', 'title': 42},
          {'sourceId': 'builtin_tx', 'onlineId': '3'},
          {'sourceId': 'src_gone', 'onlineId': '4'},
          'junk',
        ],
      },
    );
    final back = alternativesOf(
      song,
      allowedSourceIds: {'builtin_wy', 'builtin_tx'},
    );
    expect(back.length, 1);
    expect(back.single.onlineId, '3');
  });
}
