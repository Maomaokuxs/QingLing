import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/loudness_service.dart';
import 'package:song_dedup/services/playlist_service.dart';
import 'package:song_dedup/services/playlist_transfer_service.dart';
import 'package:song_dedup/services/search_service.dart';

SongFile song(String path, {String title = '', String artist = ''}) => SongFile(
  id: path.hashCode.abs(),
  path: path,
  displayName: path.split('/').last,
  title: title,
  artist: artist,
  album: '',
  durationMs: 180000,
  sizeBytes: 1000,
  extension: 'mp3',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('响度增益', () {
    test('响的歌压、安静的歌抬', () {
      expect(LoudnessService.gainFor(rmsDb: -8, peakDb: -1), -10);
      expect(LoudnessService.gainFor(rmsDb: -24, peakDb: -12), 6);
    });
    test('峰值限制防削波，增益钳制', () {
      // RMS 很低但峰值贴顶：最多抬到峰值 -1dB。
      expect(LoudnessService.gainFor(rmsDb: -30, peakDb: -0.5), -0.5);
      expect(LoudnessService.gainFor(rmsDb: -40, peakDb: -30), 8);
      expect(LoudnessService.gainFor(rmsDb: -2, peakDb: 0), -12);
    });
    test('音量换算不超 1', () {
      expect(LoudnessService.volumeForGain(0), LoudnessService.baseVolume);
      expect(LoudnessService.volumeForGain(8), lessThanOrEqualTo(1));
      expect(LoudnessService.volumeForGain(-12), greaterThan(0));
    });
  });

  group('文件夹聚合', () {
    test('同名不同路径分开，副标题带完整路径', () {
      final groups = SearchService.folderGroups([
        song('/music/rock/a.mp3', title: '甲'),
        song('/music/rock/b.mp3', title: '乙'),
        song('/dl/rock/c.mp3', title: '丙'),
        song('/music/pop/d.mp3', title: '丁'),
      ]);
      expect(groups.length, 3);
      expect(groups.first.subtitle, '/music/rock');
      expect(groups.first.songs.length, 2);
      expect(groups.where((g) => g.name == 'rock').length, 2);
    });
  });

  group('歌单导入导出', () {
    final library = [
      song('/music/夜曲.mp3', title: '夜曲', artist: '周杰伦'),
      song('/music/晴天.mp3', title: '晴天', artist: '周杰伦'),
    ];

    test('M3U8 导出再导入，换路径按文件名对齐', () async {
      final playlist = Playlist(
        id: 'x',
        name: '我的歌单',
        createdAt: DateTime(2026),
        entries: [
          PlaylistEntry.fromSong(library[0]),
          const PlaylistEntry(path: '/old/不存在.mp3', title: '不存在'),
        ],
      );
      final m3u = PlaylistTransferService.exportM3u8(playlist);
      expect(m3u, contains('#PLAYLIST:我的歌单'));
      expect(m3u, contains('周杰伦 - 夜曲'));
      // 模拟换设备：路径前缀变了，文件名不变。
      final moved = m3u.replaceAll('/music/', '/storage/emulated/0/Music/');
      final parsed = await PlaylistTransferService.parseM3u8(
        moved,
        library,
        fallbackName: '导入',
      );
      expect(parsed.playlists.single.name, '我的歌单');
      expect(parsed.playlists.single.entries.single.path, '/music/夜曲.mp3');
      expect(parsed.skipped, 1);
    });

    test('JSON 全部导出导入，我喜欢并入不覆盖', () async {
      SharedPreferences.setMockInitialValues({});
      PlaylistService.resetForTest();
      await PlaylistService.load();
      await PlaylistService.toggleFavorite(library[1]);
      final incoming = [
        Playlist(
          id: PlaylistService.favoritesId,
          name: '我喜欢',
          createdAt: DateTime(2026),
          entries: [PlaylistEntry.fromSong(library[0])],
        ),
        Playlist(
          id: 'old-id',
          name: '我喜欢',
          createdAt: DateTime(2026),
          entries: [PlaylistEntry.fromSong(library[0])],
        ),
      ];
      final json = PlaylistTransferService.exportJson(incoming);
      final parsed = await PlaylistTransferService.parseJson(json, library);
      final r = await PlaylistService.importTransfer(parsed.playlists);
      expect(r.favoritesAdded, 1);
      expect(r.playlistsAdded, 1);
      // 本机收藏晴天保留，夜曲并入；同名自建加导入后缀。
      expect(PlaylistService.favorites.entries.length, 2);
      expect(
        PlaylistService.playlists.value.map((p) => p.name),
        contains('我喜欢（导入）'),
      );
    });

    test('坏文件抛 FormatException', () async {
      expect(
        () => PlaylistTransferService.parseJson('{"a":1}', library),
        throwsFormatException,
      );
      expect(
        () => PlaylistTransferService.parseM3u8(
          '#EXTM3U\n',
          library,
          fallbackName: '空',
        ),
        throwsFormatException,
      );
    });
  });
}
