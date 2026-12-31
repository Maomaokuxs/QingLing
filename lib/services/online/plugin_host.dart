import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_js_runtime/flutter_js_runtime.dart';

import '../app_log.dart';
import 'online_models.dart';

/// 把 JS 源码里的非 ASCII 字符转成 \uXXXX 转义。
///
/// flutter_js_runtime 的 evaluate 把 Dart 字符串的 length
/// （UTF-16 码元数）当作 UTF-8 字节数传给 QuickJS，
/// 脚本里中文越多截断越狠，尾部被切掉直接 SyntaxError
/// （星海源导入检查过不了就是这个）。转成纯 ASCII 后
/// 码元数等于字节数，不再截断；\uXXXX 在字符串、模板
/// 字符串、正则、标识符、注释里语义都不变。
String asciiEscapeJs(String code) {
  final buf = StringBuffer();
  for (final unit in code.codeUnits) {
    if (unit < 0x80) {
      buf.writeCharCode(unit);
    } else {
      buf.write('\\u${unit.toRadixString(16).padLeft(4, '0')}');
    }
  }
  return buf.toString();
}

/// 音源插件宿主桥（MusicFree 与落雪共用）：插件的网络与
/// zlib 都由宿主代发/代算，插件自己开不了连接、碰不到
/// 文件系统。HTTP 拦本机/局域网，响应大小封顶；
/// 插件返回一律只当数据。

class PluginHost {
  PluginHost._();

  /// 给 runtime 装上 __ql_http / __ql_zlib 两个宿主消息，
  /// 并注入安全随机种子（JS 侧据此播种 Math.random，
  /// randomBytes/盐值不走可预测的默认随机）。
  static void install(JavascriptRuntime runtime) {
    installWithBridge(runtime, (channel, args) async {
      final req = args is String
          ? jsonDecode(args) as Map<String, dynamic>
          : Map<String, dynamic>.from(args as Map);
      if (channel == '__ql_http') {
        return jsonEncode(await hostHttp(req));
      }
      final op = req['op'] as String? ?? '';
      final data = base64Decode(req['dataBase64'] as String? ?? '');
      if (data.length > 16 * 1024 * 1024) {
        return jsonEncode({'__ql_error': 'zlib 数据过大，已拒绝'});
      }
      final out = zlibTransform(op, data);
      if (out.length > 16 * 1024 * 1024) {
        return jsonEncode({'__ql_error': 'zlib 结果过大，已拒绝'});
      }
      return jsonEncode({'dataBase64': base64Encode(out)});
    });
  }

  /// 同 [install]，但宿主请求经 [bridge] 转发执行。
  /// 插件 isolate 里用：HTTP/zlib 回主 isolate 代发，
  /// 拦局域网与大小封顶口径不变。
  static void installWithBridge(
    JavascriptRuntime runtime,
    Future<String> Function(String channel, dynamic args) bridge,
  ) {
    final random = Random.secure();
    final seed = [for (var i = 0; i < 16; i++) random.nextInt(256)];
    runtime.evaluate('globalThis.__ql_random_seed = ${jsonEncode(seed)};');
    runtime.onMessage('__ql_http', (dynamic args) async {
      try {
        return await bridge('__ql_http', args);
      } catch (e) {
        return jsonEncode({'__ql_error': '网络请求失败：$e'});
      }
    });
    runtime.onMessage('__ql_zlib', (dynamic args) async {
      try {
        return await bridge('__ql_zlib', args);
      } catch (e) {
        return jsonEncode({'__ql_error': 'zlib 处理失败：$e'});
      }
    });
  }

  /// zlib 变换（Node zlib.deflate/inflate 同格式：RFC1950
  /// zlib 封装）。inflate 宽容一点：zlib 解不了再试 gzip
  /// 与 raw deflate，脚本拿到哪种都能解；deflate 恒出
  /// zlib 格式。未知操作抛错，不假成功。
  static Uint8List zlibTransform(String op, List<int> data) {
    switch (op) {
      case 'deflate':
        return Uint8List.fromList(ZLibCodec().encode(data));
      case 'inflate':
        try {
          return Uint8List.fromList(ZLibCodec().decode(data));
        } catch (_) {
          try {
            return Uint8List.fromList(GZipCodec().decode(data));
          } catch (_) {
            return Uint8List.fromList(ZLibCodec(raw: true).decode(data));
          }
        }
      default:
        throw OnlineException('不支持的 zlib 操作：$op');
    }
  }

