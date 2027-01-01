import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter_js_runtime/flutter_js_runtime.dart';

import '../app_log.dart';
import 'online_models.dart';
import 'plugin_host.dart';

/// 插件 JS 运行时隔离进程：每个插件 runtime 跑在独立
/// isolate 里，主 isolate 只发 evaluate/call 命令并等结果。
///
/// 同步死循环（while(true){}）在主 isolate 里会堵死整个
/// 应用且无中断接口；在这里超时直接 Isolate.kill 硬终止，
/// 应用照常响应，下次调用重建新 isolate。宿主 HTTP/zlib
/// 仍由主 isolate 代发（拦局域网/大小封顶不变），插件
/// isolate 只拿到结果字符串。
class PluginIsolateRuntime {
  final Isolate _isolate;
  final SendPort _sendPort;
  final ReceivePort _receivePort;
  final StreamSubscription<dynamic> _sub;
  final ReceivePort _exitPort;
  final ReceivePort _errorPort;
  final List<StreamSubscription<dynamic>> _auxSubs;
  final String pluginLabel;
  final _pending = <int, Completer<({bool isError, String result})>>{};
  int _nextId = 0;
  bool _dead = false;
  // 每插件宿主请求并发上限 4、等待队列上限 16 且
  // 等待超时；全局再设总预算，防多插件一起把宿主
  // 连接与内存吃满。dispose 时排队者直接报错，
  // 不全量放行执行。
  static const _maxHostConcurrent = 4;
  static const _maxHostQueue = 16;
  static const _hostQueueTimeout = Duration(seconds: 20);
  static const _maxGlobalHostConcurrent = 12;
  static const _maxGlobalHostQueue = 48;
  static int _globalHostActive = 0;
  static final _globalHostQueue = <_SlotWaiter>[];
  int _hostActive = 0;
  final _hostQueue = <_SlotWaiter>[];
  final _myGlobalWaiters = <_SlotWaiter>{};
  final _hostCancel = Completer<void>();

  bool get isDead => _dead;

  /// 启动插件 isolate。[entry] 仅测试注入（死循环探针），
  /// 生产恒用 [_pluginIsolateMain]。
  static Future<PluginIsolateRuntime> spawn({
    void Function(SendPort)? entry,
    String pluginLabel = 'unknown',
  }) async {
    final receivePort = ReceivePort();
    final exitPort = ReceivePort();
    final errorPort = ReceivePort();
    final isolate = await Isolate.spawn(
      entry ?? _pluginIsolateMain,
      receivePort.sendPort,
      errorsAreFatal: false,
      onExit: exitPort.sendPort,
      onError: errorPort.sendPort,
    );
    final handshake = Completer<SendPort>();
    PluginIsolateRuntime? runtime;
    var spawnFailed = false;
    void onDead(String why) {
      if (runtime != null) {
        runtime._onIsolateDead(why);
      } else {
        spawnFailed = true;
        if (!handshake.isCompleted) {
          handshake.completeError(const OnlineException('音源启动失败，请重试'));
        }
      }
    }

    final auxSubs = <StreamSubscription<dynamic>>[
      exitPort.listen((_) => onDead('exit')),
      errorPort.listen((msg) {
        AppLog.warn('online plugin isolate error label=$pluginLabel $msg');
        onDead('error');
      }),
    ];
    final sub = receivePort.listen((msg) {
      if (!handshake.isCompleted && msg is SendPort) {
        handshake.complete(msg);
        return;
      }
      runtime?._onMessage(msg);
    });
    try {
      final sendPort = await handshake.future.timeout(
        const Duration(seconds: 10),
      );
      if (spawnFailed) {
        throw const OnlineException('音源启动失败，请重试');
      }
      runtime = PluginIsolateRuntime._withSub(
        isolate,
        sendPort,
        receivePort,
        sub,
        exitPort,
        errorPort,
        auxSubs,
        pluginLabel,
      );
      return runtime;
    } catch (_) {
      isolate.kill(priority: Isolate.immediate);
      await sub.cancel();
      for (final aux in auxSubs) {
        await aux.cancel();
      }
      receivePort.close();
      exitPort.close();
      errorPort.close();
      rethrow;
    }
  }

  PluginIsolateRuntime._withSub(
    this._isolate,
    this._sendPort,
    this._receivePort,
    this._sub,
    this._exitPort,
    this._errorPort,
    this._auxSubs,
    this.pluginLabel,
  );

  /// isolate 自己退出/未捕获错误：标记死亡、在途命令
  /// 与排队宿主请求全部报错，上层据 isDead 重建，
  /// 不带病继续用。
  void _onIsolateDead(String why) {
    if (_dead) return;
    AppLog.warn('online plugin isolate dead label=$pluginLabel why=$why');
    dispose();
  }

