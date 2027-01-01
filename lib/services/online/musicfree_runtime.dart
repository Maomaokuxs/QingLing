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
  Future<PluginIsolateRuntime>? _runtimeFuture;
  Future<void> _chain = Future.value();
  bool _disposed = false;
  int _queued = 0;
  int _active = 0;
  DateTime lastUsedAt = DateTime.now();
  bool get isDisposed => _disposed;
  bool get isBusy => _active > 0 || _queued > 0;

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
        throw _pluginError('插件加载失败，请确认选的是有效的插件文件', load.result);
      }
      final result = await runtime.evaluate('__ql_probe()');
      if (result.isError) {
        throw _pluginError('插件读取失败，请确认选的是有效的插件文件', result.result);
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

  /// 插件原话只进日志（写入层脱敏限长），界面只看分类人话。
  static OnlineException _pluginError(String fallback, String raw) {
    AppLog.warn('musicfree plugin raw error', raw);
    return OnlineException(pluginFailureText(raw, fallback));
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

  Future<PluginIsolateRuntime> _ensureRuntime() {
    final existing = _runtime;
    if (existing != null && !existing.isDead) return Future.value(existing);
    if (existing != null) _runtime = null;
    // 并发首调共用同一个建运行时 future，不双建泄漏；
    // 建的过程中被 dispose 的，建完立刻销毁不复活。
    return _runtimeFuture ??= () async {
      try {
        final runtime = await PluginIsolateRuntime.spawn(
          pluginLabel: meta.platform,
        );
        if (_disposed) {
          runtime.dispose();
          throw OnlineException('音源「${meta.platform}」已被移除');
        }
        await _installEnv(runtime, meta.userVariableValues);
        final load = await runtime
            .evaluate(asciiEscapeJs(_loadScript(_code)))
            .catchError((Object e) {
              runtime.dispose();
              throw OnlineException('音源「${meta.platform}」加载超时，已终止');
            });
        if (load.isError) {
          runtime.dispose();
          throw _pluginError('音源「${meta.platform}」加载失败，请稍后再试', load.result);
        }
        if (_disposed) {
          runtime.dispose();
          throw OnlineException('音源「${meta.platform}」已被移除');
        }
        _runtime = runtime;
        return runtime;
      } finally {
        _runtimeFuture = null;
      }
    }();
  }

  /// 调用插件方法（同插件串行排队，QuickJS 单线程不并发进）。
  /// 插件抛错/超时统一成 [OnlineException]，message 可直显。
  Future<Object?> call(String method, List<Object?> args) {
    if (_disposed) {
      return Future.error(OnlineException('音源「${meta.platform}」已被移除'));
    }
    if (_queued >= 8) {
      return Future.error(OnlineException('音源「${meta.platform}」调用排队过多，已拒绝'));
    }
    _queued++;
    lastUsedAt = DateTime.now();
    final completer = Completer<Object?>();
    _chain = _chain.then((_) async {
      _queued--;
      if (_disposed) {
        completer.completeError(OnlineException('音源「${meta.platform}」已被移除'));
        return;
      }
      _active++;
      try {
        completer.complete(await _callNow(method, args));
      } catch (e) {
        completer.completeError(e);
      } finally {
        _active--;
        lastUsedAt = DateTime.now();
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
        throw _pluginError('音源「${meta.platform}」调用失败，请稍后再试', result.result);
      }
      // 插件返回只当数据解析：超大结果直接拒绝，不进模型层。
      if (result.result.length > 8 * 1024 * 1024) {
        throw const OnlineException('音源返回数据过大，已拒绝');
      }
      final decoded = jsonDecode(result.result);
      if (decoded is Map && decoded['ok'] == true) return decoded['data'];
      final error = decoded is Map ? '${decoded['error'] ?? ''}' : '';
      if (error.isEmpty) {
        throw OnlineException('音源「${meta.platform}」调用失败，请稍后再试');
      }
      throw _pluginError('音源「${meta.platform}」调用失败，请稍后再试', error);
    } on TimeoutException {
      // 超时已硬终止插件 isolate，下次调用重建。
      AppLog.warn('online plugin timeout platform=${meta.platform} $method');
      _runtime?.dispose();
      _runtime = null;
      throw OnlineException('音源「${meta.platform}」响应超时');
    } finally {
      // OOM/isolate 死亡后引用清掉，下次调用重建。
      if (_runtime?.isDead ?? false) _runtime = null;
    }
  }

  void dispose() {
    _disposed = true;
    _runtime?.dispose();
    _runtime = null;
  }
}

/// 运行时池：按音源 id 缓存，删音源/改用户变量时
/// 失效重建。并发 obtain 共用同一 future 不双建；
/// obtain 中途被失效的建完即销毁不复活；空闲
/// 超时回收，池大小封顶淘汰最久未用且不忙的。
class MusicFreeRuntimePool {
  final _runtimes = <String, MusicFreeRuntime>{};
  final _pending = <String, Future<MusicFreeRuntime>>{};
  final _generations = <String, int>{};
  Timer? _sweepTimer;
  static const _idleLimit = Duration(minutes: 10);
  static const _maxRuntimes = 8;

  void _ensureSweep() {
    _sweepTimer ??= Timer.periodic(const Duration(minutes: 1), (_) {
      _sweepIdle();
      if (_runtimes.isEmpty && _pending.isEmpty) {
        _sweepTimer?.cancel();
        _sweepTimer = null;
      }
    });
  }

  void _sweepIdle() {
    final now = DateTime.now();
    final idle = [
      for (final e in _runtimes.entries)
        if (!e.value.isBusy && now.difference(e.value.lastUsedAt) > _idleLimit)
          e.key,
    ];
    for (final id in idle) {
      invalidate(id);
    }
  }

  Future<MusicFreeRuntime> obtain(
    OnlineSourceMeta meta,
    Future<String?> Function() readCode,
  ) {
    _ensureSweep();
    _sweepIdle();
    final existing = _runtimes[meta.id];
    if (existing != null && !existing.isDisposed) {
      existing.lastUsedAt = DateTime.now();
      return Future.value(existing);
    }
    final pending = _pending[meta.id];
    if (pending != null) return pending;
    final generation = _generations[meta.id] ?? 0;
    late Future<MusicFreeRuntime> future;
    future = () async {
      try {
        final code = await readCode();
        if (code == null || code.isEmpty) {
          throw OnlineException('音源「${meta.platform}」插件文件不存在');
        }
        final runtime = MusicFreeRuntime._(meta, code);
        if ((_generations[meta.id] ?? 0) != generation) {
          runtime.dispose();
          throw OnlineException('音源「${meta.platform}」已被移除');
        }
        _runtimes[meta.id] = runtime;
        _evictOverflow(keep: meta.id);
        return runtime;
      } finally {
        if (identical(_pending[meta.id], future)) {
          _pending.remove(meta.id);
        }
      }
    }();
    _pending[meta.id] = future;
    return future;
  }

  void _evictOverflow({required String keep}) {
    while (_runtimes.length > _maxRuntimes) {
      String? victim;
      DateTime? oldest;
      for (final e in _runtimes.entries) {
        if (e.key == keep || e.value.isBusy) continue;
        if (oldest == null || e.value.lastUsedAt.isBefore(oldest)) {
          oldest = e.value.lastUsedAt;
          victim = e.key;
        }
      }
      if (victim == null) return;
      invalidate(victim);
    }
  }

  void invalidate(String id) {
    _generations[id] = (_generations[id] ?? 0) + 1;
    _runtimes.remove(id)?.dispose();
  }

  void invalidateAll() {
    for (final id in {..._runtimes.keys, ..._pending.keys}) {
      _generations[id] = (_generations[id] ?? 0) + 1;
    }
    for (final r in _runtimes.values) {
      r.dispose();
    }
    _runtimes.clear();
  }
}
