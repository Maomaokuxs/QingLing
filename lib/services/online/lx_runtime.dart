import 'dart:async';
import 'dart:convert';

import '../app_log.dart';
import 'js_shims.dart';
import 'lx_shims.dart';
import 'lx_source.dart';
import 'online_models.dart';
import 'plugin_host.dart';
import 'plugin_isolate.dart';

/// 落雪（LX）源运行时：每个脚本独立 JS runtime（QuickJS），
/// 注入 MusicFree 沙箱 shim + 落雪垫片后加载脚本，
/// musicUrl 调用走 __ql_lx_call 桥（参数/结果全 JSON）。
///
/// 隔离边界与 MusicFree 一致：网络只经宿主代发（拦局域网），
/// require 白名单外抛错，碰不到文件系统与数据库。
/// 单次调用超时 [callTimeout]，插件跑在独立 isolate，
/// 超时硬终止该 isolate 下次重建，同步死循环堵不住应用。
class LxRuntime {
  LxRuntime._(this.meta, this._code, {this.onUpdateAlert});

  final OnlineSourceMeta meta;

  /// 脚本发 updateAlert 时回调（源 id + 更新说明文本），
  /// 服务层记下来在管理页标记「有更新」，不自动打开/
  /// 下载，更新渠道由用户自行处理。
  final void Function(String sourceId, String log)? onUpdateAlert;
  final String _code;
  PluginIsolateRuntime? _runtime;
  Future<void> _chain = Future.value();
  bool _disposed = false;

  // 星海等落雪源首次解析要先拉配置/探活，实测约 12s，
  // 12s 上限会把首次点播判超时；放宽到 30s，
  // 超时仍销毁 runtime 下次重建，不无限等。
  // 冷启动链：脚本加载后先取令牌再取链，后端 TLS 慢时
  // 两趟可达三十余秒；连接池复用+预热后常态数秒，
  // 上限放宽到 45s 兜冷启动，不无限等。
  static const callTimeout = Duration(seconds: 45);

  /// 探针：临时 runtime 加载脚本，等它 send(inited)。
  /// 未 inited / 没注册 request 处理 / 代码报错都抛
  /// [OnlineException]，导入流程据此拒绝并给明确提示。
  /// 返回 inited 原始数据，平台白名单过滤在 lx_source。
  static Future<Map<String, dynamic>> probe(
    String code,
    LxScriptInfo info,
  ) async {
    final runtime = await PluginIsolateRuntime.spawn(pluginLabel: 'probe');
    try {
      final load = await runtime.evaluate(
        asciiEscapeJs(_loadScript(code, info)),
      );
      if (load.isError) {
        throw OnlineException('落雪源加载失败：${_shortError(load.result)}');
      }
      final result = await runtime.callAsync(
        '__ql_lx_wait_inited(8000)',
        timeout: const Duration(seconds: 10),
      );
      if (result.isError) {
        throw OnlineException('落雪源初始化失败：${_shortError(result.result)}');
      }
      if (result.result.length > 8 * 1024 * 1024) {
        throw const OnlineException('音源返回数据过大，已拒绝');
      }
      final decoded = jsonDecode(result.result);
      if (decoded is! Map) throw const OnlineException('落雪源格式不正确');
      final map = Map<String, dynamic>.from(decoded);
      if (map['inited'] == null) {
        throw const OnlineException('落雪源未完成初始化（没有发送 inited），无法导入');
      }
      if (map['hasRequestHandler'] != true) {
        throw const OnlineException('落雪源没有注册 request 处理，无法导入');
      }
      final inited = map['inited'];
      final initedMap = inited is Map
          ? Map<String, dynamic>.from(inited)
          : <String, dynamic>{};
      // 探针期就发了更新提示的，一并带回导入流程记录，
      // 不等首次解析才在管理页出现。
      final update = map['updateAlert'];
      if (update is Map && '${update['log'] ?? ''}'.trim().isNotEmpty) {
        initedMap['_updateAlertLog'] = '${update['log']}'.trim();
      }
      return initedMap;
    } on TimeoutException {
      throw const OnlineException('落雪源初始化超时，无法导入');
    } finally {
      runtime.dispose();
    }
  }

  static String _shortError(String raw) {
    final s = raw.trim();
    return s.length > 160 ? '${s.substring(0, 160)}…' : s;
  }

  static String _loadScript(String code, LxScriptInfo info) {
    final infoJson = jsonEncode({
      'name': info.name,
      'description': info.description,
      'version': info.version,
      'author': info.author,
      'homepage': info.homepage,
      'rawScript': code,
    });
    return '$musicFreeShimJs\n'
        '$lxShimJs\n'
        '__ql_lx_install(${jsonEncode(infoJson)});\n'
        '(function () {\n'
        '  var module = { exports: {} };\n'
        '  var exports = module.exports;\n'
        '$code\n'
        '})();\n';
  }

  Future<PluginIsolateRuntime> _ensureRuntime() async {
    final existing = _runtime;
    if (existing != null) return existing;
    final runtime = await PluginIsolateRuntime.spawn(
      pluginLabel: meta.platform,
    );
    final info = parseLxHeader(_code);
    final load = await runtime.evaluate(
      asciiEscapeJs(_loadScript(_code, info)),
    );
    if (load.isError) {
      runtime.dispose();
      throw OnlineException(
        '落雪源「${meta.platform}」加载失败：${_shortError(load.result)}',
      );
    }
    _runtime = runtime;
    return runtime;
  }

