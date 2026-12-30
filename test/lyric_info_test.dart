import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/lyrics_service.dart';

SongFile _song({String artist = '歌手', String album = '专辑'}) => SongFile(
  id: 1,
  path: '/music/a.flac',
  displayName: 'a.flac',
  title: '歌名',
  artist: artist,
  album: album,
  durationMs: 60000,
  sizeBytes: 12345,
  extension: 'flac',
);

void main() {
  test('lyricInfo 逐行原文与基础字段', () {
    final json = buildLyricInfoJson(_song(), const [
      LyricLine(Duration(seconds: 10), '第一行'),
      LyricLine(Duration(milliseconds: 20500), '第二行'),
    ]);
    final map = jsonDecode(json!) as Map<String, dynamic>;
    expect(map['songName'], '歌名');
    expect(map['artist'], '歌手');
    expect(map['album'], '专辑');
    expect(map['songId'], isNotEmpty);
    expect(map['lyric'], '[00:10.000]第一行\n[00:20.500]第二行');
    expect(map.containsKey('rawLyric'), isFalse);
    expect(map.containsKey('translation'), isFalse);
    expect(map.containsKey('roma'), isFalse);
  });

  test('lyricInfo 逐字 rawLyric 与 subs 进 translation', () {
    final json = buildLyricInfoJson(_song(), const [
      LyricLine(
        Duration(seconds: 10),
        '你好',
        words: [
          LyricWord(Duration(seconds: 10), '你'),
          LyricWord(Duration(milliseconds: 10400), '好'),
        ],
        subs: ['hello'],
      ),
      LyricLine(Duration(seconds: 12), '整行', subs: ['line', '注音']),
    ]);
    final map = jsonDecode(json!) as Map<String, dynamic>;
    // lyric 只放原文，不混译文。
    expect(map['lyric'], '[00:10.000]你好\n[00:12.000]整行');
    expect(map['rawLyric'], '[00:10.000]<00:10.000>你<00:10.400>好');
    expect(
      map['translation'],
      '[00:10.000]hello\n[00:12.000]line\n[00:12.000]注音',
    );
  });

  test('lyricInfo 无歌词返回 null，空字段省略', () {
    expect(buildLyricInfoJson(_song(), const []), isNull);
    expect(
      buildLyricInfoJson(_song(), const [LyricLine(null, '无时间戳')]),
      isNull,
    );
    final json = buildLyricInfoJson(_song(artist: '', album: ''), const [
      LyricLine(Duration(seconds: 1), '行'),
    ]);
    final map = jsonDecode(json!) as Map<String, dynamic>;
    expect(map.containsKey('artist'), isFalse);
    expect(map.containsKey('album'), isFalse);
  });

  test('lyricInfo songId 同路径稳定', () {
    const lines = [LyricLine(Duration(seconds: 1), '行')];
    final a = jsonDecode(buildLyricInfoJson(_song(), lines)!) as Map;
    final b = jsonDecode(buildLyricInfoJson(_song(), lines)!) as Map;
    expect(a['songId'], b['songId']);
  });
}
