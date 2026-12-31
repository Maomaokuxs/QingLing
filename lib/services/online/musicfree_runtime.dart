import 'dart:async';
import 'dart:convert';

import '../app_log.dart';
import '../app_version.dart';
import 'js_shims.dart';
import 'online_models.dart';
import 'plugin_host.dart';
import 'plugin_isolate.dart';

/// MusicFree 插件运行时：每个插件独立 JS runtime（QuickJS），
/// 注入沙箱 shim 后加载插件代码，方法调用走 __ql_call 桥
/// （参数/结果全 JSON，扩展字段原样往返）。
///
/// 隔离边界：插件只能经宿主代发 HTTP（axios/fetch），
/// require 白名单外一律抛错，碰不到文件系统与数据库。
/// 单次调用超时 [callTimeout]，插件跑在独立 isolate，
/// 超时硬终止该 isolate，下次调用重建，同步死循环
/// 也堵不住应用。
class MusicFreeRuntime {
  MusicFreeRuntime._(this.meta, this._code);

  final OnlineSourceMeta meta;
  final String _code;
  PluginIsolateRuntime? _runtime;
  Future<void> _chain = Future.value();
  bool _disposed = false;

  static const callTimeout = Duration(seconds: 12);

  /// 探针：临时 runtime 加载插件代码，读导出元数据。
  /// 不是 MusicFree 插件（无 platform）或代码报错抛
  /// [OnlineException]，导入流程据此拒绝并提示。
  static Future<Map<String, dynamic>> probe(String code) async {
    final runtime = await PluginIsolateRuntime.spawn(pluginLabel: 'probe');
    try {
      await _installEnv(runtime, const {});
      final load = await runtime.evaluate(asciiEscapeJs(_loadScript(code)));
      if (load.isError) {
        throw OnlineException('插件加载失败：${_shortError(load.result)}');
      }
      final result = await runtime.evaluate('__ql_probe()');
      if (result.isError) {
        throw OnlineException('插件读取失败：${_shortError(result.result)}');
      }
      // 插件返回只当数据解析：超大结果直接拒绝，不进模型层。
      if (result.result.length > 8 * 1024 * 1024) {
        throw const OnlineException('音源返回数据过大，已拒绝');
      }
      final decoded = jsonDecode(result.result);
      if (decoded is! Map) throw const OnlineException('插件格式不正确');
      return Map<String, dynamic>.from(decoded);
    } on TimeoutException {
      throw const OnlineException('插件加载超时，已终止');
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
    PluginIsolateRuntime runtime,
    Map<String, String> userVariables,
  ) async {
    var version = '';
    try {
      version = await AppVersion.get();
    } catch (_) {}
    await runtime.evaluate(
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

  Future<PluginIsolateRuntime> _ensureRuntime() async {
    final existing = _runtime;
    if (existing != null) return existing;
    final runtime = await PluginIsolateRuntime.spawn(
      pluginLabel: meta.platform,
    );
    await _installEnv(runtime, meta.userVariableValues);
    final load = await runtime
        .evaluate(asciiEscapeJs(_loadScript(_code)))
        .catchError((Object e) {
          runtime.dispose();
          throw OnlineException('音源「${meta.platform}」加载超时，已终止');
        });
    if (load.isError) {
      runtime.dispose();
      throw OnlineException(
        '音源「${meta.platform}」加载失败：${_shortError(load.result)}',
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
      final result = await runtime.callAsync(
        asciiEscapeJs(
          '__ql_call(${jsonEncode(method)}, ${jsonEncode(jsonEncode(args))})',
        ),
        timeout: callTimeout,
      );
      if (result.isError) {
        throw OnlineException(
          '音源「${meta.platform}」调用失败：${_shortError(result.result)}',
        );
      }
      // 插件返回只当数据解析：超大结果直接拒绝，不进模型层。
      if (result.result.length > 8 * 1024 * 1024) {
        throw const OnlineException('音源返回数据过大，已拒绝');
      }
      final decoded = jsonDecode(result.result);
      if (decoded is Map && decoded['ok'] == true) return decoded['data'];
      final error = decoded is Map ? '${decoded['error'] ?? ''}' : '';
      throw OnlineException(error.isEmpty ? '音源「${meta.platform}」调用失败' : error);
    } on TimeoutException {
      // 超时已硬终止插件 isolate，下次调用重建。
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
