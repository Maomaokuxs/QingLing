import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/lx_source.dart';
import 'package:song_dedup/services/online/platform_search.dart';

void main() {
  group('长文本不截断', () {
    test('歌词全文超 8192 字完整保留', () {
      final lyric = '[00:01.00]${'歌' * 20000}';
      expect(platformLongText(lyric).length, lyric.length);
    });
    test('base64 超 8192 字完整保留', () {
      final b64 = 'A' * 30000;
      expect(platformLongText(b64).length, 30000);
    });
    test('空值与非字符串', () {
      expect(platformLongText(null), '');
      expect(platformLongText(123), '123');
    });
  });

  group('同平台源尝试音质档', () {
    test('歌曲只有 128k 时不先试 320k', () {
      expect(
        lxAttemptQualities(
          preferredOrder: lxQualityOrder('320k'),
          sourceSupported: const ['128k', '320k', 'flac'],
          songTypes: const {'128k'},
        ),
        ['128k'],
      );
    });
    test('歌曲多档按偏好顺序试', () {
      expect(
        lxAttemptQualities(
          preferredOrder: lxQualityOrder('320k'),
          sourceSupported: const ['128k', '320k', 'flac'],
          songTypes: const {'128k', '320k', 'flac'},
        ),
        ['320k', '128k', 'flac'],
      );
    });
    test('歌曲没带 types 按源声明试', () {
      expect(
        lxAttemptQualities(
          preferredOrder: lxQualityOrder('320k'),
          sourceSupported: const ['128k', '320k'],
          songTypes: const {},
        ),
        ['320k', '128k'],
      );
    });
    test('lxSongTypesOf 抽 types 与 _types', () {
      expect(
        lxSongTypesOf({
          'types': [
            {'type': '128k', 'hash': 'x'},
          ],
          '_types': {'320k': {}},
        }),
        {'128k', '320k'},
      );
    });
  });
}
