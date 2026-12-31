import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/data_safety.dart';
import 'package:song_dedup/services/delete_service.dart';
import 'package:song_dedup/services/native_channels.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory base;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('delete_service');
    DeleteService.testDataDirs = ['${base.path}/data'];
  });

  tearDown(() async {
    DeleteService.testDataDirs = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DeleteChannel.channel, null);
    await base.delete(recursive: true);
  });

  File mk(String name, String content) =>
      File('${base.path}/$name')..writeAsStringSync(content * 100);

  void mockNative(Future<Object?> Function(MethodCall) handler) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DeleteChannel.channel, handler);
  }

  test('身份变化拒绝删除（备份 A 不删 B）', () async {
    final a = mk('a.mp3', 'AAAA');
    final identity = await captureIdentity(a.path);
    a.writeAsStringSync('BBBB' * 200); // 路径已被换成另一份
    mockNative((_) async => [a.path]);
    final r = await DeleteService.deleteTargets([
      DeleteTarget(
        path: a.path,
        id: 1,
        size: identity!.size,
        mtimeMs: identity.mtimeMs,
      ),
    ]);
    expect(r.deleted, isEmpty);
    expect(r.failed, {a.path});
    expect(a.existsSync(), isTrue);
  });

  test('数据目录内、目录、符号链接拒绝', () async {
    final inside = File('${base.path}/data/回收站/x.mp3')
      ..createSync(recursive: true)
      ..writeAsStringSync('x');
    final target = mk('t.mp3', 'TTTT');
    final link = Link('${base.path}/link.mp3');
    await link.create(target.path);
    mockNative((_) async => [inside.path, base.path, link.path]);
    final r = await DeleteService.deleteTargets([
      DeleteTarget(path: inside.path, id: 1),
      DeleteTarget(path: base.path, id: 2),
      DeleteTarget(path: link.path, id: 3),
    ]);
    expect(r.deleted, isEmpty);
    expect(r.failed.length, 3);
    expect(inside.existsSync(), isTrue);
    expect(target.existsSync(), isTrue);
  });

  test('原生抛错：删后复查分类，未知不回滚', () async {
    final gone = mk('gone.mp3', 'GGGG');
    final stay = mk('stay.mp3', 'SSSS');
    mockNative((call) async {
      gone.deleteSync(); // 模拟直删部分已删后抛错
      throw PlatformException(code: 'DELETE_ERROR');
    });
    final r = await DeleteService.deleteTargets([
      DeleteTarget(path: gone.path, id: 1, size: gone.lengthSync()),
      DeleteTarget(path: stay.path, id: 2, size: stay.lengthSync()),
    ]);
    expect(r.deleted, {gone.path});
    expect(r.failed, {stay.path});
    expect(r.rollbackSafe, {stay.path});
  });

  test('用户取消系统确认归 cancelled', () async {
    final a = mk('a.mp3', 'AAAA');
    mockNative((_) async => <String>[]); // 取消：回报空、文件还在
    final r = await DeleteService.deleteTargets([
      DeleteTarget(path: a.path, id: 7, size: a.lengthSync()),
    ]);
    expect(r.cancelled, {a.path});
    expect(r.deleted, isEmpty);
  });

  test('回报已删但文件还在归 failed', () async {
    final a = mk('a.mp3', 'AAAA');
    mockNative((_) async => [a.path]);
    final r = await DeleteService.deleteTargets([
      DeleteTarget(path: a.path, id: 7, size: a.lengthSync()),
    ]);
    expect(r.failed, {a.path});
  });
}
