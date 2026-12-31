import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../models/song_file.dart';
import 'app_log.dart';
import 'native_channels.dart';
import 'online/online_service.dart';

/// 逐字歌词的一个词（或字）：[time] 为开始唱的时间，
/// [end] 为唱完的时间（格式带时长时才有，如 TTML/YRC/ASS）。
class LyricWord {
  const LyricWord(this.time, this.text, {this.end});
  final Duration time;
  final String text;
  final Duration? end;
}

/// 一行歌词：[time] 为 null 表示无时间戳的纯文本行。
/// 有逐字时间戳时 [words] 非空，[text] 为各词拼接。
/// 同时间戳的译文/注音合并进 [subs]，与原文成组高亮；
/// 逐字只扫原文 [text]，小字 [subs] 保持灰色不扫。
class LyricLine {
  const LyricLine(
    this.time,
    this.text, {
    this.words = const [],
    this.subs = const [],
    this.end,
  });
  final Duration? time;
  final String text;
  final List<LyricWord> words;
  final List<String> subs;
  final Duration? end;

  bool get hasWords => words.isNotEmpty;
}

/// lyricInfo 规范序列化（limczhh/LyricInfo）：媒体会话 extras
/// 里放 JSON 字符串，HyperLyric 等读它上超级岛。lyric 只放原文
/// 逐行 LRC，rawLyric 放逐字增强，subs 整体进 translation；
/// 可选字段非空才写，无带时间戳歌词返回 null（不写该字段）。
String? buildLyricInfoJson(SongFile song, List<LyricLine> lines) {
  String stamp(Duration d) {
    final ms = d.inMilliseconds;
    final m = (ms ~/ 60000).toString().padLeft(2, '0');
    final sec = ((ms % 60000) ~/ 1000).toString().padLeft(2, '0');
    final milli = (ms % 1000).toString().padLeft(3, '0');
    return '$m:$sec.$milli';
  }

  final timed = [
    for (final l in lines)
      if (l.time != null && l.text.trim().isNotEmpty) l,
  ];
  if (timed.isEmpty) return null;
  final lyric = timed.map((l) => '[${stamp(l.time!)}]${l.text}').join('\n');
  final rawLines = [
    for (final l in timed)
      if (l.hasWords)
        '[${stamp(l.time!)}]${l.words.map((w) => '<${stamp(w.time)}>${w.text}').join()}',
  ];
  final translationLines = [
    for (final l in timed)
      for (final sub in l.subs)
        if (sub.trim().isNotEmpty) '[${stamp(l.time!)}]$sub',
  ];
  return jsonEncode({
    'songName': song.title.isEmpty ? song.displayName : song.title,
    if (song.artist.isNotEmpty) 'artist': song.artist,
    if (song.album.isNotEmpty) 'album': song.album,
    'songId': sha1.convert(utf8.encode(song.path)).toString(),
    'lyric': lyric,
    if (rawLines.isNotEmpty) 'rawLyric': rawLines.join('\n'),
    if (translationLines.isNotEmpty) 'translation': translationLines.join('\n'),
  });
}

