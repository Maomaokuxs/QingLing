import '../models/song_file.dart';
import 'app_log.dart';
import 'native_channels.dart';

/// 逐字歌词的一个词（或字）：[time] 为该词开始唱的时间。
class LyricWord {
  const LyricWord(this.time, this.text);
  final Duration time;
  final String text;
}

/// 一行歌词：[time] 为 null 表示无时间戳的纯文本行。
/// 有逐字时间戳时 [words] 非空，[text] 为各词拼接。
/// 同时间戳的译文/注音合并进 [subs]，与原文成组高亮居中；
/// 逐字只扫原文 [text]。
class LyricLine {
  const LyricLine(
    this.time,
    this.text, {
    this.words = const [],
    this.subs = const [],
  });
  final Duration? time;
  final String text;
  final List<LyricWord> words;
  final List<String> subs;

  bool get hasWords => words.length > 1;
}

/// 歌词获取与 LRC 解析：同目录同名 .lrc 优先，其次内嵌歌词
/// （原生 lyricsText 读取，见 ScanChannel）。内存缓存按 path+size。
class LyricsService {
  static final _cache = <String, List<LyricLine>>{};
  static final _inflight = <String, Future<List<LyricLine>>>{};

  static String _keyOf(SongFile song) => '${song.path}|${song.sizeBytes}';

  /// 同步读缓存：命中直接返回（含「确认无歌词」的空列表），
  /// 未加载过返回 null。切歌/切页首帧用它，避免先闪「暂无歌词」。
  static List<LyricLine>? cached(SongFile song) => _cache[_keyOf(song)];

  /// 预取下一首歌词进缓存，切歌时首帧即可命中。
  static void prefetch(SongFile song) {
    if (cached(song) == null) load(song);
  }

  static Future<List<LyricLine>> load(SongFile song) {
    final key = _keyOf(song);
    final hit = _cache[key];
    if (hit != null) return Future.value(hit);
    return _inflight.putIfAbsent(key, () async {
      var lines = const <LyricLine>[];
      try {
        final text = await ScanChannel.channel
            .invokeMethod<String>('lyricsText', {
              'id': song.id,
              'path': song.path,
            })
            .timeout(const Duration(seconds: 15));
        if (text != null && text.trim().isNotEmpty) {
          lines = parseLrc(text);
        }
      } catch (e) {
        AppLog.warn('lyrics load failed', e);
      }
      AppLog.info('lyrics ${lines.isEmpty ? 'none' : 'ok ${lines.length}'}');
      if (_cache.length >= 100) _cache.remove(_cache.keys.first);
      _cache[key] = lines;
      _inflight.remove(key);
      return lines;
    });
  }

  static Duration _stampTime(RegExpMatch m, int offsetMs) {
    final min = int.parse(m.group(1)!);
    final sec = int.parse(m.group(2)!);
    final frac = m.group(3) ?? '0';
    final ms = int.parse(frac.padRight(3, '0').substring(0, 3));
    final total = ((min * 60 + sec) * 1000 + ms - offsetMs).clamp(0, 1 << 62);
    return Duration(milliseconds: total);
  }

  /// 解析 LRC：支持一行多时间戳、[offset:±ms]、无时间戳纯文本，
  /// 以及逐字时间戳两种写法：
  /// `[00:01.000]词[00:01.200]词…` 与增强型
  /// `[00:01.000]<00:01.000>词<00:01.200>词…`，逐字信息保留在
  /// [LyricLine.words]。有时间戳的行按时间排序；纯文本保持原序。
  static List<LyricLine> parseLrc(String text) {
    final stamp = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]');
    final angleStamp = RegExp(r'<(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?>');
    final offsetRe = RegExp(
      r'\[offset:\s*([+-]?\d+)\s*\]',
      caseSensitive: false,
    );
    final metaRe = RegExp(
      r'^\[(ti|ar|al|by|length|re|ve|offset):.*\]$',
      caseSensitive: false,
    );
    var offsetMs = 0;
    final om = offsetRe.firstMatch(text);
    if (om != null) offsetMs = int.tryParse(om.group(1)!) ?? 0;

