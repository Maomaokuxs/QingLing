import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/js_shims.dart';
import 'package:song_dedup/services/online/lx_shims.dart';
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

  test('随机种子不暴露给插件代码，随机字节走安全流', () {
    // 桌面测试环境跑不了 QuickJS 原生库，这里静态
    // 断言垫片口径；垫片逻辑另经 node 实跑验证
    // （种子全局删除、两次 randomBytes 不同）。
    expect(musicFreeShimJs, contains('delete g.__ql_random_seed'));
    expect(musicFreeShimJs, contains('secureRandomBytes(8)'));
    expect(musicFreeShimJs, contains('secureRandomBytes(Math.max(0, n | 0))'));
    expect(lxShimJs, contains('internal.secureRandomBytes(n)'));
    expect(lxShimJs, isNot(contains('Math.random')));
  });

  test('运行时不传 memoryLimit（原生库缺 jsSetMemoryLimit 符号）', () {
    // flutter_js_runtime 1.1.0 自带原生库无此符号，传了
    // isolate 构造即死、所有音源报运行时已终止（实测）。
    final src = File(
      'lib/services/online/plugin_isolate.dart',
    ).readAsStringSync();
    expect(src, isNot(contains('memoryLimit:')));
  });
}