  /// 重定向决策（纯逻辑可测）：返回下一跳
  /// (method, uri, 带 body 与否)，不是重定向返回 null。
  /// 303 一律改 GET 丢 body；301/302 的 POST 同理（浏览器
  /// 口径）；307/308 方法与 body 原样。相对 Location 用
  /// 当前 uri 解析。
  static ({String method, Uri uri, bool sendBody})? nextRedirect({
    required String method,
    required Uri uri,
    required int statusCode,
    required String? location,
  }) {
    if (!const [301, 302, 303, 307, 308].contains(statusCode)) return null;
    if (location == null || location.trim().isEmpty) return null;
    final next = uri.resolve(location.trim());
    if (statusCode == 303 ||
        ((statusCode == 301 || statusCode == 302) && method == 'POST')) {
      return (method: 'GET', uri: next, sendBody: false);
    }
    return (method: method, uri: next, sendBody: true);
  }

  /// 宿主代发 HTTP：请求 {method,url,headers,body,timeout}，
  /// body 是字符串或 {__ql_base64}；响应 {status, headers,
  /// data, dataText, dataBase64}，data 能 JSON 解析就给
  /// 对象（axios/落雪 callback 口径），解析不了给文本。
  /// 重定向手动跟随（上限 5 跳）：每一跳都重查 scheme 与
  /// 私网，公网 302 跳内网同样拦截；日志只记域名。
  /// 直链统一校验（播放/下载/封面/缓存复查共用）：只认
  /// http/https、host 非空且非私网、长度封顶、无空白。
  /// 合格返回原串（trim 后），否则 null。插件返回的直链
  /// 不经宿主代发，播放器/下载器会直连，这里是唯一闸门。
  static String? validateDirectUrl(String? value) {
    if (value == null) return null;
    final url = value.trim();
    if (url.isEmpty || url.length > 8192) return null;
    if (url.contains(' ') || url.contains('\n') || url.contains('\r')) {
      return null;
    }
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    if (uri.host.isEmpty || isPrivateHost(uri.host)) return null;
    return url;
  }

  /// 直链域名记录：只记 host 与用途，不记路径/参数/签名。
  static void logDirectUrl(String kind, String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    AppLog.info('online direct $kind host=$host');
  }

  static Future<Map<String, dynamic>> hostHttp(
    Map<String, dynamic> req, {
    String pluginLabel = 'unknown',
    Future<void>? cancelSignal,
  }) async {
    try {
      return await _hostHttp(req, pluginLabel, cancelSignal);
    } catch (e) {
      final host = Uri.tryParse(req['url'] as String? ?? '')?.host ?? '';
      AppLog.warn('online http failed plugin=$pluginLabel host=$host', e);
      rethrow;
    }
  }

