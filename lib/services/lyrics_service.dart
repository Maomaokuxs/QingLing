import '../models/song_file.dart';
import 'app_log.dart';
import 'native_channels.dart';

/// 一行歌词：[time] 为 null 表示无时间戳的纯文本行。
class LyricLine {
  const LyricLine(this.time, this.text);
  final Duration? time;
  final String text;
}

/// 歌词获取与 LRC 解析：同目录同名 .lrc 优先，其次内嵌歌词
/// （原生 lyricsText 读取，见 ScanChannel）。内存缓存按 path+size。
class LyricsService {
  static final _cache = <String, List<LyricLine>>{};
  static final _inflight = <String, Future<List<LyricLine>>>{};

  static Future<List<LyricLine>> load(SongFile song) {
    final key = '${song.path}|${song.sizeBytes}';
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

  /// 解析 LRC：支持一行多时间戳、[offset:±ms]、无时间戳纯文本。
  /// 有时间戳的行按时间排序；纯文本保持原序。
  static List<LyricLine> parseLrc(String text) {
    final stamp = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]');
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
      // 逐字时间戳：[00:01.000]词[00:01.200]词… 一行内多个戳且
      // 戳间有文字，整行只取首戳、文字拼接，避免同行重复多遍。
      if (matches.length > 1) {
        final segments = line.split(stamp);
        final between = segments.sublist(1, segments.length - 1);
        if (between.any((e) => e.trim().isNotEmpty)) {
          final text = segments.skip(1).join().trim();
          if (text.isEmpty) continue;
          final m = matches.first;
          final min = int.parse(m.group(1)!);
          final sec = int.parse(m.group(2)!);
          final frac = m.group(3) ?? '0';
          final ms = int.parse(frac.padRight(3, '0').substring(0, 3));
          final total = ((min * 60 + sec) * 1000 + ms - offsetMs).clamp(
            0,
            1 << 62,
          );
          timed.add(LyricLine(Duration(milliseconds: total), text));
          continue;
        }
      }
      final content = line.replaceAll(stamp, '').trim();
      if (content.isEmpty) continue;
      for (final m in matches) {
        final min = int.parse(m.group(1)!);
        final sec = int.parse(m.group(2)!);
        final frac = m.group(3) ?? '0';
        final ms = int.parse(frac.padRight(3, '0').substring(0, 3));
        final total = ((min * 60 + sec) * 1000 + ms - offsetMs).clamp(
          0,
          1 << 62,
        );
        timed.add(LyricLine(Duration(milliseconds: total), content));
      }
    }
    if (timed.isNotEmpty) {
      timed.sort((a, b) => a.time!.compareTo(b.time!));
      return timed;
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
}
