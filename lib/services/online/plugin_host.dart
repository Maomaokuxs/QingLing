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

  /// 宿主代发 HTTP：请求 {method,url,headers,body,timeout}，
  /// body 是字符串或 {__ql_base64}；响应 {status, headers,
  /// data, dataText, dataBase64}，data 能 JSON 解析就给
  /// 对象（axios/落雪 callback 口径），解析不了给文本。
  static Future<Map<String, dynamic>> hostHttp(Map<String, dynamic> req) async {
    final method = (req['method'] as String? ?? 'GET').toUpperCase();
    final url = req['url'] as String? ?? '';
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw const OnlineException('音源请求地址不正确');
    }
    // 插件网络由宿主代发：拦本机/局域网地址，插件够不到
    // 用户内网服务；日志只记域名，不记路径与参数。
    if (isPrivateHost(uri.host)) {
      AppLog.warn('online http blocked host=${uri.host}');
      throw const OnlineException('音源请求被拦截：不允许访问本地网络');
    }
    // 共享连接池：落雪源后端 TLS 握手实测可达十余秒，
    // 每请求新建连接等于每次解析都重付握手，令牌+取链
    // 两趟就顶穿调用超时。复用连接后同域名后续请求
    // 只剩服务端响应时间。空闲 60s 后由系统回收。
    final client = _sharedClient;
    try {
      final request = await client.openUrl(method, uri);
      final headers = req['headers'];
      if (headers is Map) {
        headers.forEach((k, v) {
          if (v != null) request.headers.set('$k', '$v');
        });
      }
      final body = req['body'];
      if (body is String && body.isNotEmpty) {
        request.add(utf8.encode(body));
      } else if (body is Map && body['__ql_base64'] is String) {
        request.add(base64Decode(body['__ql_base64'] as String));
      }
      // 脚本自带 timeout 常按 10s 写，落雪源首次解析的
      // 单请求可能更慢：下限抬到 15s、上限 60s 防挂死。
      final timeoutMs = ((req['timeout'] as num?)?.toInt() ?? 15000).clamp(
        15000,
        60000,
      );
      final response = await request.close().timeout(
        Duration(milliseconds: timeoutMs),
      );
      final bytes = <int>[];
      await for (final chunk in response) {
        bytes.addAll(chunk);
        // 插件响应不该是几十 MB，超限截断防内存爆。
        if (bytes.length > 16 * 1024 * 1024) break;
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
        'online http $method host=${uri.host} status=${response.statusCode}',
      );
      return {
        'status': response.statusCode,
        'statusText': response.reasonPhrase,
        'headers': responseHeaders,
        'data': data,
        'dataText': text,
        'dataBase64': base64Encode(bytes),
      };
    } finally {
      // 不关共享连接池：关掉就失去 keepalive 复用。
    }
  }

  static final HttpClient _sharedClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..idleTimeout = const Duration(seconds: 60)
    ..userAgent =
        'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

  static bool isPrivateHost(String host) {
    final h = host.toLowerCase();
    if (h == 'localhost' || h.endsWith('.local') || h == '::1') return true;
    final parts = h.split('.');
    if (parts.length == 4 && parts.every((e) => int.tryParse(e) != null)) {
      final a = int.parse(parts[0]);
      final b = int.parse(parts[1]);
      return a == 0 ||
          a == 10 ||
          a == 127 ||
          (a == 172 && b >= 16 && b <= 31) ||
          (a == 192 && b == 168) ||
          (a == 169 && b == 254);
    }
    return h.startsWith('fe80:') || h.startsWith('fc') || h.startsWith('fd');
  }
}
