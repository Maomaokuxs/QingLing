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
}
