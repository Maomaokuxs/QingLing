import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/lrc_scanner.dart';

LrcFile _f(String path, {bool matched = false}) => LrcFile(
  id: 0,
  path: path,
  displayName: path.split('/').last,
  sizeBytes: 100,
)..hasSameNameSong = matched;

void main() {
  test('同目录同名判定：目录精确、主名不分大小写、扩展名不同', () {
    expect(
      LrcScanner.isSameNameSong(
        '/sdcard/Music/1376.lrc',
        '/sdcard/Music/1376.flac',
      ),
      isTrue,
    );
    expect(
      LrcScanner.isSameNameSong(
        '/sdcard/Music/ANU-1376.lrc',
        '/sdcard/Music/anu-1376.mp3',
      ),
      isTrue,
    );
    expect(
      LrcScanner.isSameNameSong(
        '/sdcard/Lyrics/1376.lrc',
        '/sdcard/Music/1376.flac',
      ),
      isFalse,
    );
    expect(
      LrcScanner.isSameNameSong(
        '/sdcard/Music/1376_副本.lrc',
        '/sdcard/Music/1376.flac',
      ),
      isFalse,
    );
  });

  test('默认勾选：优先保留与歌曲同名的，其余勾选', () {
    final group = [
      _f('/sdcard/Download/1376.lrc'),
      _f('/sdcard/Music/1376.lrc', matched: true),
      _f('/sdcard/Music/1376_副本.lrc'),
    ];
    expect(LrcScanner.defaultSelection(group), {
      '/sdcard/Download/1376.lrc',
      '/sdcard/Music/1376_副本.lrc',
    });
  });

  test('默认勾选：多份都与歌曲同名时都保留，只勾未匹配的', () {
    final group = [
      _f('/sdcard/Music/1376.lrc', matched: true),
      _f('/sdcard/Download/1376.lrc', matched: true),
      _f('/sdcard/Download/1376_副本.lrc'),
    ];
    expect(LrcScanner.defaultSelection(group), {
      '/sdcard/Download/1376_副本.lrc',
    });
  });

  test('默认勾选：没有同名歌曲时保留第一份', () {
    final group = [_f('/a/x.lrc'), _f('/b/x.lrc')];
    expect(LrcScanner.defaultSelection(group), {'/b/x.lrc'});
    expect(LrcScanner.defaultSelection([_f('/a/x.lrc')]), isEmpty);
  });
}
