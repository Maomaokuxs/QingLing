import 'dart:async';
import 'dart:convert';

import '../app_log.dart';
import 'js_shims.dart';
import 'lx_shims.dart';
import 'lx_source.dart';
import 'online_models.dart';
import 'plugin_host.dart';
import 'plugin_isolate.dart';

/// 初始化等待闸门：等待状态绑定具体运行时身份。
/// 运行时重建（超时销毁/OOM/退出）后是新身份，必须
/// 重新等它初始化；旧身份的「等过了/已就绪」不能
/// 让新运行时跳过等待。纯逻辑，可单测。
class InitedWaitGate {
  Object? _token;
  bool _ready = false;
  bool _waited = false;

  bool get ready => _ready;

  /// 是否需要为 [token] 发起等待。同一身份只等一次；
  /// 换了身份自动复位并要求重新等。
  bool begin(Object token) {
    if (!identical(_token, token)) {
      _token = token;
      _ready = false;
      _waited = false;
    }
    if (_ready || _waited) return false;
    _waited = true;
    return true;
  }

  /// 标记 [token] 初始化就绪；迟到的旧身份结果不生效。
  void markReady(Object token) {
    if (identical(_token, token)) _ready = true;
  }

  /// 复位：不带身份全清；带身份只清该身份（防误清新运行时）。
  void reset([Object? token]) {
    if (token != null && !identical(_token, token)) return;
    _token = null;
    _ready = false;
    _waited = false;
  }
}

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
  Future<PluginIsolateRuntime>? _runtimeFuture;
  Future<void> _chain = Future.value();
  bool _disposed = false;
  int _queued = 0;
  int _active = 0;
  DateTime lastUsedAt = DateTime.now();
  bool get isDisposed => _disposed;
  bool get isBusy => _active > 0 || _queued > 0;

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
        throw _pluginError('落雪源加载失败，请确认选的是有效的落雪源脚本', load.result);
      }
      // 代理环境下脚本初始化联网可能慢过 8 秒，放宽到 20 秒；
      // 等待超时不杀运行时，探针结束统一 dispose。
      final result = await runtime.callAsync(
        '__ql_lx_wait_inited(20000)',
        timeout: const Duration(seconds: 25),
        killOnTimeout: false,
      );
      if (result.isError) {
        throw _pluginError('落雪源初始化失败，无法导入', result.result);
      }
      if (result.result.length > 8 * 1024 * 1024) {
        throw const OnlineException('音源返回数据过大，已拒绝');
      }
      final decoded = jsonDecode(result.result);
      if (decoded is! Map) throw const OnlineException('落雪源格式不正确');
      final map = Map<String, dynamic>.from(decoded);
      if (map['inited'] == null) {
        throw const OnlineException('落雪源未完成初始化，无法导入，请确认脚本完整');
      }
      if (map['hasRequestHandler'] != true) {
        throw const OnlineException('落雪源不支持播放解析，无法导入');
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

  /// 插件原话只进日志（写入层脱敏限长），界面只看分类人话。
  static OnlineException _pluginError(String fallback, String raw) {
    AppLog.warn('lx plugin raw error', raw);
    return OnlineException(pluginFailureText(raw, fallback));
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

  Future<PluginIsolateRuntime> _ensureRuntime() {
    final existing = _runtime;
    if (existing != null && !existing.isDead) return Future.value(existing);
    if (existing != null) {
      _runtime = null;
      _resetInited();
    }
    // 并发首调/预热共用同一建运行时 future，不双建；
    // 建的过程中被 dispose 的建完立刻销毁不复活。
    return _runtimeFuture ??= () async {
      try {
        final runtime = await PluginIsolateRuntime.spawn(
          pluginLabel: meta.platform,
        );
        if (_disposed) {
          runtime.dispose();
          throw OnlineException('落雪源「${meta.platform}」已被移除');
        }
        final info = parseLxHeader(_code);
        final load = await runtime.evaluate(
          asciiEscapeJs(_loadScript(_code, info)),
        );
        if (load.isError) {
          runtime.dispose();
          throw _pluginError('落雪源「${meta.platform}」加载失败，请稍后再试', load.result);
        }
        if (_disposed) {
          runtime.dispose();
          throw OnlineException('落雪源「${meta.platform}」已被移除');
        }
        _runtime = runtime;
        return runtime;
      } finally {
        _runtimeFuture = null;
      }
    }();
  }

  final _initedGate = InitedWaitGate();
  Future<void>? _initedFuture;
  PluginIsolateRuntime? _initedFutureRuntime;

  void _resetInited([PluginIsolateRuntime? runtime]) {
    _initedGate.reset(runtime);
    if (runtime == null || identical(_initedFutureRuntime, runtime)) {
      _initedFuture = null;
      _initedFutureRuntime = null;
    }
  }

  Future<void> _waitInitedOnce(PluginIsolateRuntime runtime) {
    // 同一运行时并发等待共用同一 future；重建出的新
    // 运行时身份不同，闸门复位、真等它初始化完成。
    if (identical(_initedFutureRuntime, runtime) && _initedFuture != null) {
      return _initedFuture!;
    }
    if (!_initedGate.begin(runtime)) return Future.value();
    _initedFutureRuntime = runtime;
    return _initedFuture = _waitInited(runtime);
  }

  Future<void> _waitInited(PluginIsolateRuntime runtime) async {
    try {
      // 初始化等待放宽且超时不杀运行时：脚本还在联网
      // 初始化时杀掉 isolate，紧接着的正式调用会撞上
      // 已终止运行时、首次点播必失败。
      final result = await runtime.callAsync(
        '__ql_lx_wait_inited(20000)',
        timeout: const Duration(seconds: 25),
        killOnTimeout: false,
      );
      if (!result.isError) {
        final decoded = jsonDecode(result.result);
        if (decoded is Map && decoded['inited'] != null) {
          _initedGate.markReady(runtime);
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
    } finally {
      // 等待期间运行时死了（OOM/退出/被终止）：清掉引用
      // 与等待状态，重建出的新运行时重新等初始化。
      if (runtime.isDead) {
        if (identical(_runtime, runtime)) _runtime = null;
        _resetInited(runtime);
      }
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
    if (_queued >= 8) {
      return Future.error(OnlineException('落雪源「${meta.platform}」调用排队过多，已拒绝'));
    }
    _queued++;
    lastUsedAt = DateTime.now();
    final completer = Completer<Object?>();
    _chain = _chain.then((_) async {
      _queued--;
      if (_disposed) {
        completer.completeError(OnlineException('落雪源「${meta.platform}」已被移除'));
        return;
      }
      _active++;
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
      } finally {
        _active--;
        lastUsedAt = DateTime.now();
      }
    });
    return completer.future;
  }

  Future<Object?> _callNow({
    required String source,
    required String quality,
    required Map<String, dynamic> musicInfo,
  }) async {
    var runtime = await _ensureRuntime();
    // 首次调用等初始化完成（上限与探针一致）；
    // 只等一次，等不到也继续调，handler 在就能解析。
    await _waitInitedOnce(runtime);
    if (runtime.isDead) {
      // 等待期间运行时死了（OOM/退出）：重建一次再调，
      // 不拿死引用发正式调用。只重建一次防死循环。
      runtime = await _ensureRuntime();
      await _waitInitedOnce(runtime);
      if (runtime.isDead) {
        throw OnlineException('落雪源「${meta.platform}」已停止，请重试');
      }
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
        throw _pluginError('落雪源「${meta.platform}」解析失败，请稍后再试', result.result);
      }
      if (result.result.length > 8 * 1024 * 1024) {
        throw const OnlineException('音源返回数据过大，已拒绝');
      }
      final decoded = jsonDecode(result.result);
      if (decoded is Map && decoded['ok'] == true) return decoded['data'];
      final error = decoded is Map ? '${decoded['error'] ?? ''}' : '';
      if (error.isEmpty) {
        throw OnlineException('落雪源「${meta.platform}」解析失败，请稍后再试');
      }
      throw _pluginError('落雪源「${meta.platform}」解析失败，请稍后再试', error);
    } on TimeoutException {
      AppLog.warn('lx plugin timeout platform=${meta.platform} $source');
      _runtime?.dispose();
      _runtime = null;
      _resetInited();
      throw OnlineException('落雪源「${meta.platform}」响应超时');
    } finally {
      if (_runtime?.isDead ?? false) {
        _runtime = null;
        _resetInited();
      }
    }
  }

  /// 预热：提前加载脚本并等初始化，让脚本的令牌预取
  /// 在用户搜索期间后台完成，点播时不用冷等。
  /// 失败静默：真解析时还会走完整链并明确报错。
  Future<void> prewarm() async {
    if (_disposed) return;
    lastUsedAt = DateTime.now();
    try {
      final runtime = await _ensureRuntime();
      await _waitInitedOnce(runtime);
    } catch (_) {}
  }

  void dispose() {
    _disposed = true;
    _runtime?.dispose();
    _runtime = null;
  }
}

/// 落雪运行时池：按音源 id 缓存，删音源/停用时
/// 失效重建。并发 obtain 共用同一 future 不双建；
/// obtain 中途被失效的建完即销毁不复活；空闲
/// 超时回收，池大小封顶淘汰最久未用且不忙的。
class LxRuntimePool {
  LxRuntimePool({this.onUpdateAlert});

  final void Function(String sourceId, String log)? onUpdateAlert;
  final _runtimes = <String, LxRuntime>{};
  final _pending = <String, Future<LxRuntime>>{};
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

  Future<LxRuntime> obtain(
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
    late Future<LxRuntime> future;
    future = () async {
      try {
        final code = await readCode();
        if (code == null || code.isEmpty) {
          throw OnlineException('落雪源「${meta.platform}」脚本文件不存在');
        }
        final runtime = LxRuntime._(meta, code, onUpdateAlert: onUpdateAlert);
        if ((_generations[meta.id] ?? 0) != generation) {
          runtime.dispose();
          throw OnlineException('落雪源「${meta.platform}」已被移除');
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
