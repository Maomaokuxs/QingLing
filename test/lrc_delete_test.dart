import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/delete_service.dart';
import 'package:song_dedup/services/lrc_scanner.dart';
import 'package:song_dedup/services/native_channels.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory base;
  setUp(() async {
    base = await Directory.systemTemp.createTemp('lrc_delete');
    LrcScanner.testDataDirs = ['${base.path}/data'];
  });
  tearDown(() async {
    LrcScanner.testDataDirs = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DeleteChannel.channel, null);
    await base.delete(recursive: true);
  });

  test('原生异常不把全部当没删：复查分类、未知不回滚', () async {
    final gone = File('${base.path}/gone.lrc')..writeAsStringSync('a' * 50);
    final stay = File('${base.path}/stay.lrc')..writeAsStringSync('b' * 50);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DeleteChannel.channel, (call) async {
          gone.deleteSync();
          throw PlatformException(code: 'DELETE_ERROR');
        });
    final r = await LrcScanner.deleteTargets([
      DeleteTarget(path: gone.path, id: 1, size: 50),
      DeleteTarget(path: stay.path, id: 2, size: 50),
    ]);
    expect(r.deleted, {gone.path});
    expect(r.failed, {stay.path});
    expect(r.rollbackSafe.contains(gone.path), isFalse);
  });
}
