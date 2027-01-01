import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/screens/home_screen.dart';
import 'package:song_dedup/services/scan_coordinator.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('二级页不覆盖外壳的扫描错误回调，卸载后回调仍有效', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // 扫描先读缓存：给 path_provider 一个真实临时目录
    final tmpDir = Directory.systemTemp.createTempSync('qingling_cb_');
    addTearDown(() => tmpDir.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmpDir.path,
        );

    // HomeScreen 内置试听播放器：mock 掉平台通道，免 MissingPlugin 噪音
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'xyz.luan/audioplayers.global',
      'xyz.luan/audioplayers',
    ]) {
      messenger.setMockMethodCallHandler(
        MethodChannel(name),
        (call) async => null,
      );
    }
    messenger.setMockStreamHandler(
      const EventChannel('xyz.luan/audioplayers.global/events'),
      MockStreamHandler.inline(onListen: (args, sink) {}),
    );

    Object? reported;
    void shellCallback(Object e) => reported = e;
    final coordinator = ScanCoordinator(
      scanAll:
          ({
            bool includeShort = false,
            scanAllDirs,
            scanDirs,
            cachedSongs,
            onMediaProgress,
          }) async => throw Exception('扫描炸了'),
    );
    // 外壳先挂回调，再进二级页
    coordinator.onScanError = shellCallback;

    await tester.pumpWidget(
      MaterialApp(home: HomeScreen(coordinator: coordinator)),
    );
    await tester.pump();
    expect(
      coordinator.onScanError,
      same(shellCallback),
      reason: '二级页不得覆盖外壳回调',
    );

    // 退出二级页（卸载）后回调仍是外壳的
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    await tester.pump();
    expect(coordinator.onScanError, same(shellCallback));

    // 卸载后扫描失败仍能报到外壳，不静默（真实 IO 走 runAsync）
    final outcome = await tester.runAsync(() => coordinator.scan());
    expect(outcome, ScanOutcome.failed);
    expect(reported, isNotNull);
    coordinator.dispose();
  });
}
