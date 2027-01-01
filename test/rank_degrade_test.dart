import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/online_models.dart';
import 'package:song_dedup/services/online/platform_search.dart';

OnlineSong _song(String id) => OnlineSong(
  sourceId: 'builtin_kg',
  sourceName: 'kg',
  onlineId: id,
  title: '歌$id',
);

void main() {
  group('排行榜单榜降级', () {
    test('热榜失败只降级热榜，新歌榜照常', () async {
      final pair = await rankPairOrDegrade(
        'kg',
        fetch: (hot) async {
          if (hot) throw const OnlineException('热榜挂了');
          return [_song('1')];
        },
      );
      expect(pair.$1, isEmpty);
      expect(pair.$2.single.onlineId, '1');
    });

    test('新歌榜失败只降级新歌榜，热榜照常', () async {
      final pair = await rankPairOrDegrade(
        'kg',
        fetch: (hot) async {
          if (!hot) throw const OnlineException('新歌榜挂了');
          return [_song('2')];
        },
      );
      expect(pair.$1.single.onlineId, '2');
      expect(pair.$2, isEmpty);
    });

    test('两榜都失败才抛错', () async {
      await expectLater(
        rankPairOrDegrade(
          'kg',
          fetch: (hot) async => throw const OnlineException('都挂了'),
        ),
        throwsA(isA<OnlineException>()),
      );
    });

    test('两榜都正常原样返回', () async {
      final pair = await rankPairOrDegrade(
        'kg',
        fetch: (hot) async => [_song(hot ? 'h' : 'n')],
      );
      expect(pair.$1.single.onlineId, 'h');
      expect(pair.$2.single.onlineId, 'n');
    });
  });

  group('酷狗排行响应解析', () {
    test('dataText 全文超 8192 字不截断', () {
      final items = [
        for (var i = 0; i < 30; i++)
          {'hash': 'H$i', 'filename': '歌手$i - 歌$i', 'pad': 'x' * 400},
      ];
      final text = jsonEncode({
        'songs': {'list': items},
      });
      expect(text.length, greaterThan(8192));
      final out = parseKgRankItems({'data': text, 'dataText': text});
      expect(out.length, 30);
    });

    test('老接口 KG_TAG 包裹走 data.info', () {
      final text =
          '<!--KG_TAG_RES_START-->${jsonEncode({
            'data': {
              'info': [
                {'hash': 'H1', 'filename': '甲 - 乙', 'pad': 'y' * 9000},
              ],
            },
          })}<!--KG_TAG_RES_END-->';
      final out = parseKgRankItems({'data': text, 'dataText': text});
      expect(out.length, 1);
    });

    test('https 接口 data 已解析映射直接取', () {
      final out = parseKgRankItems({
        'data': {
          'songs': {
            'list': [
              {'hash': 'H1'},
            ],
          },
        },
        'dataText': '',
      });
      expect(out.length, 1);
    });
  });

  test('#1 空榜分区给重试不画空白卡', () {
    final s = File('lib/screens/online_screen.dart').readAsStringSync();
    expect(s, contains('_rankSection'));
    expect(s, contains("'\$title加载失败'"));
    expect(s, contains("label: '重试'"));
  });
}