    final timed = <LyricLine>[];
    final plain = <LyricLine>[];
    for (final raw in text.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (line.isEmpty || metaRe.hasMatch(line)) continue;
      final matches = stamp.allMatches(line).toList();
      if (matches.isEmpty) {
        plain.add(LyricLine(null, line));
        continue;
      }
      // 逐字时间戳（方括号）：[00:01.000]词[00:01.200]词… 一行内
      // 多个戳且戳间有文字，整行取首戳为行时间，逐字保留。
      if (matches.length > 1) {
        final segments = line.split(stamp);
        final between = segments.sublist(1, segments.length - 1);
        if (between.any((e) => e.trim().isNotEmpty)) {
          final words = <LyricWord>[
            for (var i = 0; i < matches.length; i++)
              if (segments[i + 1].isNotEmpty)
                LyricWord(_stampTime(matches[i], offsetMs), segments[i + 1]),
          ];
          final text = words.map((w) => w.text).join().trim();
          if (text.isEmpty) continue;
          timed.add(
            LyricLine(
              _stampTime(matches.first, offsetMs),
              text,
              words: words.length > 1 ? words : const [],
            ),
          );
          continue;
        }
      }
      var content = line.replaceAll(stamp, '').trim();
      // 逐字时间戳（尖括号，增强型 LRC）。
      final angleMatches = angleStamp.allMatches(content).toList();
      if (angleMatches.length > 1) {
        final segments = content.split(angleStamp);
        final words = <LyricWord>[
          for (var i = 0; i < angleMatches.length; i++)
            if (segments[i + 1].isNotEmpty)
              LyricWord(_stampTime(angleMatches[i], offsetMs), segments[i + 1]),
        ];
        final text = words.map((w) => w.text).join().trim();
        if (text.isEmpty) continue;
        timed.add(
          LyricLine(
            _stampTime(matches.first, offsetMs),
            text,
            words: words.length > 1 ? words : const [],
          ),
        );
        continue;
      }
      content = content.replaceAll(angleStamp, '').trim();
      if (content.isEmpty) continue;
      for (final m in matches) {
        timed.add(LyricLine(_stampTime(m, offsetMs), content));
      }
    }
    if (timed.isNotEmpty) {
      // 稳定排序保同时间戳原文/译文原序（Dart sort 不稳定）。
      final order = List.generate(timed.length, (i) => i)
        ..sort((a, b) {
          final c = timed[a].time!.compareTo(timed[b].time!);
          return c != 0 ? c : a.compareTo(b);
        });
      final sorted = [for (final i in order) timed[i]];
      // 同时间戳成组：有逐字的作原文，其余按原序进 subs。
      final grouped = <LyricLine>[];
      for (final line in sorted) {
        if (grouped.isNotEmpty && grouped.last.time == line.time) {
          final prev = grouped.removeLast();
          if (!prev.hasWords && line.hasWords) {
            grouped.add(
              LyricLine(
                line.time,
                line.text,
                words: line.words,
                subs: [prev.text, ...prev.subs],
              ),
            );
          } else {
            grouped.add(
              LyricLine(
                prev.time,
                prev.text,
                words: prev.words,
                subs: [...prev.subs, line.text],
              ),
            );
          }
        } else {
          grouped.add(line);
        }
      }
      return grouped;
    }
    return plain;
  }

  /// 当前播放位置对应的歌词行下标；无时间戳或未到首行返回 -1。
  static int currentIndex(List<LyricLine> lines, Duration pos) {
    var idx = -1;
    for (var i = 0; i < lines.length; i++) {
      final t = lines[i].time;
      if (t == null) return -1;
      if (t <= pos) {
        idx = i;
      } else {
        break;
      }
    }
    return idx;
  }

  /// 逐字行在 [pos] 时已唱到的字符比例（0~1），供高亮左→右扫过。
  /// 词内按时间线性插值；末词结束时间取下一行 [nextTime]，
  /// 无下一行时按末词开始后 2 秒估。无逐字信息返回 0。
  static double wordProgress(
    LyricLine line,
    Duration pos, {
    Duration? nextTime,
  }) {
    final words = line.words;
    if (words.length < 2) return 0;
    final totalChars = words.fold<int>(0, (sum, w) => sum + w.text.length);
    if (totalChars == 0) return 0;
    var sung = 0.0;
    for (var i = 0; i < words.length; i++) {
      final start = words[i].time;
      if (pos < start) break;
      var end = i + 1 < words.length
          ? words[i + 1].time
          : (nextTime ?? start + const Duration(seconds: 2));
      if (end <= start) end = start + const Duration(milliseconds: 200);
      if (pos >= end) {
        sung += words[i].text.length;
      } else {
        sung +=
            words[i].text.length *
            (pos - start).inMilliseconds /
            (end - start).inMilliseconds;
        break;
      }
    }
    return (sung / totalChars).clamp(0.0, 1.0);
  }
}
