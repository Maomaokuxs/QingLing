import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/pinyin_initial.dart';
import 'package:song_dedup/services/search_service.dart';

SongFile _s(String title, String artist, String album) => SongFile(
  id: title.hashCode,
  path: '/music/$title.flac',
  displayName: '$title.flac',
  title: title,
  artist: artist,
  album: album,
  durationMs: 60000,
  sizeBytes: 1,
  extension: 'flac',
);

void main() {
  final songs = [
    _s('夜色练习曲', '林小满', '微光集'),
    _s('海边信笺', '林小满', '微光集'),
    _s('樱花站台', '陈默', '春天'),
  ];

  test('拼音首字母串', () {
    expect(pinyinInitials('夜色练习曲'), 'yslxq');
    expect(pinyinInitials('林小满'), 'lxm');
    expect(pinyinInitials('Hello 世界'), 'hellosj');
  });

  test('歌名歌手专辑直搜与首字母搜', () {
    expect(SearchService.search(songs, '夜色').songs.single.title, '夜色练习曲');
    expect(SearchService.search(songs, 'yslx').songs.single.title, '夜色练习曲');
    expect(SearchService.search(songs, 'lxm').songs.length, 2);
    expect(SearchService.search(songs, '微光').songs.length, 2);
    expect(SearchService.search(songs, '不存在').isEmpty, isTrue);
  });

  test('歌手专辑聚合供标签页切换', () {
    final r = SearchService.search(songs, '林小满');
    expect(r.songs.length, 2);
    expect(r.artists.single.name, '林小满');
    expect(r.artists.single.songs.length, 2);
    final a = SearchService.search(songs, '微光集');
    expect(a.albums.single.name, '微光集');
    expect(a.albums.single.songs.length, 2);
  });

  test('空输入标签页全部歌手专辑聚合', () {
    final artists = SearchService.allGroups(songs, isAlbum: false);
    expect(artists.first.name, '林小满');
    expect(artists.first.songs.length, 2);
    final albums = SearchService.allGroups(songs, isAlbum: true);
    expect(albums.first.name, '微光集');
    expect(albums.first.songs.length, 2);
  });

  test('艺术家头像取歌曲最多专辑封面', () {
    final pool = [
      _s('甲一', '某人', '甲专辑'),
      _s('乙一', '某人', '乙专辑'),
      _s('乙二', '某人', '乙专辑'),
      _s('乙三', '某人', '乙专辑'),
      _s('散歌', '某人', ''),
    ];
    // 乙专辑 3 首最多；专辑内优先已知有封面的歌。
    expect(SearchService.artistCoverSong(pool)?.title, '乙一');
    expect(
      SearchService.artistCoverSong(
        pool,
        hasCover: (s) => s.title == '乙三',
      )?.title,
      '乙三',
    );
    expect(SearchService.artistCoverSong(const []), isNull);
  });

  test('命中高亮区间原文与首字母', () {
    expect(SearchService.highlightRanges('夜色练习曲', '色练'), [(1, 3)]);
    expect(SearchService.highlightRanges('夜色练习曲', 'slx'), [
      (1, 2),
      (2, 3),
      (3, 4),
    ]);
    expect(SearchService.highlightRanges('夜色练习曲', 'xyz'), isEmpty);
  });
}
