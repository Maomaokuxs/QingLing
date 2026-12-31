import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/audio_scanner.dart';

Map<String, dynamic> rec(String path, {Object? duration = 210000}) => {
  'id': 1,
  'path': path,
  'displayName': path.split('/').last,
  'title': '夜曲',
  'artist': '周杰伦',
  'album': '',
  'duration': duration,
  'size': 8000000,
  'bitrate': 320000,
  'dateModified': 1700000000,
};

void main() {
  group('审计 M13/M16 扫描入口', () {
    test('脏记录逐文件兜底，不拖垮整轮', () {
      final r = AudioScanner.parseNativeSongs([
        rec('/music/a.mp3'),
        'not-a-map',
        {'path': 42},
        rec('/music/b.mp3', duration: 'oops'),
        {...rec('/music/c.mp3'), 'size': -1},
        {...rec('/music/d.mp3'), 'title': 7},
        rec('/music/e.mp3'),
      ]);
      expect(r.songs.map((s) => s.path), ['/music/a.mp3', '/music/e.mp3']);
      expect(r.failed, 5);
    });

    test('重复 path 只留第一份并计数', () {
      final r = AudioScanner.parseNativeSongs([
        rec('/music/a.mp3'),
        rec('/music/a.mp3'),
        rec('/music/b.mp3'),
      ]);
      expect(r.songs.length, 2);
      expect(r.filtered, 1);
    });

    test('时长 0 过滤；短音频按开关', () {
      final zero = AudioScanner.parseNativeSongs([
        rec('/music/a.mp3', duration: 0),
      ], includeShort: true);
      expect(zero.songs, isEmpty);
      expect(zero.filtered, 1);
      final shortOff = AudioScanner.parseNativeSongs([
        rec('/music/a.mp3', duration: 10000),
      ]);
      expect(shortOff.songs, isEmpty);
      final shortOn = AudioScanner.parseNativeSongs([
        rec('/music/a.mp3', duration: 10000),
      ], includeShort: true);
      expect(shortOn.songs.length, 1);
    });

    test('缓存记录时长 0 也过滤，缺缓存计 failed', () {
      final cached = SongFile(
        id: 1, path: '/music/a.mp3', displayName: 'a.mp3', title: '夜曲',
        artist: '周杰伦', album: '', durationMs: 0, sizeBytes: 10,
        extension: 'mp3',
      );
      final r = AudioScanner.parseNativeSongs(
        [
          {'path': '/music/a.mp3', 'cached': true},
          {'path': '/music/b.mp3', 'cached': true},
        ],
        cachedSongs: {'/music/a.mp3': cached},
        includeShort: true,
      );
      expect(r.songs, isEmpty);
      expect(r.filtered, 1);
      expect(r.failed, 1);
    });

    test('目录路径段边界：/Music 不命中 /Music2', () {
      expect(AudioScanner.isPathInDir('/Music/a.mp3', '/Music'), isTrue);
      expect(AudioScanner.isPathInDir('/Music', '/Music'), isTrue);
      expect(AudioScanner.isPathInDir('/Music2/a.mp3', '/Music'), isFalse);
      expect(AudioScanner.isPathInDir('/Music/a.mp3', '/Music/'), isTrue);
      expect(AudioScanner.isPathInDir('/a.mp3', '/'), isTrue);
      expect(AudioScanner.isPathInDir('/Music/a.mp3', ''), isFalse);
    });
  });
}