  void _onMessage(dynamic msg) {
    if (msg is! Map) return;
    if (msg['type'] == 'host') {
      final reply = msg['reply'];
      if (reply is SendPort) {
        unawaited(
          _handleHost(msg['channel'] as String? ?? '', msg['args'], reply),
        );
      }
      return;
    }
    final id = msg['id'];
    if (id is int) {
      final completer = _pending.remove(id);
      completer?.complete((
        isError: msg['isError'] == true,
        result: '${msg['result'] ?? ''}',
      ));
    }
  }

  Future<void> _acquireHostSlot() async {
    if (_dead) throw const OnlineException('音源已停止，请重试');
    await _acquire(
      active: () => _hostActive,
      bump: (d) => _hostActive += d,
      queue: _hostQueue,
      maxConcurrent: _maxHostConcurrent,
      maxQueue: _maxHostQueue,
    );
    try {
      await _acquire(
        active: () => _globalHostActive,
        bump: (d) => _globalHostActive += d,
        queue: _globalHostQueue,
        maxConcurrent: _maxGlobalHostConcurrent,
        maxQueue: _maxGlobalHostQueue,
        register: _myGlobalWaiters.add,
      );
    } catch (_) {
      _release(
        active: () => _hostActive,
        bump: (d) => _hostActive += d,
        queue: _hostQueue,
      );
      rethrow;
    }
    if (_dead) {
      _releaseHostSlot();
      throw const OnlineException('音源已停止，请重试');
    }
  }

  Future<void> _acquire({
    required int Function() active,
    required void Function(int) bump,
    required List<_SlotWaiter> queue,
    required int maxConcurrent,
    required int maxQueue,
    void Function(_SlotWaiter)? register,
  }) async {
    if (active() < maxConcurrent && queue.isEmpty) {
      bump(1);
      return;
    }
    if (queue.length >= maxQueue) {
      throw const OnlineException('音源请求排队过多，已拒绝');
    }
    final waiter = _SlotWaiter();
    register?.call(waiter);
    queue.add(waiter);
    waiter.timer = Timer(_hostQueueTimeout, () {
      if (queue.remove(waiter) && !waiter.completer.isCompleted) {
        waiter.completer.completeError(const OnlineException('音源请求排队超时'));
      }
    });
    try {
      await waiter.completer.future;
    } finally {
      waiter.timer?.cancel();
    }
    bump(1);
  }

  void _release({
    required int Function() active,
    required void Function(int) bump,
    required List<_SlotWaiter> queue,
  }) {
    bump(-1);
    while (queue.isNotEmpty) {
      final waiter = queue.removeAt(0);
      waiter.timer?.cancel();
      if (!waiter.completer.isCompleted) {
        waiter.completer.complete();
        return;
      }
    }
  }

  void _releaseHostSlot() {
    _release(
      active: () => _globalHostActive,
      bump: (d) => _globalHostActive += d,
      queue: _globalHostQueue,
    );
    _release(
      active: () => _hostActive,
      bump: (d) => _hostActive += d,
      queue: _hostQueue,
    );
  }

  Future<void> _handleHost(String channel, dynamic args, SendPort reply) async {
    try {
      await _acquireHostSlot();
    } catch (e) {
      reply.send(jsonEncode({'__ql_error': '宿主请求失败：$e'}));
      return;
    }
    try {
      if (_dead) throw const OnlineException('音源已停止，请重试');
      final req = args is String
          ? jsonDecode(args) as Map<String, dynamic>
          : Map<String, dynamic>.from(args as Map);
      if (channel == '__ql_http') {
        reply.send(
          jsonEncode(
            await PluginHost.hostHttp(
              req,
              pluginLabel: pluginLabel,
              cancelSignal: _hostCancel.future,
            ),
          ),
        );
      } else if (channel == '__ql_zlib') {
        final op = req['op'] as String? ?? '';
        final data = base64Decode(req['dataBase64'] as String? ?? '');
        if (data.length > 16 * 1024 * 1024) {
          reply.send(jsonEncode({'__ql_error': 'zlib 数据过大，已拒绝'}));
          return;
        }
        final out = PluginHost.zlibTransform(op, data);
        if (out.length > 16 * 1024 * 1024) {
          reply.send(jsonEncode({'__ql_error': 'zlib 结果过大，已拒绝'}));
          return;
        }
        reply.send(jsonEncode({'dataBase64': base64Encode(out)}));
      } else {
        reply.send(jsonEncode({'__ql_error': '未知宿主通道'}));
      }
    } catch (e) {
      reply.send(jsonEncode({'__ql_error': '宿主请求失败：$e'}));
    } finally {
      _releaseHostSlot();
    }
  }