  bool _initedReady = false;
  bool _initedWaited = false;

  Future<void> _waitInited(PluginIsolateRuntime runtime) async {
    try {
      final result = await runtime.callAsync(
        '__ql_lx_wait_inited(8000)',
        timeout: const Duration(seconds: 10),
      );
      if (!result.isError) {
        final decoded = jsonDecode(result.result);
        if (decoded is Map && decoded['inited'] != null) {
          _initedReady = true;
          final update = decoded['updateAlert'];
          if (update is Map) {
            // 更新提示不弹窗打扰播放：记日志并回调服务层，
            // 管理页标记「有更新」+ 文本查看，不自动打开/
            // 下载，脚本的更新渠道由用户自行处理。
            final log = '${update['log'] ?? ''}'.trim();
            AppLog.info(
              'lx updateAlert source=${meta.platform} '
              'log=${log.length > 120 ? log.substring(0, 120) : log}',
            );
            if (log.isNotEmpty) onUpdateAlert?.call(meta.id, log);
          }
        }
      }
    } catch (_) {
      // 初始化等待失败不阻塞：调用时 handler 不在会明确报错。
      // 超时硬终止过的 runtime 清掉引用，下次调用重建。
      if (runtime.isDead && identical(_runtime, runtime)) _runtime = null;
    }
  }

  /// 调用 musicUrl：返回脚本给的原始结果（应为 URL 字符串，
  /// 校验在服务层）。同脚本串行排队，超时销毁重建。
  Future<Object?> callMusicUrl({
    required String source,
    required String quality,
    required Map<String, dynamic> musicInfo,
  }) {
    if (_disposed) {
      return Future.error(OnlineException('落雪源「${meta.platform}」已被移除'));
    }
    final completer = Completer<Object?>();
    _chain = _chain.then((_) async {
      try {
        completer.complete(
          await _callNow(
            source: source,
            quality: quality,
            musicInfo: musicInfo,
          ),
        );
      } catch (e) {
        completer.completeError(e);
      }
    });
    return completer.future;
  }

  Future<Object?> _callNow({
    required String source,
    required String quality,
    required Map<String, dynamic> musicInfo,
  }) async {
    final runtime = await _ensureRuntime();
    if (!_initedReady && !_initedWaited) {
      // 首次调用等初始化完成（上限与探针一致）；
      // 只等一次，等不到也继续调，handler 在就能解析。
      _initedWaited = true;
      await _waitInited(runtime);
    }
    try {
      final args = jsonEncode({
        'source': source,
        'action': 'musicUrl',
        'info': {'type': quality, 'musicInfo': musicInfo},
      });
      final result = await runtime.callAsync(
        asciiEscapeJs('__ql_lx_call(${jsonEncode(args)})'),
        timeout: callTimeout,
      );
      if (result.isError) {
        throw OnlineException(
          '落雪源「${meta.platform}」调用失败：${_shortError(result.result)}',
        );
      }
      if (result.result.length > 8 * 1024 * 1024) {
        throw const OnlineException('音源返回数据过大，已拒绝');
      }
      final decoded = jsonDecode(result.result);
      if (decoded is Map && decoded['ok'] == true) return decoded['data'];
      final error = decoded is Map ? '${decoded['error'] ?? ''}' : '';
      throw OnlineException(
        error.isEmpty ? '落雪源「${meta.platform}」解析失败' : error,
      );
    } on TimeoutException {
      AppLog.warn('lx plugin timeout platform=${meta.platform} $source');
      _runtime?.dispose();
      _runtime = null;
      _initedReady = false;
      _initedWaited = false;
      throw OnlineException('落雪源「${meta.platform}」响应超时');
    }
  }

  /// 预热：提前加载脚本并等初始化，让脚本的令牌预取
  /// 在用户搜索期间后台完成，点播时不用冷等。
  /// 失败静默：真解析时还会走完整链并明确报错。
  Future<void> prewarm() async {
    if (_disposed) return;
    try {
      final runtime = await _ensureRuntime();
      if (!_initedReady && !_initedWaited) {
        _initedWaited = true;
        await _waitInited(runtime);
      }
    } catch (_) {}
  }

  void dispose() {
    _disposed = true;
    _runtime?.dispose();
    _runtime = null;
  }
}

/// 落雪运行时池：按音源 id 缓存，删音源/停用时失效重建。
class LxRuntimePool {
  LxRuntimePool({this.onUpdateAlert});

  final void Function(String sourceId, String log)? onUpdateAlert;
  final _runtimes = <String, LxRuntime>{};

  Future<LxRuntime> obtain(
    OnlineSourceMeta meta,
    Future<String?> Function() readCode,
  ) async {
    final existing = _runtimes[meta.id];
    if (existing != null) return existing;
    final code = await readCode();
    if (code == null || code.isEmpty) {
      throw OnlineException('落雪源「${meta.platform}」脚本文件不存在');
    }
    final runtime = LxRuntime._(meta, code, onUpdateAlert: onUpdateAlert);
    _runtimes[meta.id] = runtime;
    return runtime;
  }

  void invalidate(String id) {
    _runtimes.remove(id)?.dispose();
  }

  void invalidateAll() {
    for (final r in _runtimes.values) {
      r.dispose();
    }
    _runtimes.clear();
  }
}
