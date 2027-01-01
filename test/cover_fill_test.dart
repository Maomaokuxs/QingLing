import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/online_models.dart';
import 'package:song_dedup/services/online/platform_search.dart';

OnlineSong _song(String id) => OnlineSong(
  sourceId: 'builtin_kw',
  sourceName: 'kw',
  onlineId: id,
  title: '歌$id',
);

void main() {
  group('封面补齐降档与时限', () {
    test('大图链接不合规时继续降档，不放弃整首', () async {
      final tried = <int>[];
      final out = await fillKwCovers(
        [_song('1')],
        fetchCoverText: (rid, size, timeout) async {
          tried.add(size);
          // 500 档返回内网地址（校验不过），300 档正常。
          return size == 500
              ? 'http://127.0.0.1/cover.jpg'
              : 'https://img.example.com/cover$size.jpg';
        },
      );
      expect(tried, [500, 300]);
      expect(out.single.artworkUrl, 'https://img.example.com/cover300.jpg');
    });

    test('三档全不合规则保持无封面', () async {
      final out = await fillKwCovers([
        _song('1'),
      ], fetchCoverText: (rid, size, timeout) async => 'not-a-url');
      expect(out.single.artworkUrl, isNull);
    });

    test('总时限到点返回已补部分，不无限等', () async {
      final out = await fillKwCovers(
        [for (var i = 0; i < 16; i++) _song('$i')],
        deadline: const Duration(milliseconds: 60),
        fetchCoverText: (rid, size, timeout) async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          return 'https://img.example.com/$rid.jpg';
        },
      );
      // 第一批 8 首在时限内补到，第二批不再发起。
      expect(out.where((s) => s.artworkUrl != null).length, 8);
    });

    test('单次请求时限不超过总时限剩余', () async {
      Duration? seen;
      await fillKwCovers(
        [_song('1')],
        deadline: const Duration(seconds: 3),
        fetchCoverText: (rid, size, timeout) async {
          seen = timeout;
          return 'https://img.example.com/a.jpg';
        },
      );
      expect(seen, isNotNull);
      expect(seen! <= const Duration(seconds: 3), isTrue);
    });
  });
}
