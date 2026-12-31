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
  final String pluginLabel;
  final _pending = <int, Completer<({bool isError, String result})>>{};
  int _nextId = 0;
  bool _dead = false;
  // 每插件宿主请求并发上限 4，超出排队；dispose 时
  // 取消信号中止全部在途请求，不留孤儿连接。
  static const _maxHostConcurrent = 4;
  int _hostActive = 0;
  final _hostQueue = <Completer<void>>[];
  final _hostCancel = Completer<void>();

  bool get isDead => _dead;

  /// 启动插件 isolate。[entry] 仅测试注入（死循环探针），
  /// 生产恒用 [_pluginIsolateMain]。
  static Future<PluginIsolateRuntime> spawn({
    void Function(SendPort)? entry,
    String pluginLabel = 'unknown',
  }) async {
    final receivePort = ReceivePort();
    final isolate = await Isolate.spawn(
      entry ?? _pluginIsolateMain,
      receivePort.sendPort,
      errorsAreFatal: false,
    );
    final handshake = Completer<SendPort>();
    late PluginIsolateRuntime runtime;
    final sub = receivePort.listen((msg) {
      if (!handshake.isCompleted && msg is SendPort) {
        handshake.complete(msg);
        return;
      }
      runtime._onMessage(msg);
    });
    try {
      final sendPort = await handshake.future.timeout(
        const Duration(seconds: 10),
      );
      runtime = PluginIsolateRuntime._withSub(
        isolate,
        sendPort,
        receivePort,
        sub,
        pluginLabel,
      );
      return runtime;
    } catch (_) {
      isolate.kill(priority: Isolate.immediate);
      await sub.cancel();
      receivePort.close();
      rethrow;
    }
  }

  PluginIsolateRuntime._withSub(
    this._isolate,
    this._sendPort,
    this._receivePort,
    this._sub,
    this.pluginLabel,
  );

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
    if (_hostActive < _maxHostConcurrent) {
      _hostActive++;
      return;
    }
    final waiter = Completer<void>();
    _hostQueue.add(waiter);
    await waiter.future;
    _hostActive++;
  }

  void _releaseHostSlot() {
    _hostActive--;
    if (_hostQueue.isNotEmpty && !_dead) {
      _hostQueue.removeAt(0).complete();
    }
  }

  Future<void> _handleHost(String channel, dynamic args, SendPort reply) async {
    await _acquireHostSlot();
    try {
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
    Duration timeout,
  ) async {
    if (_dead) throw const OnlineException('音源运行时已终止');
    final id = _nextId++;
    final completer = Completer<({bool isError, String result})>();
    _pending[id] = completer;
    _sendPort.send({'id': id, 'type': type, 'code': code});
    try {
      final result = await completer.future.timeout(timeout);
      if (result.isError &&
          result.result.toLowerCase().contains('out of memory')) {
        // 堆超限后 runtime 状态不可信，同超时口径销毁，
        // 下次调用重建，不带病继续跑。
        AppLog.warn('online plugin isolate killed on oom type=$type');
        dispose();
      }
      return result;
    } on TimeoutException {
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

  /// 异步调用（evaluateAsync + handlePromise），超时硬终止。
  Future<({bool isError, String result})> callAsync(
    String code, {
    required Duration timeout,
  }) => _request('callAsync', code, timeout);

  void dispose() {
    if (_dead) return;
    _dead = true;
    if (!_hostCancel.isCompleted) _hostCancel.complete();
    for (final waiter in _hostQueue) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _hostQueue.clear();
    _isolate.kill(priority: Isolate.immediate);
    unawaited(_sub.cancel());
    _receivePort.close();
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(const OnlineException('音源运行时已终止'));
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
  // 堆上限 96MiB：wrapper 不传 memoryLimit，直接构造底层
  // runtime。响应上限 16MiB、桥上多份拷贝，64MiB 可能误杀
  // 大响应插件，先 96MiB 真机再校准。超限 QuickJS 抛
  // out of memory，主 isolate 据此销毁重建（见 _request）。
  final runtime = QuickJsRuntime2(
    stackSize: 1024 * 1024,
    memoryLimit: 96 * 1024 * 1024,
  )..enableHandlePromises();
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