/// 歌词获取与解析：同目录歌词文件优先（.ttml/.yrc/.lrc/.ass/.srt
/// 等，见原生 lyricsText），其次内嵌歌词。内存缓存按 path+size。
/// 解析自动识别格式：LRC（含增强型逐字）、TTML、YRC、QRC/KRC
/// 明文、ASS（\k 卡拉OK）、SRT；无逐字信息时整行高亮回退。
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
        if (song.isOnline) {
          // 在线歌歌词走音源插件 getLyric，rawLrc 与译文
          // 合并成组后与本地同一套逐字渲染/lyricInfo。
          final lyric = await OnlineService.lyricOf(song);
          if (lyric.rawLrc.trim().isNotEmpty) {
            lines = mergeTranslation(
              parseLyrics(lyric.rawLrc),
              lyric.translation.trim().isEmpty
                  ? const []
                  : parseLyrics(lyric.translation),
            );
          }
        } else {
          final text = await ScanChannel.channel
              .invokeMethod<String>('lyricsText', {
                'id': song.id,
                'path': song.path,
              })
              .timeout(const Duration(seconds: 15));
          if (text != null && text.trim().isNotEmpty) {
            lines = parseLyrics(text);
          }
        }
      } catch (e) {
        AppLog.warn('lyrics load failed', e);
      }
      final wordLines = lines.where((l) => l.hasWords).length;
      AppLog.info(
        'lyrics ${lines.isEmpty ? 'none' : 'ok ${lines.length} wordLines=$wordLines'}',
      );
      // 在线歌空结果不缓存：预取时插件/网络瞬时失败或
      // 暂无歌词，缓存成「确认无歌词」后自动续播切到这首
      // 就永远暂无歌词；不缓存则切歌时预取/播放页会重试。
      // 本地歌无歌词是文件事实，照常缓存空列表防闪烁。
      if (lines.isNotEmpty || !song.isOnline) {
        if (_cache.length >= 100) _cache.remove(_cache.keys.first);
        _cache[key] = lines;
      }
      _inflight.remove(key);
      return lines;
    });
  }

  /// 译文按时间戳并入原文 subs（同戳优先，500ms 内最近兜底），
  /// 与原文成组高亮；对不上的译文行丢弃不单独成行。
  static List<LyricLine> mergeTranslation(
    List<LyricLine> lines,
    List<LyricLine> translation,
  ) {
    if (translation.isEmpty) return lines;
    final subsByTime = <int, List<String>>{};
    for (final t in translation) {
      if (t.time == null || t.text.trim().isEmpty) continue;
      subsByTime.putIfAbsent(t.time!.inMilliseconds, () => []).add(t.text);
    }
    if (subsByTime.isEmpty) return lines;
    return [
      for (final line in lines)
        if (line.time == null)
          line
        else
          LyricLine(
            line.time,
            line.text,
            words: line.words,
            end: line.end,
            subs: [
              ...line.subs,
              ...?subsByTime[line.time!.inMilliseconds],
              if (!subsByTime.containsKey(line.time!.inMilliseconds))
                ..._nearestSubs(subsByTime, line.time!.inMilliseconds),
            ],
          ),
    ];
  }

  static List<String> _nearestSubs(Map<int, List<String>> subsByTime, int ms) {
    int? best;
    var bestDiff = 501;
    for (final key in subsByTime.keys) {
      final diff = (key - ms).abs();
      if (diff < bestDiff) {
        bestDiff = diff;
        best = key;
      }
    }
    return best == null ? const [] : subsByTime[best]!;
  }

  /// 按内容自动识别格式解析。识别不了按 LRC/纯文本处理。
  static List<LyricLine> parseLyrics(String text) {
    final t = text.replaceFirst('\uFEFF', '');
    final head = t.length > 4096 ? t.substring(0, 4096) : t;
    if (head.contains('<tt') ||
        (head.contains('<p ') && head.contains('begin='))) {
      final lines = parseTtml(t);
      if (lines.isNotEmpty) return lines;
    }
    if (RegExp(r'^\[\d+,\d+\]', multiLine: true).hasMatch(head)) {
      final lines = parseYrc(t);
      if (lines.isNotEmpty) return lines;
    }
    if (head.contains('[Script Info]') ||
        RegExp(r'^Dialogue:', multiLine: true).hasMatch(head)) {
      final lines = parseAss(t);
      if (lines.isNotEmpty) return lines;
    }
    if (RegExp(r'\d{1,2}:\d{2}:\d{2}[,.]\d{1,3}\s*-->').hasMatch(head)) {
      final lines = parseSrt(t);
      if (lines.isNotEmpty) return lines;
    }
    return parseLrc(t);
  }

  static Duration _stampTime(RegExpMatch m, int offsetMs) {
    final min = int.parse(m.group(1)!);
    final sec = int.parse(m.group(2)!);
    final frac = m.group(3) ?? '0';
    final ms = int.parse(frac.padRight(3, '0').substring(0, 3));
    final total = ((min * 60 + sec) * 1000 + ms - offsetMs).clamp(0, 1 << 62);
    return Duration(milliseconds: total);
  }

  /// 时钟式时间：`1:02:03.456` / `02:03.456` / `03.456` /
  /// `3.456s` / `3456ms` / ASS 的 `0:01:02.34`。
  static Duration? _parseClock(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return null;
    if (s.endsWith('ms')) {
      final v = double.tryParse(s.substring(0, s.length - 2));
      return v == null ? null : Duration(milliseconds: v.round());
    }
    if (s.endsWith('s')) {
      final v = double.tryParse(s.substring(0, s.length - 1));
      return v == null ? null : Duration(milliseconds: (v * 1000).round());
    }
    final parts = s.split(':');
    if (parts.length > 4) return null;
    var seconds = 0.0;
    for (var i = 0; i < parts.length; i++) {
      final v = double.tryParse(parts[i].replaceAll(',', '.'));
      if (v == null) return null;
      if (i == parts.length - 1 && parts.length == 4) {
        seconds += v / 30; // TTML 帧数，按 30fps 近似
      } else {
        seconds = seconds * 60 + v;
      }
    }
    return Duration(milliseconds: (seconds * 1000).round());
  }

  static String _decodeEntities(String s) => s
      .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
        final v = int.tryParse(m.group(1)!, radix: 16);
        return v == null ? m.group(0)! : String.fromCharCode(v);
      })
      .replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
        final v = int.tryParse(m.group(1)!);
        return v == null ? m.group(0)! : String.fromCharCode(v);
      })
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&');

  /// 稳定排序 + 同时间戳成组：有逐字的作原文，其余进 subs；
  /// text 为空、只有 subs 的行（ASS 译文轨）并入同组。
  static List<LyricLine> _groupTimed(List<LyricLine> timed) {
    final order = List.generate(timed.length, (i) => i)
      ..sort((a, b) {
        final c = timed[a].time!.compareTo(timed[b].time!);
        return c != 0 ? c : a.compareTo(b);
      });
    final grouped = <LyricLine>[];
    for (final i in order) {
      final line = timed[i];
      if (grouped.isNotEmpty && grouped.last.time == line.time) {
        final prev = grouped.removeLast();
        final end = (prev.end != null && line.end != null)
            ? (prev.end! > line.end! ? prev.end : line.end)
            : (prev.end ?? line.end);
        if (prev.text.isEmpty && line.text.isNotEmpty) {
          grouped.add(
            LyricLine(
              line.time,
              line.text,
              words: line.words,
              subs: [...prev.subs, ...line.subs],
              end: end,
            ),
          );
        } else if (!prev.hasWords && line.hasWords) {
          grouped.add(
            LyricLine(
              line.time,
              line.text,
              words: line.words,
              subs: [
                if (prev.text.isNotEmpty) prev.text,
                ...prev.subs,
                ...line.subs,
              ],
              end: end,
            ),
          );
        } else {
          grouped.add(
            LyricLine(
              prev.time,
              prev.text,
              words: prev.words,
              subs: [
                ...prev.subs,
                if (line.text.isNotEmpty) line.text,
                ...line.subs,
              ],
              end: end,
            ),
          );
        }
      } else {
        grouped.add(line);
      }
    }
    // 只剩译文没有原文的组，拿第一条译文当原文显示。
    return [
      for (final l in grouped)
        if (l.text.isEmpty && l.subs.isNotEmpty)
          LyricLine(
            l.time,
            l.subs.first,
            subs: l.subs.skip(1).toList(),
            end: l.end,
          )
        else
          l,
    ].where((l) => l.text.isNotEmpty).toList();
  }

  /// 给逐字补词尾：无显式 end 时取下一词开始。
  static List<LyricWord> _fillWordEnds(List<LyricWord> words) => [
    for (var i = 0; i < words.length; i++)
      LyricWord(
        words[i].time,
        words[i].text,
        end: words[i].end ?? (i + 1 < words.length ? words[i + 1].time : null),
      ),
  ];

  /// 解析 LRC：支持一行多时间戳、[offset:±ms]、无时间戳纯文本，
  /// 以及逐字时间戳两种写法：
  /// `[00:01.000]词[00:01.200]词…` 与增强型
  /// `[00:01.000]<00:01.000>词<00:01.200>词…`（行尾空戳作词尾）。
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

    List<LyricWord> buildWords(
      List<RegExpMatch> matches,
      List<String> segments, {
      String leading = '',
      Duration? lineTime,
    }) {
      final words = <LyricWord>[];
      if (leading.isNotEmpty && lineTime != null) {
        words.add(LyricWord(lineTime, leading));
      }
      for (var i = 0; i < matches.length; i++) {
        final seg = segments[i + 1];
        final t = _stampTime(matches[i], offsetMs);
        if (seg.isEmpty) {
          // 空段戳是上一词的结束时间。
          if (words.isNotEmpty && words.last.end == null) {
            final last = words.removeLast();
            words.add(LyricWord(last.time, last.text, end: t));
          }
        } else {
          words.add(LyricWord(t, seg));
        }
      }
      return _fillWordEnds(words);
    }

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
      // 逐字时间戳（方括号）：一行内多个戳且戳间有文字。
      if (matches.length > 1) {
        final segments = line.split(stamp);
        final between = segments.sublist(1, segments.length - 1);
        if (between.any((e) => e.trim().isNotEmpty)) {
          final words = buildWords(matches, segments);
          final text = words.map((w) => w.text).join().trim();
          if (text.isEmpty) continue;
          timed.add(
            LyricLine(
              _stampTime(matches.first, offsetMs),
              text,
              words: words,
              end: words.last.end,
            ),
          );
          continue;
        }
      }
      var content = line.replaceAll(stamp, '').trim();
      // 逐字时间戳（尖括号，增强型 LRC）。
      final angleMatches = angleStamp.allMatches(content).toList();
      if (angleMatches.isNotEmpty) {
        final segments = content.split(angleStamp);
        final lineTime = _stampTime(matches.first, offsetMs);
        final words = buildWords(
          angleMatches,
          segments,
          leading: segments.first,
          lineTime: lineTime,
        );
        final text = words.map((w) => w.text).join().trim();
        if (text.isEmpty) continue;
        timed.add(LyricLine(lineTime, text, words: words, end: words.last.end));
        continue;
      }
      content = content.replaceAll(angleStamp, '').trim();
      if (content.isEmpty) continue;
      for (final m in matches) {
        timed.add(LyricLine(_stampTime(m, offsetMs), content));
      }
    }
    if (timed.isNotEmpty) return _groupTimed(timed);
    return plain;
  }

  /// TTML（Apple Music 等）：`<p begin end>` 行内
  /// `<span begin end>词</span>` 逐字；ttm:role 为
  /// x-translation/x-roman/x-bg 的 span 进 subs 小字。
  static List<LyricLine> parseTtml(String text) {
    var body = text;
    final bodyStart = body.indexOf(RegExp(r'<body\b'));
    if (bodyStart >= 0) body = body.substring(bodyStart);
    final pRe = RegExp(r'<p\b([^>]*)>(.*?)</p>', dotAll: true);
    final attrRe = RegExp(r'([\w:-]+)\s*=\s*"([^"]*)"');
    Map<String, String> attrs(String s) => {
      for (final m in attrRe.allMatches(s)) m.group(1)!: m.group(2)!,
    };
    final lines = <LyricLine>[];
    for (final pm in pRe.allMatches(body)) {
      final pAttrs = attrs(pm.group(1)!);
      final inner = pm.group(2)!;
      final lineBegin = _parseClock(pAttrs['begin'] ?? '');
      final lineEnd = _parseClock(pAttrs['end'] ?? '');

      final words = <LyricWord>[];
      final subs = <String>[];
      final plainBuf = StringBuffer();
      final subBuf = StringBuffer();
      // span 栈：(begin, end, 是否小字)
      final stack = <(Duration?, Duration?, bool)>[];
      final tagRe = RegExp(r'<(/?)([\w:-]+)([^>]*?)(/?)>');
      var pos = 0;
      void addText(String raw) {
        final s = _decodeEntities(raw);
        if (s.isEmpty) return;
        if (stack.any((e) => e.$3)) {
          subBuf.write(s);
          return;
        }
        // 找最近的带时间 span。
        (Duration?, Duration?, bool)? timedSpan;
        for (final e in stack.reversed) {
          if (e.$1 != null) {
            timedSpan = e;
            break;
          }
        }
        if (timedSpan != null) {
          if (words.isNotEmpty &&
              words.last.time == timedSpan.$1 &&
              words.last.end == timedSpan.$2) {
            final last = words.removeLast();
            words.add(LyricWord(last.time, last.text + s, end: last.end));
          } else {
            words.add(LyricWord(timedSpan.$1!, s, end: timedSpan.$2));
          }
        } else {
          plainBuf.write(s);
        }
      }

      for (final tm in tagRe.allMatches(inner)) {
        if (tm.start > pos) addText(inner.substring(pos, tm.start));
        pos = tm.end;
        final closing = tm.group(1) == '/';
        final name = tm.group(2)!;
        if (name == 'br') {
          addText(' ');
          continue;
        }
        if (name != 'span') continue;
        if (closing) {
          if (stack.isNotEmpty) stack.removeLast();
        } else if (tm.group(4) != '/') {
          final a = attrs(tm.group(3)!);
          final role = a['ttm:role'] ?? a['role'] ?? '';
          final isSub =
              role.contains('x-translation') ||
              role.contains('x-roman') ||
              role.contains('x-bg');
          stack.add((
            _parseClock(a['begin'] ?? ''),
            _parseClock(a['end'] ?? ''),
            isSub,
          ));
        }
      }
      if (pos < inner.length) addText(inner.substring(pos));

      final subText = subBuf.toString().trim();
      if (subText.isNotEmpty) subs.add(subText);
      final plainText = plainBuf.toString();
      if (words.isEmpty) {
        final text = plainText.trim();
        if (text.isEmpty || lineBegin == null) continue;
        lines.add(LyricLine(lineBegin, text, subs: subs, end: lineEnd));
      } else {
        // span 外的散字（多为词间空格）并到相邻词，保文本完整。
        final text = words.map((w) => w.text).join().trim();
        if (text.isEmpty) continue;
        lines.add(
          LyricLine(
            lineBegin ?? words.first.time,
            text,
            words: _fillWordEnds(words),
            subs: subs,
            end: lineEnd ?? words.last.end,
          ),
        );
      }
    }
    return _groupTimed(lines);
  }

  /// YRC（网易云）：`[行开始ms,行时长ms](词开始,词时长,0)词…`；
  /// 兼容 KRC 明文 `<偏移,时长,0>词` 与 QRC 明文 `词(偏移,时长)`。
  static List<LyricLine> parseYrc(String text) {
    final lineRe = RegExp(r'^\[(\d+),(\d+)\](.*)$');
    final yrcWord = RegExp(r'\((\d+),(\d+),\d+\)');
    final krcWord = RegExp(r'<(\d+),(\d+),\d+>');
    final qrcWord = RegExp(r'\((\d+),(\d+)\)');
    final lines = <LyricLine>[];
    for (final raw in text.split(RegExp(r'\r?\n'))) {
      final m = lineRe.firstMatch(raw.trim());
      if (m == null) continue;
      final start = int.parse(m.group(1)!);
      final dur = int.parse(m.group(2)!);
      final content = m.group(3)!;
      final lineTime = Duration(milliseconds: start);
      final lineEnd = dur > 0 ? Duration(milliseconds: start + dur) : null;
      var words = <LyricWord>[];
      if (yrcWord.hasMatch(content)) {
        final matches = yrcWord.allMatches(content).toList();
        final segments = content.split(yrcWord);
        for (var i = 0; i < matches.length; i++) {
          final seg = segments[i + 1];
          if (seg.isEmpty) continue;
          final ws = int.parse(matches[i].group(1)!);
          final wd = int.parse(matches[i].group(2)!);
          words.add(
            LyricWord(
              Duration(milliseconds: ws),
              seg,
              end: Duration(milliseconds: ws + wd),
            ),
          );
        }
      } else if (krcWord.hasMatch(content)) {
        final matches = krcWord.allMatches(content).toList();
        final segments = content.split(krcWord);
        for (var i = 0; i < matches.length; i++) {
          final seg = segments[i + 1];
          if (seg.isEmpty) continue;
          final ws = start + int.parse(matches[i].group(1)!);
          final wd = int.parse(matches[i].group(2)!);
          words.add(
            LyricWord(
              Duration(milliseconds: ws),
              seg,
              end: Duration(milliseconds: ws + wd),
            ),
          );
        }
      } else if (qrcWord.hasMatch(content)) {
        // QRC：词在前、(偏移,时长) 在后。
        var rest = content;
        final re = RegExp(r'^(.*?)\((\d+),(\d+)\)');
        while (rest.isNotEmpty) {
          final wm = re.firstMatch(rest);
          if (wm == null) break;
          final seg = wm.group(1)!;
          final ws = start + int.parse(wm.group(2)!);
          final wd = int.parse(wm.group(3)!);
          if (seg.isNotEmpty) {
            words.add(
              LyricWord(
                Duration(milliseconds: ws),
                seg,
                end: Duration(milliseconds: ws + wd),
              ),
            );
          }
          rest = rest.substring(wm.end);
        }
        if (words.isEmpty) words = [];
      }
      final lineText = words.isNotEmpty
          ? words.map((w) => w.text).join().trim()
          : content.trim();
      if (lineText.isEmpty) continue;
      lines.add(
        LyricLine(
          lineTime,
          lineText,
          words: _fillWordEnds(words),
          end: lineEnd,
        ),
      );
    }
    return _groupTimed(lines);
  }

  /// ASS/SSA：Dialogue 行，`{\k50}` 等卡拉OK标签给逐字时长
  /// （厘秒）；样式名含译文特征的轨进 subs。
  static List<LyricLine> parseAss(String text) {
    final lines = <LyricLine>[];
    final karaokeRe = RegExp(r'\{([^}]*)\}');
    final kRe = RegExp(r'\\[kK][fo]?(\d+)');
    for (final raw in text.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (!line.startsWith('Dialogue:')) continue;
      final fields = line.substring(9).split(',');
      if (fields.length < 10) continue;
      final start = _parseClock(fields[1]);
      final end = _parseClock(fields[2]);
      if (start == null) continue;
      final style = fields[3].trim().toLowerCase();
      final content = fields.sublist(9).join(',');
      final isSubStyle =
          style.contains('trans') ||
          style.contains('译') ||
          style.contains('中文') ||
          style.contains('roman') ||
          style.contains('注音');

      final words = <LyricWord>[];
      var cursor = start;
      var rest = content;
      var pendingDur = 0;
      while (rest.isNotEmpty) {
        final tm = karaokeRe.firstMatch(rest);
        final segEnd = tm?.start ?? rest.length;
        var seg = rest.substring(0, segEnd);
        seg = seg.replaceAll(RegExp(r'\\[Nn]'), ' ').replaceAll(r'\h', ' ');
        if (seg.isNotEmpty) {
          words.add(
            LyricWord(
              cursor,
              seg,
              end: pendingDur > 0
                  ? cursor + Duration(milliseconds: pendingDur)
                  : null,
            ),
          );
          if (pendingDur > 0) {
            cursor += Duration(milliseconds: pendingDur);
          }
          pendingDur = 0;
        }
        if (tm == null) break;
        final km = kRe.firstMatch(tm.group(1)!);
        if (km != null) pendingDur = int.parse(km.group(1)!) * 10;
        rest = rest.substring(tm.end);
      }
      final hasKaraoke = kRe.hasMatch(content);
      final lineText = words.map((w) => w.text).join().trim();
      if (lineText.isEmpty) continue;
      if (isSubStyle) {
        lines.add(LyricLine(start, '', subs: [lineText], end: end));
      } else {
        lines.add(
          LyricLine(
            start,
            lineText,
            words: hasKaraoke ? _fillWordEnds(words) : const [],
            end: end,
          ),
        );
      }
    }
    return _groupTimed(lines);
  }

  /// SRT：整行时间，第一行原文、其余行作译文小字。
  static List<LyricLine> parseSrt(String text) {
    final timeRe = RegExp(
      r'(\d{1,2}:\d{2}:\d{2}[,.]\d{1,3})\s*-->\s*(\d{1,2}:\d{2}:\d{2}[,.]\d{1,3})',
    );
    final lines = <LyricLine>[];
    for (final block in text.split(RegExp(r'\r?\n\s*\r?\n'))) {
      final rows = block
          .split(RegExp(r'\r?\n'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      final ti = rows.indexWhere((e) => timeRe.hasMatch(e));
      if (ti < 0) continue;
      final m = timeRe.firstMatch(rows[ti])!;
      final start = _parseClock(m.group(1)!);
      final end = _parseClock(m.group(2)!);
      if (start == null) continue;
      final texts = [
        for (final r in rows.skip(ti + 1))
          _decodeEntities(r.replaceAll(RegExp(r'<[^>]+>'), '')).trim(),
      ].where((e) => e.isNotEmpty).toList();
      if (texts.isEmpty) continue;
      lines.add(
        LyricLine(start, texts.first, subs: texts.skip(1).toList(), end: end),
      );
    }
    return _groupTimed(lines);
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

  /// 逐字行每个词在 [pos] 时的已唱比例（0~1，与 words 等长）。
  /// 词内按时间线性插值；词尾优先用格式自带时长，其次下一词
  /// 开始、行尾、下一行 [nextTime]，都没有按开始后 2 秒估。
  static List<double> wordFractions(
    LyricLine line,
    Duration pos, {
    Duration? nextTime,
  }) {
    final words = line.words;
    return [
      for (var i = 0; i < words.length; i++)
        () {
          final start = words[i].time;
          if (pos < start) return 0.0;
          var end =
              words[i].end ??
              (i + 1 < words.length
                  ? words[i + 1].time
                  : (line.end ??
                        nextTime ??
                        start + const Duration(seconds: 2)));
          if (end <= start) return 1.0;
          if (pos >= end) return 1.0;
          return (pos - start).inMilliseconds / (end - start).inMilliseconds;
        }(),
    ];
  }

  /// 逐字行在 [pos] 时已唱到的字符比例（0~1），供高亮扫过。
  /// 按字数（rune）加权；无逐字信息返回 0。
  static double wordProgress(
    LyricLine line,
    Duration pos, {
    Duration? nextTime,
  }) {
    final words = line.words;
    if (words.isEmpty) return 0;
    final fractions = wordFractions(line, pos, nextTime: nextTime);
    var total = 0;
    var sung = 0.0;
    for (var i = 0; i < words.length; i++) {
      final n = words[i].text.runes.length;
      total += n;
      sung += n * fractions[i];
    }
    if (total == 0) return 0;
    return (sung / total).clamp(0.0, 1.0);
  }
}
