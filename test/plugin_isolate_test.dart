import 'dart:async';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/plugin_isolate.dart';

/// 死循环探针入口：收到命令就同步死循环，模拟恶意插件
/// while(true){}。主 isolate 必须靠超时 kill 硬终止它。
void _loopEntry(SendPort mainPort) {
  final port = ReceivePort();
  mainPort.send(port.sendPort);
  port.listen((_) {
    while (true) {}
  });
}

void _echoEntry(SendPort mainPort) {
  final port = ReceivePort();
  mainPort.send(port.sendPort);
  port.listen((msg) {
    if (msg is Map) {
      mainPort.send({'id': msg['id'], 'isError': false, 'result': 'ok'});
    }
  });
}

void main() {
  test('同步死循环超时硬终止，主 isolate 不卡死', () async {
    final runtime = await PluginIsolateRuntime.spawn(entry: _loopEntry);
    final sw = Stopwatch()..start();
    await expectLater(
      runtime.evaluate(
        'while(true){}',
        timeout: const Duration(milliseconds: 500),
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(runtime.isDead, isTrue);
    // 主 isolate 仍能正常跑异步任务。
    final value = await Future(() => 42);
    expect(value, 42);
    expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('正常命令往返', () async {
    final runtime = await PluginIsolateRuntime.spawn(entry: _echoEntry);
    final r = await runtime.evaluate('1+1');
    expect(r.isError, isFalse);
    expect(r.result, 'ok');
    runtime.dispose();
    expect(runtime.isDead, isTrue);
  });
}
