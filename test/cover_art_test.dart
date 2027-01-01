import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/media_tags_service.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/native_channels.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('封面读取走 coverArt 且同文件只读一次（缓存）', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(ScanChannel.channel, (call) async {
      expect(call.method, 'coverArt');
      calls++;
      return Uint8List.fromList([1, 2, 3]);
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );

    final a = await CoverArtService.load(1, '/x/a.mp3', 100);
    final b = await CoverArtService.load(1, '/x/a.mp3', 100);
    expect(a, [1, 2, 3]);
    expect(b, [1, 2, 3]);
    expect(calls, 1);
  });

  test('冷启动几百行并发读封面时在途不超过 4（防 Java 堆 OOM）', () async {
    CoverArtService.debugReset();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var active = 0;
    var maxActive = 0;
    messenger.setMockMethodCallHandler(ScanChannel.channel, (call) async {
      active++;
      if (active > maxActive) maxActive = active;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      active--;
      return Uint8List.fromList([1, 2, 3]);
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );

    final results = await Future.wait([
      for (var i = 0; i < 200; i++)
        CoverArtService.load(i, '/x/$i.mp3', 1000 + i, maxSize: 156),
    ]);
    expect(results.every((r) => r != null), isTrue);
    expect(maxActive, lessThanOrEqualTo(CoverArtService.maxConcurrent));
    expect(
      CoverArtService.debugMaxConcurrent,
      lessThanOrEqualTo(CoverArtService.maxConcurrent),
    );
  });

  test('无封面返回 null 不抛错', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      ScanChannel.channel,
      (call) async => null,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );
    expect(await CoverArtService.load(2, '/x/b.mp3', 200), isNull);
  });

  test('磁盘缩略图缓存：清内存后命中磁盘不再读原生，mtime 变失效', () async {
    final dir = await Directory.systemTemp.createTemp('cover_thumbs');
    addTearDown(() => dir.delete(recursive: true));
    CoverArtService.debugDiskDir = dir;
    addTearDown(() => CoverArtService.debugDiskDir = null);
    CoverArtService.debugReset();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(ScanChannel.channel, (call) async {
      calls++;
      return Uint8List.fromList([9, 9, 9]);
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );
    await CoverArtService.load(1, '/x/c.mp3', 100, maxSize: 156, mtime: 111);
    expect(calls, 1);
    CoverArtService.debugReset(); // 模拟冷启动清内存
    final hit = await CoverArtService.load(
      1,
      '/x/c.mp3',
      100,
      maxSize: 156,
      mtime: 111,
    );
    expect(hit, [9, 9, 9]);
    expect(calls, 1, reason: '磁盘命中不应再读原生');
    await CoverArtService.load(1, '/x/c.mp3', 100, maxSize: 156, mtime: 222);
    expect(calls, 2, reason: 'mtime 变了键失效重读');
  });

  test('无封面负缓存：冷启动不重复读原生', () async {
    final dir = await Directory.systemTemp.createTemp('cover_thumbs');
    addTearDown(() => dir.delete(recursive: true));
    CoverArtService.debugDiskDir = dir;
    addTearDown(() => CoverArtService.debugDiskDir = null);
    CoverArtService.debugReset();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(ScanChannel.channel, (call) async {
      calls++;
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );
    expect(await CoverArtService.load(1, '/x/n.mp3', 100, mtime: 1), isNull);
    CoverArtService.debugReset();
    expect(await CoverArtService.load(1, '/x/n.mp3', 100, mtime: 1), isNull);
    expect(calls, 1);
  });

  test('回收站封面走 trashCoverArt 且进磁盘缓存', () async {
    final dir = await Directory.systemTemp.createTemp('cover_thumbs');
    addTearDown(() => dir.delete(recursive: true));
    CoverArtService.debugDiskDir = dir;
    addTearDown(() => CoverArtService.debugDiskDir = null);
    CoverArtService.debugReset();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(ScanChannel.channel, (call) async {
      expect(call.method, 'trashCoverArt');
      calls++;
      return Uint8List.fromList([7, 7]);
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );
    final src = {
      'root': {'type': 'default'},
      'sub': '回收站',
      'name': 'a.mp3',
    };
    expect(await CoverArtService.loadTrash(src, 'a.mp3|100'), [7, 7]);
    CoverArtService.debugReset();
    expect(await CoverArtService.loadTrash(src, 'a.mp3|100'), [7, 7]);
    expect(calls, 1);
  });

  test('预建全库缩略图后跳字母直接命中磁盘', () async {
    final dir = await Directory.systemTemp.createTemp('cover_thumbs');
    addTearDown(() => dir.delete(recursive: true));
    CoverArtService.debugDiskDir = dir;
    addTearDown(() => CoverArtService.debugDiskDir = null);
    CoverArtService.debugReset();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(ScanChannel.channel, (call) async {
      calls++;
      return Uint8List.fromList([5]);
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );
    SongFile song(int i) => SongFile(
      id: i,
      path: '/x/$i.mp3',
      displayName: '$i.mp3',
      title: '$i',
      artist: '',
      album: '',
      durationMs: 1000,
      sizeBytes: 100 + i,
      extension: 'mp3',
      dateModified: 42,
    );
    await CoverArtService.prebuild([for (var i = 0; i < 20; i++) song(i)]);
    expect(calls, 20);
    CoverArtService.debugReset();
    await CoverArtService.load(3, '/x/3.mp3', 103, maxSize: 156, mtime: 42);
    expect(calls, 20, reason: '预建后列表行只读磁盘');
  });

  test('同步命中只查内存：冷启动不读盘，磁盘命中走异步 load', () async {
    final dir = await Directory.systemTemp.createTemp('cover_thumbs');
    addTearDown(() => dir.delete(recursive: true));
    CoverArtService.debugDiskDir = dir;
    addTearDown(() => CoverArtService.debugDiskDir = null);
    CoverArtService.debugReset();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(ScanChannel.channel, (call) async {
      final path = (call.arguments as Map)['path'] as String;
      return path.contains('none') ? null : Uint8List.fromList([9, 9]);
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );
    await CoverArtService.load(1, '/x/has.mp3', 100, maxSize: 156, mtime: 7);
    await CoverArtService.load(2, '/x/none.mp3', 100, maxSize: 156, mtime: 7);
    CoverArtService.debugReset(); // 冷启动：内存清、磁盘留
    // 构建期同步命中只查内存：磁盘有图也不算命中，
    // 不在 build 里同步读盘堵帧。
    final (hitHas, _) = CoverArtService.peekSync(
      '/x/has.mp3',
      100,
      maxSize: 156,
      mtime: 7,
    );
    expect(hitHas, isFalse, reason: '冷启动同步命中不读盘');
    final (hitNone, _) = CoverArtService.peekSync(
      '/x/none.mp3',
      100,
      maxSize: 156,
      mtime: 7,
    );
    expect(hitNone, isFalse, reason: '负缓存同样不走同步读盘');
    // 磁盘命中走异步 load：真图与无封面都读得到，
    // 且回填内存后同步命中恢复。
    expect(
      await CoverArtService.load(1, '/x/has.mp3', 100, maxSize: 156, mtime: 7),
      [9, 9],
    );
    expect(
      await CoverArtService.load(2, '/x/none.mp3', 100, maxSize: 156, mtime: 7),
      isNull,
    );
    final (hitWarm, bytesWarm) = CoverArtService.peekSync(
      '/x/has.mp3',
      100,
      maxSize: 156,
      mtime: 7,
    );
    expect(hitWarm, isTrue);
    expect(bytesWarm, [9, 9]);
    final (hitMiss, _) = CoverArtService.peekSync(
      '/x/never.mp3',
      100,
      maxSize: 156,
      mtime: 7,
    );
    expect(hitMiss, isFalse);
  });

  test('内存缓存条数放宽：预建几百首不互相淘汰', () async {
    CoverArtService.debugReset();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      ScanChannel.channel,
      (call) async => Uint8List.fromList([1]),
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(ScanChannel.channel, null),
    );
    for (var i = 0; i < 400; i++) {
      await CoverArtService.load(i, '/y/$i.mp3', 100, maxSize: 156, mtime: 1);
    }
    final (hit, bytes) = CoverArtService.peekSync(
      '/y/0.mp3',
      100,
      maxSize: 156,
      mtime: 1,
    );
    expect(hit, isTrue);
    expect(bytes, [1]);
  });
}