  static Future<Map<String, dynamic>> _hostHttp(
    Map<String, dynamic> req,
    String pluginLabel,
    Future<void>? cancelSignal,
  ) async {
    var cancelled = false;
    HttpClientRequest? inFlight;
    cancelSignal?.then((_) {
      cancelled = true;
      try {
        inFlight?.abort();
      } catch (_) {}
    });
    void checkCancelled() {
      if (cancelled) throw const OnlineException('音源请求已取消');
    }

    var method = (req['method'] as String? ?? 'GET').toUpperCase();
    final url = req['url'] as String? ?? '';
    var uri = Uri.tryParse(url);
    if (uri == null) {
      throw const OnlineException('音源请求地址不正确');
    }
    // 脚本自带 timeout 常按 10s 写，落雪源首次解析的
    // 单请求可能更慢：下限抬到 15s、上限 60s 防挂死。
    final timeoutMs = ((req['timeout'] as num?)?.toInt() ?? 15000).clamp(
      15000,
      60000,
    );
    final deadline = DateTime.now().add(Duration(milliseconds: timeoutMs));
    List<int>? bodyBytes;
    final body = req['body'];
    if (body is String && body.isNotEmpty) {
      bodyBytes = utf8.encode(body);
    } else if (body is Map && body['__ql_base64'] is String) {
      bodyBytes = base64Decode(body['__ql_base64'] as String);
    }
    if (bodyBytes != null && bodyBytes.length > 4 * 1024 * 1024) {
      throw const OnlineException('音源请求体过大，已拒绝');
    }
    final reqHeaders = req['headers'];
    if (reqHeaders is Map) {
      var headerBytes = 0;
      reqHeaders.forEach((k, v) {
        headerBytes += '$k'.length + '${v ?? ''}'.length + 4;
      });
      if (headerBytes > 64 * 1024) {
        throw const OnlineException('音源请求头过大，已拒绝');
      }
    }
    var sendBody = bodyBytes != null;
    String? prevHost;
    // 共享连接池：落雪源后端 TLS 握手实测可达十余秒，
    // 每请求新建连接等于每次解析都重付握手。复用连接后
    // 同域名后续请求只剩服务端响应时间。空闲 60s 回收。
    final client = _sharedClient;
    for (var hop = 0; ; hop++) {
      if (uri!.scheme != 'http' && uri.scheme != 'https') {
        throw const OnlineException('音源请求地址不正确');
      }
      // 插件网络由宿主代发：拦本机/局域网地址，插件够不到
      // 用户内网服务；重定向每一跳都查，不只查初始地址。
      if (isPrivateHost(uri.host)) {
        AppLog.warn(
          'online http blocked plugin=$pluginLabel host=${uri.host} hop=$hop',
        );
        throw const OnlineException('音源请求被拦截：不允许访问本地网络');
      }
      final remain = deadline.difference(DateTime.now());
      if (remain <= Duration.zero) {
        throw const OnlineException('音源请求超时');
      }
      checkCancelled();
      final request = await client.openUrl(method, uri).timeout(remain);
      inFlight = request;
      checkCancelled();
      request.followRedirects = false;
      final headers = req['headers'];
      if (headers is Map) {
        headers.forEach((k, v) {
          if (v == null) return;
          // 跨域重定向不带 Authorization，防凭证被 302 带走。
          if (prevHost != null &&
              prevHost != uri!.host &&
              '$k'.toLowerCase() == 'authorization') {
            return;
          }
          request.headers.set('$k', '$v');
        });
      }
      if (sendBody && bodyBytes != null) request.add(bodyBytes);
      final response = await request.close().timeout(
        deadline.difference(DateTime.now()),
      );
      checkCancelled();
      final redirect = nextRedirect(
        method: method,
        uri: uri,
        statusCode: response.statusCode,
        location: response.headers.value(HttpHeaders.locationHeader),
      );
      if (redirect != null) {
        // 排空响应体再走下一跳，连接才能回池复用；排空
        // 本身也受总截止约束，超限直接放弃这条连接。
        try {
          await response
              .fold<int>(0, (n, chunk) => n + chunk.length)
              .timeout(deadline.difference(DateTime.now()));
        } catch (_) {
          // 排空失败不掩盖重定向本身，下一跳新建连接。
        }
        if (hop >= 5) {
          throw const OnlineException('音源请求重定向次数过多');
        }
        AppLog.info(
          'online http redirect plugin=$pluginLabel host=${uri.host} '
          'status=${response.statusCode} hop=$hop',
        );
        prevHost = uri.host;
        method = redirect.method;
        uri = redirect.uri;
        sendBody = redirect.sendBody && bodyBytes != null;
        continue;
      }
      final bytes = <int>[];
      // 响应体总截止 + 16MiB 截断：慢滴流拖不过 deadline，
      // 超限立即停读不整包进内存。
      final bodyDone = Completer<void>();
      late StreamSubscription<List<int>> sub;
      final bodyTimer = Timer(deadline.difference(DateTime.now()), () {
        if (!bodyDone.isCompleted) {
          bodyDone.completeError(const OnlineException('音源请求超时'));
        }
        unawaited(sub.cancel());
      });
      sub = response.listen(
        (chunk) {
          if (cancelled) {
            if (!bodyDone.isCompleted) {
              bodyDone.completeError(const OnlineException('音源请求已取消'));
            }
            unawaited(sub.cancel());
            return;
          }
          bytes.addAll(chunk);
          if (bytes.length > 16 * 1024 * 1024) {
            bytes.removeRange(16 * 1024 * 1024, bytes.length);
            if (!bodyDone.isCompleted) bodyDone.complete();
            unawaited(sub.cancel());
          }
        },
        onError: (Object e) {
          if (!bodyDone.isCompleted) bodyDone.completeError(e);
        },
        onDone: () {
          if (!bodyDone.isCompleted) bodyDone.complete();
        },
        cancelOnError: true,
      );
      try {
        await bodyDone.future;
      } finally {
        bodyTimer.cancel();
      }
      final responseHeaders = <String, String>{};
      response.headers.forEach((name, values) {
        responseHeaders[name] = values.join(', ');
      });
      final text = utf8.decode(bytes, allowMalformed: true);
      Object? data = text;
      try {
        data = jsonDecode(text);
      } catch (_) {
        data = text;
      }
      AppLog.info(
        'online http $method plugin=$pluginLabel host=${uri.host} '
        'status=${response.statusCode}',
      );
      return {
        'status': response.statusCode,
        'statusText': response.reasonPhrase,
        'headers': responseHeaders,
        'data': data,
        'dataText': text,
        'dataBase64': base64Encode(bytes),
      };
    }
  }

