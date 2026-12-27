import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/lyrics_service.dart';

void main() {
  test('LRC 时间戳解析与排序', () {
    final lines = LyricsService.parseLrc(
      '[ti:夜色练习曲]\n[00:20.50]第二行\n[00:10]第一行\n',
    );
    expect(lines.length, 2);
    expect(lines.first.text, '第一行');
    expect(lines.last.time, const Duration(milliseconds: 20500));
  });

  test('一行多时间戳与 offset', () {
    final lines = LyricsService.parseLrc('[offset:500]\n[00:10][00:30]副歌\n');
    expect(lines.length, 2);
    expect(lines.first.time, const Duration(milliseconds: 9500));
    expect(lines.last.time, const Duration(milliseconds: 29500));
  });

  test('纯文本歌词保持原序无时间', () {
    final lines = LyricsService.parseLrc('第一行\n第二行\n');
    expect(lines.map((e) => e.text), ['第一行', '第二行']);
    expect(lines.first.time, isNull);
  });

  test('逐字时间戳一行只取首戳拼接', () {
    final lines = LyricsService.parseLrc(
      '[00:01.516]1376[00:01.753] - [00:02.001]ANU\n[00:05.000]下一行\n',
    );
    expect(lines.length, 2);
    expect(lines.first.text, '1376 - ANU');
    expect(lines.first.time, const Duration(milliseconds: 1516));
  });

  test('当前行下标', () {
    final lines = LyricsService.parseLrc('[00:10]a\n[00:20]b\n[00:30]c');
    expect(LyricsService.currentIndex(lines, const Duration(seconds: 5)), -1);
    expect(LyricsService.currentIndex(lines, const Duration(seconds: 20)), 1);
    expect(LyricsService.currentIndex(lines, const Duration(seconds: 99)), 2);
  });
}
