import 'dart:async';
import 'dart:convert';
import 'package:flutter_js_runtime/flutter_js_runtime.dart';

import '../app_log.dart';
import '../app_version.dart';
import 'js_shims.dart';
import 'online_models.dart';
import 'plugin_host.dart';

/// MusicFree 插件运行时：每个插件独立 JS runtime（QuickJS），
/// 注入沙箱 shim 后加载插件代码，方法调用走 __ql_call 桥
/// （参数/结果全 JSON，扩展字段原样往返）。
///
/// 隔离边界：插件只能经宿主代发 HTTP（axios/fetch），
/// require 白名单外一律抛错，碰不到文件系统与数据库。
/// 单次调用超时 [callTimeout]（协议约 10 秒），超时销毁
/// runtime，下次调用重建，不让卡死的插件拖住播放。
class MusicFreeRuntime {
  MusicFreeRuntime._(this.meta, this._code);

  final OnlineSourceMeta meta;
  final String _code;
  JavascriptRuntime? _runtime;
  Future<void> _chain = Future.value();
  bool _disposed = false;

  static const callTimeout = Duration(seconds: 12);

  /// 探针：临时 runtime 加载插件代码，读导出元数据。
  /// 不是 MusicFree 插件（无 platform）或代码报错抛
  /// [OnlineException]，导入流程据此拒绝并提示。
  static Future<Map<String, dynamic>> probe(String code) async {
    final runtime = getJavascriptRuntime(xhr: false);
    try {
      PluginHost.install(runtime);
      await _installEnv(runtime, const {});
      final load = runtime.evaluate(asciiEscapeJs(_loadScript(code)));
      if (load.isError) {
        throw OnlineException('插件加载失败：${_shortError(load.stringResult)}');
      }
      final result = runtime.evaluate('__ql_probe()');
      if (result.isError) {
        throw OnlineException('插件读取失败：${_shortError(result.stringResult)}');
      }
      // 插件返回只当数据解析：超大结果直接拒绝，不进模型层。
      if (result.stringResult.length > 8 * 1024 * 1024) {
        throw const OnlineException('音源返回数据过大，已拒绝');
      }
      final decoded = jsonDecode(result.stringResult);
      if (decoded is! Map) throw const OnlineException('插件格式不正确');
      return Map<String, dynamic>.from(decoded);
    } finally {
      runtime.dispose();
    }
  }

  static String _shortError(String raw) {
    final s = raw.trim();
    return s.length > 160 ? '${s.substring(0, 160)}…' : s;
  }

  static String _loadScript(String code) =>
      '$musicFreeShimJs\n'
      'globalThis.__ql_plugin = (function () {\n'
      '  var module = { exports: {} };\n'
      '  var exports = module.exports;\n'
      '$code\n'
      '  return module.exports;\n'
      '})();\n';

  static Future<void> _installEnv(
    JavascriptRuntime runtime,
    Map<String, String> userVariables,
  ) async {
    var version = '';
    try {
      version = await AppVersion.get();
    } catch (_) {}
    runtime.evaluate(
      asciiEscapeJs(
        'globalThis.env = {'
        '  getUserVariables: function () { return ${jsonEncode(userVariables)}; },'
        "  os: 'android',"
        '  appVersion: ${jsonEncode(version)},'
        "  lang: 'zh-CN'"
        '};',
      ),
    );
  }

  Future<JavascriptRuntime> _ensureRuntime() async {
    final existing = _runtime;
    if (existing != null) return existing;
    final runtime = getJavascriptRuntime(xhr: false);
    PluginHost.install(runtime);
    await _installEnv(runtime, meta.userVariableValues);
    final load = runtime.evaluate(asciiEscapeJs(_loadScript(_code)));
    if (load.isError) {
      runtime.dispose();
      throw OnlineException(
        '音源「${meta.platform}」加载失败：${_shortError(load.stringResult)}',
      );
    }
    _runtime = runtime;
    return runtime;
  }

  /// 调用插件方法（同插件串行排队，QuickJS 单线程不并发进）。
  /// 插件抛错/超时统一成 [OnlineException]，message 可直显。
  Future<Object?> call(String method, List<Object?> args) {
    if (_disposed) {
      return Future.error(OnlineException('音源「${meta.platform}」已被移除'));
    }
    final completer = Completer<Object?>();
    _chain = _chain.then((_) async {
      try {
        completer.complete(await _callNow(method, args));
      } catch (e) {
        completer.completeError(e);
      }
    });
    return completer.future;
  }

  Future<Object?> _callNow(String method, List<Object?> args) async {
    final runtime = await _ensureRuntime();
    try {
      final pending = await runtime.evaluateAsync(
        asciiEscapeJs(
          '__ql_call(${jsonEncode(method)}, ${jsonEncode(jsonEncode(args))})',
        ),
      );
      runtime.executePendingJob();
      final result = await runtime.handlePromise(pending).timeout(callTimeout);
      if (result.isError) {
        throw OnlineException(
          '音源「${meta.platform}」调用失败：${_shortError(result.stringResult)}',
        );
      }
      // 插件返回只当数据解析：超大结果直接拒绝，不进模型层。
      if (result.stringResult.length > 8 * 1024 * 1024) {
        throw const OnlineException('音源返回数据过大，已拒绝');
      }
      final decoded = jsonDecode(result.stringResult);
      if (decoded is Map && decoded['ok'] == true) return decoded['data'];
      final error = decoded is Map ? '${decoded['error'] ?? ''}' : '';
      throw OnlineException(error.isEmpty ? '音源「${meta.platform}」调用失败' : error);
    } on TimeoutException {
      // 卡死的 runtime 直接销毁，下次调用重建。
      AppLog.warn('online plugin timeout platform=${meta.platform} $method');
      _runtime?.dispose();
      _runtime = null;
      throw OnlineException('音源「${meta.platform}」响应超时');
    }
  }

  void dispose() {
    _disposed = true;
    _runtime?.dispose();
    _runtime = null;
  }
}

/// 运行时池：按音源 id 缓存，删音源/改用户变量时失效重建。
class MusicFreeRuntimePool {
  final _runtimes = <String, MusicFreeRuntime>{};

  MusicFreeRuntime? _existing(String id) => _runtimes[id];

  Future<MusicFreeRuntime> obtain(
    OnlineSourceMeta meta,
    Future<String?> Function() readCode,
  ) async {
    final existing = _existing(meta.id);
    if (existing != null) return existing;
    final code = await readCode();
    if (code == null || code.isEmpty) {
      throw OnlineException('音源「${meta.platform}」插件文件不存在');
    }
    final runtime = MusicFreeRuntime._(meta, code);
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
