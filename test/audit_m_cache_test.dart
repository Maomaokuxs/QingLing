import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/chroma_fp_cache.dart';
import 'package:song_dedup/services/fingerprint_cache.dart';
import 'package:song_dedup/services/scan_cache.dart';
import 'package:song_dedup/services/spectral_analysis_service.dart';
import 'package:song_dedup/services/spectral_cache.dart';

SongFile mk({int mtime = 100, int size = 5000, String title = '夜曲'}) =>
    SongFile(
      id: 1, path: '/music/a.mp3', displayName: 'a.mp3', title: title,
      artist: '周杰伦', album: '', durationMs: 210000, sizeBytes: size,
      extension: 'mp3', dateModified: mtime,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('cache_m15');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => dir.path,
        );
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'), null);
    await dir.delete(recursive: true);
  });

  test('M15 指纹缓存 mtime/size 未知不用持久缓存', () async {
    final c = await FingerprintCache.load();
    c.storeCoarse('/x/a.mp3', 0, 5000, 'coarse0');
    c.storeCoarse('/x/b.mp3', 100, 0, 'coarseB');
    c.storeCoarse('/x/c.mp3', 100, 5000, 'coarseC');
    await c.save();
    final c2 = await FingerprintCache.load();
    expect(c2.lookupCoarse('/x/a.mp3', 0, 5000), isNull);
    expect(c2.lookupCoarse('/x/b.mp3', 100, 0), isNull);
    expect(c2.lookupCoarse('/x/c.mp3', 100, 5000), 'coarseC');
    expect(c2.lookupCoarse('/x/c.mp3', 100, 5001), isNull);
    expect(c2.lookupCoarse('/x/c.mp3', 0, 5000), isNull);
  });

  test('M15 频谱缓存绑定 size，mtime 0 不存不用', () async {
    final c = await SpectralCache.load();
    c.store('/x/a.flac', 100, 5000,
        const SpectralResult(cutoffHz: 20000, sampleRate: 44100));
    c.store('/x/b.flac', 0, 5000,
        const SpectralResult(cutoffHz: 16000, sampleRate: 44100));
    await c.save();
    final c2 = await SpectralCache.load();
    expect(c2.lookup('/x/a.flac', 100, 5000), isNotNull);
    expect(c2.lookup('/x/a.flac', 100, 6000), isNull);
    expect(c2.lookup('/x/b.flac', 0, 5000), isNull);
  });

  test('M15 声学缓存绑定 size，mtime 0 不存不用', () async {
    final fp = List<double>.filled(36, 0.1);
    final c = await ChromaFpCache.load();
    c.store('/x/a.flac', 100, 5000, fp);
    c.store('/x/b.flac', 0, 5000, fp);
    await c.save();
    final c2 = await ChromaFpCache.load();
    expect(c2.lookup('/x/a.flac', 100, 5000), isNotNull);
    expect(c2.lookup('/x/a.flac', 100, 6000), isNull);
    expect(c2.lookup('/x/b.flac', 0, 5000), isNull);
  });

  test('M15 增量失效绑元数据：同 mtime/size 改标题算变更', () {
    final diff = ScanCache.splitNewVsOld([mk(title: '晴天')], [mk()]);
    expect(diff.changed.length, 1);
    expect(diff.unchanged, isEmpty);
  });

  test('M15 mtime 0 永不算未变', () {
    final diff = ScanCache.splitNewVsOld([mk(mtime: 0)], [mk(mtime: 0)]);
    expect(diff.changed.length, 1);
  });

  test('M15 全等才未变', () {
    final diff = ScanCache.splitNewVsOld([mk()], [mk()]);
    expect(diff.unchanged.length, 1);
  });
}
