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
    final seed = [for (var i = 0; i < 32; i++) random.nextInt(256)];
    // 种子只在垫片加载前短暂存在、不可枚举，垫片
    // 捕获进闭包后立刻删除全局，插件代码读不到。
    runtime.evaluate(
      'Object.defineProperty(globalThis, "__ql_random_seed", '
      '{value: ${jsonEncode(seed)}, configurable: true, '
      'enumerable: false});',
    );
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
  static const int zlibMaxBytes = 16 * 1024 * 1024;

  /// 宿主代发响应体上限（#23）：超限抛错不截断。
  static const int hostResponseMaxBytes = 16 * 1024 * 1024;
  static bool exceedsHostResponseLimit(int bytes) =>
      bytes > hostResponseMaxBytes;

  static Uint8List zlibTransform(
    String op,
    List<int> data, {
    int maxOutput = zlibMaxBytes,
  }) {
    switch (op) {
      case 'deflate':
        return _codecChunked(ZLibCodec().encoder, data, maxOutput);
      case 'inflate':
        // 流式解压逐块计数：超限当场中止，不把整包
        // 膨胀结果先分配进内存再检查（解压炸弹）。
        try {
          return _codecChunked(ZLibCodec().decoder, data, maxOutput);
        } on _ZlibTooLarge {
          rethrow;
        } catch (_) {
          try {
            return _codecChunked(GZipCodec().decoder, data, maxOutput);
          } on _ZlibTooLarge {
            rethrow;
          } catch (_) {
            return _codecChunked(ZLibCodec(raw: true).decoder, data, maxOutput);
          }
        }
      default:
        throw const OnlineException('音源请求了不支持的操作');
    }
  }

  static Uint8List _codecChunked(
    Converter<List<int>, List<int>> codec,
    List<int> data,
    int maxOutput,
  ) {
    final out = BytesBuilder(copy: false);
    var total = 0;
    final sink = codec.startChunkedConversion(
      _CountingSink((chunk) {
        total += chunk.length;
        if (total > maxOutput) throw const _ZlibTooLarge();
        out.add(chunk);
      }),
    );
    const slice = 64 * 1024;
    for (var i = 0; i < data.length; i += slice) {
      final end = i + slice > data.length ? data.length : i + slice;
      sink.add(data.sublist(i, end));
    }
    sink.close();
    return out.takeBytes();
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
    var next = uri.resolve(location.trim());
    // 重定向目标自带的账号密码一律剥掉，不让 302 把
    // 凭证带去下一跳主机。
    if (next.userInfo.isNotEmpty) next = next.replace(userInfo: '');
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
    if (url.contains(' ') ||
        url.contains('\\') ||
        url.codeUnits.any((u) => u <= 0x20 || u == 0x7f)) {
      return null;
    }
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    // 地址里嵌的账号密码不放行：播放/下载直连会把凭证
    // 发给目标主机，插件给的直链不需要它。
    if (uri.userInfo.isNotEmpty) return null;
    if (uri.host.isEmpty || isPrivateHost(uri.host)) return null;
    return url;
  }

  /// 直链连接（#21）：与宿主代发同规——域名先解析预检
  /// （任一私网整组拒绝，fake-IP 全段窄口径放行走系统连接），
  /// 再用只连已校验地址的固定池，堵 DNS 重绑定到内网。
  static Future<HttpClient> clientForDirect(Uri uri, Duration remain) =>
      _clientFor(uri, remain);

  /// 直链域名 DNS 预检（#21，播放解析用）：播放器直连前
  /// 先解析，解析出私网整组拒绝；fake-IP 全段窄口径放行
  /// （TUN 映射形态，混真私网/CGNAT 仍拦，字面量已在
  /// [validateDirectUrl] 拦截）。解析失败 fail-closed。
  static Future<void> precheckDirectHost(
    Uri uri, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (InternetAddress.tryParse(uri.host) != null) return;
    final List<InternetAddress> addrs;
    try {
      addrs = await InternetAddress.lookup(uri.host).timeout(timeout);
    } catch (e) {
      AppLog.warn('online direct dns failed host=${uri.host}', e);
      throw const OnlineException('播放地址解析失败，请稍后再试');
    }
    if (!addressesAllPublic(addrs) && !addressesAllFakeIp(addrs)) {
      AppLog.warn('online direct dns blocked host=${uri.host}');
      throw const OnlineException('链接不正确或指向本地网络，已拦截');
    }
  }

  /// 重定向带头规则（#21，纯逻辑可测）：跨主机/跨端口或
  /// https 降级 http 时剥凭证头与 Referer，同源原样带。
  static Map<String, String> headersForRedirect(
    Map<String, String>? headers,
    Uri from,
    Uri to,
  ) {
    if (headers == null) return const {};
    final crossOrigin = from.host != to.host || from.port != to.port;
    final downgrade = from.scheme == 'https' && to.scheme == 'http';
    if (!crossOrigin && !downgrade) return headers;
    return {
      for (final e in headers.entries)
        if (!_credentialHeaders.contains(e.key.toLowerCase()) &&
            !(crossOrigin && e.key.toLowerCase() == 'referer'))
          e.key: e.value,
    };
  }

  /// 直链域名记录：只记 host 与用途，不记路径/参数/签名。
  static void logDirectUrl(String kind, String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    AppLog.info('online direct $kind host=$host');
  }

  /// 宿主代发超时钳制：插件自带 timeout 下限 15 秒
  /// （脚本常按 10 秒写、首次解析更慢），上限 60 秒
  /// 防挂死；内置可信调用传 [allowShortTimeout] 时
  /// 允许更短（封面补齐的总时限剩余），不被下限架空。
  /// 该参数只由本体代码传，插件请求里写什么都不算数。
  static int clampHostTimeoutMs(
    int? requestedMs, {
    bool allowShortTimeout = false,
  }) => (requestedMs ?? 15000).clamp(allowShortTimeout ? 1 : 15000, 60000);

  static Future<Map<String, dynamic>> hostHttp(
    Map<String, dynamic> req, {
    String pluginLabel = 'unknown',
    Future<void>? cancelSignal,
    bool allowShortTimeout = false,
  }) async {
    try {
      return await _hostHttp(
        req,
        pluginLabel,
        cancelSignal,
        allowShortTimeout: allowShortTimeout,
      );
    } catch (e) {
      final host = Uri.tryParse(req['url'] as String? ?? '')?.host ?? '';
      AppLog.warn('online http failed plugin=$pluginLabel host=$host', e);
      rethrow;
    }
  }

  static Future<Map<String, dynamic>> _hostHttp(
    Map<String, dynamic> req,
    String pluginLabel,
    Future<void>? cancelSignal, {
    bool allowShortTimeout = false,
  }) async {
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
    if (!const {
      'GET',
      'POST',
      'PUT',
      'PATCH',
      'DELETE',
      'HEAD',
      'OPTIONS',
    }.contains(method)) {
      throw const OnlineException('音源请求方法不正确');
    }
    final url = req['url'] as String? ?? '';
    if (url.length > 8192) {
      throw const OnlineException('音源请求地址不正确');
    }
    var uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) {
      throw const OnlineException('音源请求地址不正确');
    }
    if (uri.userInfo.isNotEmpty) uri = uri.replace(userInfo: '');
    final timeoutMs = clampHostTimeoutMs(
      (req['timeout'] as num?)?.toInt(),
      allowShortTimeout: allowShortTimeout,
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
    // 请求头白名单校验：数量/单值/总量封顶，名字须是
    // 合法 token，值不带控制字符；hop-by-hop 与伪造
    // Host/Content-Length 类一律拒绝，不让插件借宿主
    // 连接做请求走私或虚拟主机冒充。
    final sanitizedHeaders = <(String, String)>[];
    final reqHeaders = req['headers'];
    if (reqHeaders != null) {
      if (reqHeaders is! Map) {
        throw const OnlineException('音源请求头不正确');
      }
      if (reqHeaders.length > 64) {
        throw const OnlineException('音源请求头过多，已拒绝');
      }
      var headerBytes = 0;
      for (final e in reqHeaders.entries) {
        final name = '${e.key}'.trim();
        final lower = name.toLowerCase();
        if (!RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$").hasMatch(name) ||
            _blockedRequestHeaders.contains(lower)) {
          throw const OnlineException('音源请求头不正确');
        }
        if (e.value == null) continue;
        final value = '${e.value}';
        if (value.length > 8192 ||
            value.codeUnits.any((u) => (u < 0x20 && u != 0x09) || u == 0x7f)) {
          throw const OnlineException('音源请求头不正确');
        }
        headerBytes += name.length + value.length + 4;
        if (headerBytes > 32 * 1024) {
          throw const OnlineException('音源请求头过大，已拒绝');
        }
        sanitizedHeaders.add((name, value));
      }
    }
    var sendBody = bodyBytes != null;
    Uri? prevUri;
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
      // 解析预检 + 连接固定已校验地址：域名解析出私网
      // 地址整组拒绝，连接只连校验过的 IP（TLS SNI 与
      // 证书校验仍按原域名），堵 DNS 重绑定。走环境
      // 代理时由代理再解析，只做预检（残余见 _clientFor）。
      final client = await _clientFor(uri, remain);
      checkCancelled();
      final HttpClientRequest request;
      try {
        request = await client.openUrl(method, uri).timeout(remain);
      } on SocketException {
        _evictPinnedClient(uri.host);
        rethrow;
      }
      inFlight = request;
      checkCancelled();
      request.followRedirects = false;
      final downgrade =
          prevUri != null && prevUri.scheme == 'https' && uri.scheme == 'http';
      final crossOrigin =
          prevUri != null &&
          (prevUri.host != uri.host || prevUri.port != uri.port);
      for (final (name, value) in sanitizedHeaders) {
        final lower = name.toLowerCase();
        // 跨主机/跨端口或 https 降级 http：凭证头不带
        // 去下一跳，防 302 把 Cookie/令牌带走；Referer
        // 跨主机同样剥（路径里可能带签名）。
        if ((crossOrigin || downgrade) && _credentialHeaders.contains(lower)) {
          continue;
        }
        if (crossOrigin && lower == 'referer') continue;
        request.headers.set(name, value);
      }
      if (sendBody && bodyBytes != null) request.add(bodyBytes);
      final HttpClientResponse response;
      try {
        response = await request.close().timeout(
          deadline.difference(DateTime.now()),
        );
      } on SocketException {
        _evictPinnedClient(uri.host);
        rethrow;
      }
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
          var drained = 0;
          await for (final chunk in response.timeout(
            deadline.difference(DateTime.now()),
          )) {
            drained += chunk.length;
            if (drained > 1024 * 1024) break;
          }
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
        prevUri = uri;
        method = redirect.method;
        uri = redirect.uri;
        sendBody = redirect.sendBody && bodyBytes != null;
        continue;
      }
      final bytes = <int>[];
      // 响应体总截止 + 16MiB 上限（#23）：慢滴流拖不过
      // deadline，超限立即停读并抛错，绝不静默截断冒充完整。
      if (response.contentLength > hostResponseMaxBytes) {
        throw const OnlineException('音源响应过大，已拒绝');
      }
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
          if (bytes.length > hostResponseMaxBytes) {
            if (!bodyDone.isCompleted) {
              bodyDone.completeError(
                const OnlineException('音源响应过大，已拒绝'),
              );
            }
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
      var responseHeaderBytes = 0;
      response.headers.forEach((name, values) {
        if (responseHeaders.length >= 128) return;
        final value = values.join(', ');
        responseHeaderBytes += name.length + value.length;
        if (responseHeaderBytes > 64 * 1024) return;
        responseHeaders[name] = value;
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

  static const _credentialHeaders = {
    'authorization',
    'cookie',
    'proxy-authorization',
    'x-api-key',
    'api-key',
  };

  static const _blockedRequestHeaders = {
    'host',
    'content-length',
    'transfer-encoding',
    'connection',
    'keep-alive',
    'proxy-connection',
    'proxy-authorization',
    'te',
    'trailer',
    'trailers',
    'upgrade',
    'expect',
    'via',
    'forwarded',
    'x-forwarded-for',
    'x-forwarded-host',
    'x-forwarded-proto',
  };

  /// 按域名缓存的固定地址连接池：校验过的地址在
  /// TTL 内复用连接（TLS 握手实测可达十余秒，不
  /// 每请求重付），过期关闭重解析重校验。
  static final _pinnedClients =
      <String, ({HttpClient client, DateTime expires})>{};
  static final _pinnedPending = <String, Future<HttpClient>>{};

  static void _evictPinnedClient(String host) {
    final entry = _pinnedClients.remove(host.toLowerCase());
    entry?.client.close(force: true);
  }

  /// 选连接：IP 字面量已在字面校验过，用共享池；
  /// 域名先解析预检（任一私网整组拒绝），再用只连
  /// 已校验地址的固定池。环境代理非直连时连接由
  /// 代理建立、目标由代理再解析，固定不了，只保留
  /// 预检——这是已知残余，代理本身是用户配置。
  static Future<HttpClient> _clientFor(Uri uri, Duration remain) async {
    final host = uri.host.toLowerCase();
    if (InternetAddress.tryParse(host) != null) return _sharedClient;
    final proxy = HttpClient.findProxyFromEnvironment(uri);
    if (proxy != 'DIRECT') {
      final addrs = await InternetAddress.lookup(host).timeout(remain);
      if (!addressesAllPublic(addrs) && !addressesAllFakeIp(addrs)) {
        throw const OnlineException('音源请求被拦截：不允许访问本地网络');
      }
      return _sharedClient;
    }
    final cached = _pinnedClients[host];
    if (cached != null && cached.expires.isAfter(DateTime.now())) {
      return cached.client;
    }
    if (cached != null) {
      _pinnedClients.remove(host);
      cached.client.close();
    }
    final pending = _pinnedPending[host];
    if (pending != null) return pending;
    final future = () async {
      final addrs = await InternetAddress.lookup(host).timeout(remain);
      if (addressesAllFakeIp(addrs)) {
        // fake-ip 映射靠系统连接+TUN 还原域名，固定 IP
        // 直连会绕过映射；走共享池的系统解析连接。
        return _sharedClient;
      }
      if (!addressesAllPublic(addrs)) {
        AppLog.warn('online http blocked dns host=$host');
        throw const OnlineException('音源请求被拦截：不允许访问本地网络');
      }
      final client = _pinnedClient(host, addrs);
      _pinnedClients[host] = (
        client: client,
        expires: DateTime.now().add(const Duration(seconds: 120)),
      );
      return client;
    }();
    _pinnedPending[host] = future;
    try {
      return await future;
    } finally {
      if (identical(_pinnedPending[host], future)) {
        _pinnedPending.remove(host);
      }
    }
  }

  static HttpClient _pinnedClient(String host, List<InternetAddress> addrs) {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 60)
      ..userAgent = _sharedClient.userAgent;
    client.connectionFactory = (url, proxyHost, proxyPort) {
      var cancelled = false;
      Socket? live;
      final future = () async {
        Object? lastError;
        for (final addr in addrs) {
          try {
            var socket = await Socket.connect(
              addr,
              url.port,
              timeout: const Duration(seconds: 15),
            );
            live = socket;
            if (cancelled) {
              socket.destroy();
              throw const SocketException('cancelled');
            }
            if (url.scheme == 'https') {
              // SNI 与证书校验按原域名，不按固定 IP。
              socket = await SecureSocket.secure(socket, host: url.host);
              live = socket;
            }
            return socket;
          } catch (e) {
            lastError = e;
            live?.destroy();
            live = null;
            if (cancelled) rethrow;
          }
        }
        throw lastError ?? const SocketException('connect failed');
      }();
      return Future.value(
        ConnectionTask.fromSocket(future, () {
          cancelled = true;
          live?.destroy();
        }),
      );
    };
    return client;
  }

  /// 测试用：把 [host] 的连接固定到 [addrs]，验证
  /// Host 头与连接目标分离。
  static HttpClient pinnedClientForTest(
    String host,
    List<InternetAddress> addrs,
  ) => _pinnedClient(host, addrs);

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
      final mapped =
          raw.take(10).every((b) => b == 0) &&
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
    // 百分号编码形态（%31%32%37...）先解码再判；
    // 解完仍带 % 的是 zone id（fe80::1%eth0）等
    // 非常规形态，一律 fail-closed 拦截。
    if (h.contains('%')) {
      var decoded = h;
      for (var i = 0; i < 3 && decoded.contains('%'); i++) {
        try {
          decoded = Uri.decodeComponent(decoded);
        } catch (_) {
          return true;
        }
      }
      if (decoded.contains('%') || decoded.contains('/')) return true;
      return isPrivateHost(decoded);
    }
    // 尾点全剥（localhost.. 多尾点同样是本机）。
    while (h.endsWith('.')) {
      h = h.substring(0, h.length - 1);
    }
    if (h.isEmpty) return true;
    // 控制字符/空白/非 ASCII（同形字冒充）/空标签
    // 都是非常规主机形态，fail-closed；合法域名在
    // Uri.host 里已是 punycode ASCII。
    if (h.codeUnits.any((u) => u <= 0x20 || u == 0x7f || u > 0x7e)) {
      return true;
    }
    if (h.startsWith('.') || h.contains('..')) return true;
    if (h == 'localhost' ||
        h.endsWith('.localhost') ||
        h.endsWith('.local') ||
        h.endsWith('.localdomain') ||
        h.endsWith('.home.arpa') ||
        h.endsWith('.internal') ||
        h.endsWith('.intranet') ||
        h.endsWith('.lan') ||
        h.endsWith('.home') ||
        h.endsWith('.corp') ||
        h.endsWith('.private') ||
        h.endsWith('.invalid') ||
        h.endsWith('.test') ||
        h.endsWith('.example') ||
        h.endsWith('.onion')) {
      return true;
    }
    final addr = InternetAddress.tryParse(h);
    if (addr != null) return _isPrivateAddress(addr.rawAddress);
    // 冒号形态却解析不了的 IPv6 字面量 fail-closed。
    if (h.contains(':')) return true;
    // inet_aton 缩写形态 InternetAddress 不认，手动解。
    final v4 = _parseAtonV4(h);
    if (v4 != null) return _isPrivateV4(v4);
    if (_looksNumericHost(h)) return true;
    // 单标签主机名只可能靠内网 DNS/搜索域解析，按私网拦。
    if (!h.contains('.')) return true;
    // 标签形态校验：字母数字与连字符/下划线，
    // 不以连字符开头结尾；其余 fail-closed。
    for (final label in h.split('.')) {
      if (label.isEmpty ||
          label.length > 63 ||
          !RegExp(r'^[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?$').hasMatch(label)) {
        return true;
      }
    }
    if (h.length > 253) return true;
    return false;
  }

  /// 解析结果校验：任一地址是私网就整组拒绝，
  /// 防公开域名混排私网地址做重绑定。
  static bool addressesAllPublic(List<InternetAddress> addrs) =>
      addrs.isNotEmpty && addrs.every((a) => !_isPrivateAddress(a.rawAddress));

  /// TUN fake-ip 段 198.18/15：域名被本地代理映射成
  /// 该段地址是正常形态，不是用户内网。仅当解析结果
  /// 全部落在该段才认；混入真私网/CGNAT 照常拦截，
  /// 字面量主机写 198.18.x 仍由 isPrivateHost 拦截。
  static bool addressesAllFakeIp(List<InternetAddress> addrs) =>
      addrs.isNotEmpty &&
      addrs.every((a) {
        final b = a.rawAddress;
        return b.length == 4 && b[0] == 198 && (b[1] == 18 || b[1] == 19);
      });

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
    bool headZeros(int n) => raw.take(n).every((b) => b == 0);
    // ::a.b.c.d 兼容形态、::ffff:a.b.c.d 映射形态、
    // ::ffff:0:a.b.c.d 翻译形态、64:ff9b::/96 内嵌
    // v4 都按内嵌 v4 判。
    final compat = headZeros(12);
    final mapped = headZeros(10) && raw[10] == 0xff && raw[11] == 0xff;
    final translated =
        headZeros(8) &&
        raw[8] == 0xff &&
        raw[9] == 0xff &&
        raw[10] == 0 &&
        raw[11] == 0;
    final nat64 =
        raw[0] == 0x00 &&
        raw[1] == 0x64 &&
        raw[2] == 0xff &&
        raw[3] == 0x9b &&
        raw.sublist(4, 12).every((b) => b == 0);
    if (compat) return true; // 兼容形态已弃用，整段拦
    if (mapped || translated || nat64) {
      return _isPrivateV4(raw.sublist(12));
    }
    // 本地 NAT64 64:ff9b:1::/48 整段拦（翻译目标
    // 不可控）；6to4 2002::/16 内嵌 v4 按 v4 判。
    if (raw[0] == 0x00 &&
        raw[1] == 0x64 &&
        raw[2] == 0xff &&
        raw[3] == 0x9b &&
        raw[4] == 0x00 &&
        raw[5] == 0x01) {
      return true;
    }
    if (raw[0] == 0x20 && raw[1] == 0x02) {
      return _isPrivateV4(raw.sublist(2, 6));
    }
    if (raw.every((b) => b == 0)) return true; // ::
    if (raw.take(15).every((b) => b == 0) && raw[15] == 1) return true;
    if (raw[0] == 0xfe && (raw[1] & 0xc0) == 0x80) return true; // fe80::/10
    if (raw[0] == 0xfe && (raw[1] & 0xc0) == 0xc0) return true; // fec0::/10
    if ((raw[0] & 0xfe) == 0xfc) return true; // fc00::/7
    if (raw[0] == 0xff) return true; // ff00::/8 组播
    // 100::/64 丢弃段。
    if (raw[0] == 0x01 &&
        raw[1] == 0x00 &&
        raw.sublist(2, 8).every((b) => b == 0)) {
      return true;
    }
    // 2001::/32 Teredo、2001:2::/48 基准、2001:db8::/32
    // 文档、2001:10::/28 与 2001:20::/28 ORCHID、
    // 5f00::/16 SRv6 段标识：都不是正常公网服务地址。
    if (raw[0] == 0x20 && raw[1] == 0x01) {
      if (raw[2] == 0x00 && raw[3] == 0x00) return true;
      if (raw[2] == 0x00 && raw[3] == 0x02) return true;
      if (raw[2] == 0x0d && raw[3] == 0xb8) return true;
      if ((raw[2] & 0xf0) == 0x10 || (raw[2] & 0xf0) == 0x20) return true;
    }
    if (raw[0] == 0x5f && raw[1] == 0x00) return true;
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
        (a == 192 && c == 88 && b[2] == 99) || // 192.88.99.0/24 已弃用中继
        (a == 198 && c == 51 && b[2] == 100) || // 文档段
        (a == 203 && c == 0 && b[2] == 113) || // 文档段
        (a == 198 && (c == 18 || c == 19)) || // 基准测试 198.18/15
        a >= 224; // 组播 + 保留
  }
}

class _ZlibTooLarge extends OnlineException {
  const _ZlibTooLarge() : super('zlib 结果过大，已拒绝');
}

class _CountingSink implements Sink<List<int>> {
  _CountingSink(this._onChunk);
  final void Function(List<int>) _onChunk;
  @override
  void add(List<int> chunk) => _onChunk(chunk);
  @override
  void close() {}
}
