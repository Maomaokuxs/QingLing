import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 统一日志：分级、落盘内部目录、滚动上限，release 也输出。
///
/// 纯加法：只记录，不改变任何现有行为。写入失败静默（日志本身不能
/// 把应用带崩）。同步追加，保证崩溃前最后几行也在盘上。
class AppLog {
  static const maxBytes = 1024 * 1024; // 1MB 滚动上限
  static const _fileName = 'app.log';
  static const _crashName = 'crash.log';

  static Directory? _dir;
  static int _limit = maxBytes;

  /// 测试注入目录与上限；生产走 [init]。
  static void initWithDir(Directory dir, {int limit = maxBytes}) {
    _dir = dir;
    _limit = limit;
  }

  static Future<void> init() async {
    try {
      final base = await getApplicationDocumentsDirectory();
      final dir = Directory('${base.path}/logs');
      if (!await dir.exists()) await dir.create(recursive: true);
      initWithDir(dir);
    } catch (_) {
      // 日志目录建不起来就只不落盘，不阻塞启动
    }
  }

  static File? get _file =>
      _dir == null ? null : File('${_dir!.path}/$_fileName');
  static File? get crashFile =>
      _dir == null ? null : File('${_dir!.path}/$_crashName');

  static void info(String msg, [Object? error]) =>
      _write('INFO', error == null ? msg : '$msg: $error');

  /// 标准格式事件日志：时间 [级别] [模块] 事件 k=v …。
  /// 字段值自动脱敏：完整链接只留域名，令牌类键不记值。
  static void event(
    String module,
    String event, {
    Map<String, Object?> fields = const {},
    bool warn = false,
    bool error = false,
  }) {
    final parts = <String>[];
    for (final e in fields.entries) {
      if (e.value == null) continue;
      var v = '${e.value}';
      final k = e.key.toLowerCase();
      if (k.contains('token') ||
          k.contains('cookie') ||
          k.contains('sign') ||
          k == 'title' ||
          k == 'name' ||
          k == 'song' ||
          k == 'artist' ||
          k == 'album' ||
          k == 'path' ||
          k == 'file' ||
          k == 'filename') {
        v = '<redacted>';
      } else if (v.startsWith('http://') || v.startsWith('https://')) {
        v = Uri.tryParse(v)?.host ?? '<url>';
      }
      if (v.length > 120) v = '${v.substring(0, 120)}…';
      parts.add('${e.key}=$v');
    }
    _write(
      error
          ? 'ERROR'
          : warn
          ? 'WARN'
          : 'INFO',
      '[$module] $event${parts.isEmpty ? '' : ' ${parts.join(' ')}'}',
    );
  }

  static void warn(String msg, [Object? error]) =>
      _write('WARN', error == null ? msg : '$msg: $error');
  static void error(String msg, [Object? error, StackTrace? stack]) => _write(
    'ERROR',
    '$msg${error == null ? '' : ': $error'}${stack == null ? '' : '\n$stack'}',
  );