  static final HttpClient _sharedClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..idleTimeout = const Duration(seconds: 60)
    ..userAgent =
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

  /// 私网/本机判定：域名形态（localhost、.local、
  /// .home.arpa、单标签内网名）+ IP 字面量全形态——
  /// 标准四段、inet_aton 缩写（127.1、2130706433、
  /// 0x7f000001、八进制段）、IPv6（含 ::ffff: 映射与
  /// 64:ff9b:: 内嵌 v4）。解析不了的数字形态按私网拦，
  /// 宁可误拦插件怪地址，不放行内网。
  /// 回环判定（测试放行窄化用）：只认 localhost 及其子域、
  /// 127.0.0.0/8 全形态（含 inet_aton 缩写）与 ::1
  /// （含 ::ffff:127.x 映射），其余私网一律不算回环。
  static bool isLoopbackHost(String host) {
    var h = host.trim().toLowerCase();
    if (h.startsWith('[') && h.endsWith(']')) {
      h = h.substring(1, h.length - 1);
    }
    if (h.endsWith('.')) h = h.substring(0, h.length - 1);
    if (h == 'localhost' || h.endsWith('.localhost')) return true;
    final addr = InternetAddress.tryParse(h);
    if (addr != null) {
      final raw = addr.rawAddress;
      if (raw.length == 4) return raw[0] == 127;
      if (raw.length != 16) return false;
      if (raw.take(15).every((b) => b == 0) && raw[15] == 1) return true;
      final mapped = raw.take(10).every((b) => b == 0) &&
          raw[10] == 0xff &&
          raw[11] == 0xff;
      return mapped && raw[12] == 127;
    }
    final v4 = _parseAtonV4(h);
    return v4 != null && v4[0] == 127;
  }

