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

  test('逐字时间戳保留逐字信息', () {
    final lines = LyricsService.parseLrc(
      '[00:01.000]夜[00:01.500]色[00:02.000]慢[00:02.500]慢\n'
      '[00:04.000]下一行\n',
    );
    expect(lines.first.hasWords, isTrue);
    expect(lines.first.text, '夜色慢慢');
    expect(lines.first.words.map((w) => w.text), ['夜', '色', '慢', '慢']);
    expect(lines.first.words[1].time, const Duration(milliseconds: 1500));
    expect(lines.last.hasWords, isFalse);
  });

  test('增强型尖括号逐字时间戳', () {
    final lines = LyricsService.parseLrc(
      '[00:01.000]<00:01.000>夜<00:01.500>色<00:02.000>慢\n',
    );
    expect(lines.length, 1);
    expect(lines.first.text, '夜色慢');
    expect(lines.first.words.length, 3);
    expect(lines.first.words.last.time, const Duration(seconds: 2));
  });

  test('逐字进度按词插值', () {
    final lines = LyricsService.parseLrc(
      '[00:01.000]夜夜[00:02.000]色色\n[00:04.000]下一行\n',
    );
    final line = lines.first;
    expect(
      LyricsService.wordProgress(line, const Duration(milliseconds: 500)),
      0,
    );
    // 首词唱到一半：2 字里唱了 1 字，占整行 1/4。
    expect(
      LyricsService.wordProgress(line, const Duration(milliseconds: 1500)),
      closeTo(0.25, 0.001),
    );
    // 末词唱到一半（结束取下一行 4 秒）：3/4。
    expect(
      LyricsService.wordProgress(
        line,
        const Duration(seconds: 3),
        nextTime: const Duration(seconds: 4),
      ),
      closeTo(0.75, 0.001),
    );
    expect(
      LyricsService.wordProgress(
        line,
        const Duration(seconds: 9),
        nextTime: const Duration(seconds: 4),
      ),
      1,
    );
    // 无逐字行返回 0。
    expect(
      LyricsService.wordProgress(lines.last, const Duration(seconds: 9)),
      0,
    );
  });

  test('当前行下标', () {
    final lines = LyricsService.parseLrc('[00:10]a\n[00:20]b\n[00:30]c');
    expect(LyricsService.currentIndex(lines, const Duration(seconds: 5)), -1);
    expect(LyricsService.currentIndex(lines, const Duration(seconds: 20)), 1);
    expect(LyricsService.currentIndex(lines, const Duration(seconds: 99)), 2);
  });
}