  /// 写入层统一脱敏：自由文本也过同一道。
  /// 链接只留域名，敏感键值与绝对路径不落盘。
  static String sanitize(String msg) {
    var s = msg;
    // Bearer 先跑：键值正则会先吃掉 Bearer 只留令牌（#31/#32 旧漏网）。
    s = s.replaceAll(
      RegExp(r'(Bearer|Basic)\s+[^\s,;]+', caseSensitive: false),
      r'$1 <redacted>',
    );
    // Cookie 整段到行尾：分号分隔的后续键值不能漏。
    s = s.replaceAllMapped(
      RegExp(r'(cookie|set-cookie)(\s*[:=]\s*)[^\n]*', caseSensitive: false),
      (m) => '${m.group(1)}${m.group(2)}<redacted>',
    );
    // JSON 形敏感键："token":"…" / 'secret': '…'。
    s = s.replaceAllMapped(
      RegExp(
        r"""["']([a-z0-9_-]*(?:token|cookie|sign|password|authorization|secret|auth|session|api[-_]?key))["'](\s*:\s*)(?:["'][^"']*["']|[0-9]+(?:\.[0-9]+)?|true|false|null)""",
        caseSensitive: false,
      ),
      (m) => '"${m.group(1)}"${m.group(2)}"<redacted>"',
    );
    s = s.replaceAllMapped(
      RegExp(r'https?://[^\s)\]]+'),
      (m) => Uri.tryParse(m.group(0)!)?.host ?? '<url>',
    );
    s = s.replaceAllMapped(
      RegExp(
        r'([a-z0-9_-]*(?:token|sign|password|authorization|secret|auth|session|api[-_]?key))(\s*[:=]\s*)[^\s,;]+',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}${m.group(2)}<redacted>',
    );
    s = s.replaceAll(
      RegExp(r'(content|file)://[^\s:)\]]+'),
      '<path>',
    );
    s = s.replaceAll(
      RegExp(r'/(storage|sdcard|data/user|data/data|home|mnt|media|run/media)/(?:[^\s,;)\].]+ )*[^\s,;)\]]*\.[a-z0-9]{1,5}(?![/\w])|/(storage|sdcard|data/user|data/data|home|mnt|media|run/media)/[^\s,;)\]]+'),
      '<path>',
    );
    s = s.replaceAll(RegExp(r'songs=\[[^\]]*\]'), 'songs=<redacted>');
    s = s.replaceAll(RegExp(r'\b[0-9a-fA-F]{32,}\b'), '<redacted>');
    s = s.replaceAllMapped(
      RegExp(
        r'(title|song|artist|album|filename|file|path|name|displaytitle|displayname|歌名|歌手|专辑|文件名|路径)(\s*[:=]\s*)[^,;\]\n]+',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}${m.group(2)}<redacted>',
    );
    s = s.replaceAllMapped(
      RegExp(
        r"""["'][^"']*\.(mp3|flac|m4a|aac|ogg|opus|wav|ape|wma|lrc)["']""",
        caseSensitive: false,
      ),
      (_) => '<file>',
    );
    s = s.replaceAll(
      RegExp(
        r'[^\s:;,=]+(?: [^\s:;,=]+)*\.(mp3|flac|m4a|aac|ogg|opus|wav|ape|wma|lrc)\b',
        caseSensitive: false,
      ),
      '<file>',
    );
    return s;
  }

  static const maxLineChars = 4096;

  static void _write(String level, String rawMsg) {
    var msg = sanitize(rawMsg);
    if (msg.length > maxLineChars) {
      msg = '${msg.substring(0, maxLineChars)}…<truncated>';
    }
    final f = _file;
    if (f == null) return;
    try {
      final now = DateTime.now().toIso8601String();
      final line = '$now [$level] $msg\n';
      _rollIfNeeded(f, line.length);
      f.writeAsStringSync(line, mode: FileMode.append, flush: true);
    } catch (_) {
      // 日志写失败不影响主流程
    }
  }

  /// 超过上限时保留后一半内容（按行对齐），再继续追加。
  static void _rollIfNeeded(File f, int incoming) {
    if (!f.existsSync()) return;
    final size = f.lengthSync();
    if (size + incoming <= _limit) return;
    final keep = _limit ~/ 2;
    final bytes = f.readAsBytesSync();
    var start = bytes.length - keep;
    if (start < 0) start = 0;
    // 对齐到下一行开头，避免半行
    while (start < bytes.length && bytes[start] != 0x0A) {
      start++;
    }
    if (start < bytes.length) start++;
    f.writeAsBytesSync(bytes.sublist(start), flush: true);
  }

  /// 崩溃记录：单独文件，只保留最近一次，含版本/时间/堆栈。
  /// 下次启动不弹窗，只进诊断导出。
  static void recordCrash(String version, Object error, StackTrace stack) {
    AppLog.error('crash', error, stack);
    final f = crashFile;
    if (f == null) return;
    try {
      var text =
          '清聆崩溃记录\n'
          '版本：$version\n'
          '时间：${DateTime.now().toIso8601String()}\n'
          '错误：${sanitize('$error')}\n'
          '堆栈：\n${sanitize('$stack')}\n';
      if (text.length > maxLineChars) {
        text = '${text.substring(0, maxLineChars)}…<truncated>';
      }
      f.writeAsStringSync(text, flush: true);
    } catch (_) {}
  }

  /// 日志尾部（诊断导出用），最多 [maxChars] 字符。
  static String tail({int maxChars = 20000}) {
    final f = _file;
    if (f == null || !f.existsSync()) return '（无日志）';
    try {
      // 读出再清洗一道：旧版本落盘的行可能没过写入脱敏。
      final text = sanitize(f.readAsStringSync());
      if (text.length <= maxChars) return text;
      return text.substring(text.length - maxChars);
    } catch (_) {
      return '（日志读取失败）';
    }
  }

  static String crashText() {
    final f = crashFile;
    if (f == null || !f.existsSync()) return '（无崩溃记录）';
    try {
      return sanitize(f.readAsStringSync());
    } catch (_) {
      return '（崩溃记录读取失败）';
    }
  }
}