  static bool isPrivateHost(String host) {
    var h = host.trim().toLowerCase();
    if (h.startsWith('[') && h.endsWith(']')) {
      h = h.substring(1, h.length - 1);
    }
    if (h.endsWith('.')) h = h.substring(0, h.length - 1);
    if (h.isEmpty) return true;
    if (h == 'localhost' ||
        h.endsWith('.localhost') ||
        h.endsWith('.local') ||
        h.endsWith('.home.arpa') ||
        h.endsWith('.internal')) {
      return true;
    }
    final addr = InternetAddress.tryParse(h);
    if (addr != null) return _isPrivateAddress(addr.rawAddress);
    // inet_aton 缩写形态 InternetAddress 不认，手动解。
    final v4 = _parseAtonV4(h);
    if (v4 != null) return _isPrivateV4(v4);
    if (_looksNumericHost(h)) return true;
    // 单标签主机名只可能靠内网 DNS/搜索域解析，按私网拦。
    if (!h.contains('.') && !h.contains(':')) return true;
    return false;
  }

  static bool _looksNumericHost(String h) =>
      RegExp(r'^[0-9a-fx.]+$').hasMatch(h) &&
      RegExp(r'[0-9]').hasMatch(h) &&
      h
          .split('.')
          .every(
            (e) => e.isEmpty || RegExp(r'^(0x[0-9a-f]+|[0-9]+)$').hasMatch(e),
          );

  /// inet_aton 语义：1-4 段，每段十进制/八进制(0 前缀)/
  /// 十六进制(0x 前缀)；末段吃掉剩余字节。解不出返回
  /// null（调用方再按数字形态兜底拦截）。
  static List<int>? _parseAtonV4(String h) {
    final parts = h.split('.');
    if (parts.isEmpty || parts.length > 4) return null;
    final values = <int>[];
    for (final part in parts) {
      if (part.isEmpty) return null;
      int? v;
      if (part.startsWith('0x')) {
        v = int.tryParse(part.substring(2), radix: 16);
      } else if (part.length > 1 && part.startsWith('0')) {
        v = int.tryParse(part, radix: 8);
      } else {
        v = int.tryParse(part);
      }
      if (v == null || v < 0) return null;
      values.add(v);
    }
    for (var i = 0; i < values.length - 1; i++) {
      if (values[i] > 255) return null;
    }
    final lastBits = 8 * (4 - (values.length - 1));
    if (values.last >= (1 << lastBits)) return null;
    final out = <int>[...values.take(values.length - 1)];
    var last = values.last;
    final tail = <int>[];
    for (var i = 0; i < 4 - out.length; i++) {
      tail.insert(0, last & 0xff);
      last >>= 8;
    }
    return [...out, ...tail];
  }

  static bool _isPrivateAddress(List<int> raw) {
    if (raw.length == 4) return _isPrivateV4(raw);
    if (raw.length != 16) return true;
    // ::ffff:a.b.c.d 映射与 64:ff9b::/96 内嵌 v4 按 v4 判。
    final mapped =
        raw.take(10).every((b) => b == 0) && raw[10] == 0xff && raw[11] == 0xff;
    final nat64 =
        raw[0] == 0x00 &&
        raw[1] == 0x64 &&
        raw[2] == 0xff &&
        raw[3] == 0x9b &&
        raw.sublist(4, 12).every((b) => b == 0);
    if (mapped || nat64) return _isPrivateV4(raw.sublist(12));
    if (raw.every((b) => b == 0)) return true; // ::
    if (raw.take(15).every((b) => b == 0) && raw[15] == 1) return true;
    if (raw[0] == 0xfe && (raw[1] & 0xc0) == 0x80) return true; // fe80::/10
    if ((raw[0] & 0xfe) == 0xfc) return true; // fc00::/7
    if (raw[0] == 0xff) return true; // ff00::/8 组播
    return false;
  }

  static bool _isPrivateV4(List<int> b) {
    final a = b[0], c = b[1];
    return a == 0 || // 0.0.0.0/8
        a == 10 ||
        (a == 100 && c >= 64 && c <= 127) || // CGNAT 100.64/10
        a == 127 ||
        (a == 169 && c == 254) ||
        (a == 172 && c >= 16 && c <= 31) ||
        (a == 192 && c == 0) || // 192.0.0.0/24 特殊用途
        (a == 192 && c == 168) ||
        (a == 198 && (c == 18 || c == 19)) || // 基准测试 198.18/15
        a >= 224; // 组播 + 保留
  }
}