  Future<({bool isError, String result})> _request(
    String type,
    String code,
    Duration timeout, {
    bool killOnTimeout = true,
  }) async {
    if (_dead) throw const OnlineException('音源已停止，请重试');
    if (_pending.length >= 16) {
      throw const OnlineException('音源调用排队过多，已拒绝');
    }
    final id = _nextId++;
    final completer = Completer<({bool isError, String result})>();
    _pending[id] = completer;
    _sendPort.send({'id': id, 'type': type, 'code': code});
    try {
      final result = await completer.future.timeout(timeout);
      final lower = result.result.toLowerCase();
      if (result.isError &&
          (lower.contains('out of memory') ||
              lower.contains('outofmemory') ||
              lower.contains('allocation failed') ||
              lower.contains('memory limit'))) {
        // 堆超限后 runtime 状态不可信，同超时口径销毁，
        // 下次调用重建，不带病继续跑。
        AppLog.warn('online plugin isolate killed on oom type=$type');
        dispose();
      }
      return result;
    } on TimeoutException {
      if (!killOnTimeout) {
        // 初始化等待类调用超时只放弃等待不杀运行时：
        // 脚本可能还在联网初始化，杀掉会让紧接着的
        // 正式调用撞上已终止运行时。迟到回复无处投递，
        // 摘掉 pending 即可；真卡死由正式调用超时硬终止。
        _pending.remove(id);
        AppLog.info('online plugin wait abandoned on timeout type=$type');
        rethrow;
      }
      // 同步死循环硬终止：kill 整个插件 isolate，
      // 主 isolate 不受影响，下次调用重建。
      AppLog.warn('online plugin isolate killed on timeout type=$type');
      dispose();
      rethrow;
    }
  }

  /// 同步 evaluate（加载脚本/探针），超时硬终止。
  Future<({bool isError, String result})> evaluate(
    String code, {
    Duration timeout = const Duration(seconds: 10),
  }) => _request('evaluate', code, timeout);

  /// 异步调用（evaluateAsync + handlePromise），超时硬终止；
  /// [killOnTimeout] 为 false 时超时只放弃等待（初始化等待用）。
  Future<({bool isError, String result})> callAsync(
    String code, {
    required Duration timeout,
    bool killOnTimeout = true,
  }) => _request('callAsync', code, timeout, killOnTimeout: killOnTimeout);

  void dispose() {
    if (_dead) return;
    _dead = true;
    if (!_hostCancel.isCompleted) _hostCancel.complete();
    // 排队者直接报错，不放行全量执行；全局队列里
    // 本运行时的等待者由其超时/完成路径自行清理，
    // 这里只清本插件队列。
    for (final waiter in _hostQueue) {
      waiter.timer?.cancel();
      if (!waiter.completer.isCompleted) {
        waiter.completer.completeError(const OnlineException('音源已停止，请重试'));
      }
    }
    _hostQueue.clear();
    for (final waiter in _myGlobalWaiters) {
      waiter.timer?.cancel();
      _globalHostQueue.remove(waiter);
      if (!waiter.completer.isCompleted) {
        waiter.completer.completeError(const OnlineException('音源已停止，请重试'));
      }
    }
    _myGlobalWaiters.clear();
    _isolate.kill(priority: Isolate.immediate);
    unawaited(_sub.cancel());
    for (final aux in _auxSubs) {
      unawaited(aux.cancel());
    }
    _receivePort.close();
    _exitPort.close();
    _errorPort.close();
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(const OnlineException('音源已停止，请重试'));
      }
    }
    _pending.clear();
  }
}

/// 插件 isolate 入口：建 QuickJS runtime，宿主桥转发回
/// 主 isolate 代发，命令串行处理（同插件本就串行排队）。
void _pluginIsolateMain(SendPort mainPort) {
  final port = ReceivePort();
  mainPort.send(port.sendPort);
  // 不传 memoryLimit：flutter_js_runtime 1.1.0 自带原生库
  // 没有 jsSetMemoryLimit 符号（Android/Linux 实查均缺），
  // 传了 isolate 构造即抛错死亡、所有音源报音源已停止，请重试。
  // 堆上限暂无原生支持，靠超时硬终止+响应/并发上限兜底；
  // OOM 文案检测保留，待原生库补符号再启用上限。
  final runtime = QuickJsRuntime2(stackSize: 1024 * 1024)
    ..enableHandlePromises();
  PluginHost.installWithBridge(runtime, (channel, args) async {
    final replyPort = ReceivePort();
    mainPort.send({
      'type': 'host',
      'channel': channel,
      'args': args,
      'reply': replyPort.sendPort,
    });
    final result = await replyPort.first;
    replyPort.close();
    return '$result';
  });
  port.listen((msg) async {
    if (msg is! Map) return;
    final id = msg['id'];
    final code = msg['code'] as String? ?? '';
    try {
      if (msg['type'] == 'evaluate') {
        final r = runtime.evaluate(code);
        mainPort.send({
          'id': id,
          'isError': r.isError,
          'result': r.stringResult,
        });
      } else if (msg['type'] == 'callAsync') {
        final pending = await runtime.evaluateAsync(code);
        runtime.executePendingJob();
        final r = await runtime.handlePromise(pending);
        mainPort.send({
          'id': id,
          'isError': r.isError,
          'result': r.stringResult,
        });
      }
    } catch (e) {
      mainPort.send({'id': id, 'isError': true, 'result': '$e'});
    }
  });
}

class _SlotWaiter {
  final completer = Completer<void>();
  Timer? timer;
}
