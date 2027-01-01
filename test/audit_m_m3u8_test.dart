import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/playlist_service.dart';
import 'package:song_dedup/services/playlist_transfer_service.dart';

void main() {
  test('M25 换行标签不拆假条目，非本地与非法路径跳过计数', () async {
    final playlist = Playlist(
      id: 'x',
      name: '歌单\n#EXTINF:1,假',
      createdAt: DateTime(2026),
      entries: const [
        PlaylistEntry(
          path: '/music/a.mp3',
          title: '真歌\n/music/fake.mp3',
          artist: '歌手\r\n#PLAYLIST:假',
          durationMs: 60000,
        ),
        PlaylistEntry(
          path: 'online://src/1',
          title: '非本地',
          sourceId: 'src',
        ),
        PlaylistEntry(path: '/music/bad\nname.mp3', title: '坏路径'),
        PlaylistEntry(path: '#comment.mp3', title: '井号路径'),
      ],
    );
    final result = PlaylistTransferService.exportM3u8Detailed(playlist);
    expect(result.exported, 1);
    expect(result.skippedNonLocal, 1);
    expect(result.skippedInvalidPath, 2);
    expect(result.content, isNot(contains('\n/music/fake.mp3')));
    expect(result.content, isNot(contains('online://')));
    final parsed = await PlaylistTransferService.parseM3u8(
      result.content,
      const [],
      fallbackName: '导入',
    );
    // 只有真歌一条（文件不存在会被跳过计数，不产生假条目）
    expect(parsed.skipped, 1);
    expect(parsed.playlists.single.entries, isEmpty);
  });
}
