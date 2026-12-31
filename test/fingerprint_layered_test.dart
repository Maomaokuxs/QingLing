import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/models/duplicate_group.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/fingerprint_cache.dart';
import 'package:song_dedup/services/hash_worker_pool.dart';
import 'package:song_dedup/services/quality_service.dart';
import 'package:song_dedup/services/scan_coordinator.dart';
import 'package:song_dedup/services/settings_service.dart';
import 'package:song_dedup/services/similarity_service.dart';
import 'package:song_dedup/services/spectral_analysis_service.dart';

SongFile mk({
  required String path,
  String title = '',
  String artist = '',
  int durationMs = 200000,
  int sizeBytes = 1000000,
  String ext = 'mp3',
  int bitrate = 0,
}) => SongFile(
  id: 0,
  path: path,
  displayName: path.split('/').last,
  title: title,
  artist: artist,
  album: '',
  durationMs: durationMs,
  sizeBytes: sizeBytes,
  extension: ext,
  realBitrateKbps: bitrate,
);

/// 确定性伪音频字节
Uint8List audioBytes(int len, {int seed = 7}) =>
    Uint8List.fromList(List.generate(len, (i) => (i * seed + i ~/ 251) % 256));

Uint8List id3v2(List<int> payload) {
  final size = payload.length;
  return Uint8List.fromList([
    ...'ID3'.codeUnits,
    3,
    0,
    0,
    (size >> 21) & 0x7F,
    (size >> 14) & 0x7F,
    (size >> 7) & 0x7F,
    size & 0x7F,
    ...payload,
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fp_layered');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => dir.path,
        );
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    await dir.delete(recursive: true);
  });

  Future<File> write(String name, List<int> bytes) async {
    final f = File('${dir.path}/$name');
    await f.writeAsBytes(bytes);
    return f;
  }

  group('分层指纹', () {
    test('快速预筛：同音频改标签同值，不同音频分开', () async {
      final audio = audioBytes(150000);
      final a = await write('a.mp3', [...id3v2(audioBytes(500)), ...audio]);
      final b = await write('b.mp3', [
        ...id3v2(audioBytes(9000, seed: 13)),
        ...audio,
      ]);
      final c = await write('c.mp3', audioBytes(150000, seed: 11));
      expect(
        quickAudioFingerprint(a.path, 'mp3'),
        quickAudioFingerprint(b.path, 'mp3'),
      );
      expect(
        quickAudioFingerprint(a.path, 'mp3'),
        isNot(quickAudioFingerprint(c.path, 'mp3')),
      );
    });

    test('全库唯一音频：预筛后无全哈希候选', () async {
      final songs = <SongFile>[];
      for (var i = 0; i < 20; i++) {
        final f = await write('u$i.mp3', audioBytes(60000, seed: 3 + i * 2));
        songs.add(
          mk(
            path: f.path,
            title: 'unique$i',
            durationMs: 100000 + i * 7000,
            sizeBytes: 60000,
          ),
        );
      }
      final stageMs = <String, int>{};
      final gs = await SimilarityService.groupSimilarSongsWithFingerprint(
        songs,
        stageMs: stageMs,
      );
      expect(gs.where((g) => g.reason == '文件内容一致'), isEmpty);
      expect(stageMs['quickCandidates'], 0);
      expect(stageMs['fileHashCandidates'], 0);
      // 唯一音频不进粗筛，fingerprint 不被填
      expect(songs.every((s) => s.fingerprint.isEmpty), isTrue);
    });

    test('同开头不同结尾：粗筛可区分', () async {
      final audio = audioBytes(200000);
      final other = Uint8List.fromList(audio);
      for (var i = 190000; i < 200000; i++) {
        other[i] = (other[i] + 1) % 256;
      }
      final a = await write('a.mp3', audio);
      final b = await write('b.mp3', other);
      expect(
        coarseAudioFingerprint(a.path, 'mp3'),
        isNot(coarseAudioFingerprint(b.path, 'mp3')),
      );
    });

    test('粗筛同、全哈希不同：拆组不判内容一致', () async {
      // 差异落在三段采样之外：粗筛相同，必须靠全哈希拆开
      final audio = audioBytes(300000);
      final other = Uint8List.fromList(audio);
      other[40000] = (other[40000] + 1) % 256;
      final a = await write('a.mp3', audio);
      final b = await write('b.mp3', other);
      expect(
        coarseAudioFingerprint(a.path, 'mp3'),
        coarseAudioFingerprint(b.path, 'mp3'),
      );
      expect(
        fullAudioFingerprint(a.path, 'mp3'),
        isNot(fullAudioFingerprint(b.path, 'mp3')),
      );

      final songs = [
        mk(path: a.path, title: 'aaa', durationMs: 200000, sizeBytes: 300000),
        mk(path: b.path, title: 'zzz', durationMs: 300000, sizeBytes: 300000),
      ];
      final gs = await SimilarityService.groupSimilarSongsWithFingerprint(
        songs,
      );
      expect(gs.where((g) => g.reason == '文件内容一致'), isEmpty);
    });

    test('改标签同音频命中：ID3v2 大小内容都变', () async {
      final audio = audioBytes(150000);
      final a = await write('a.mp3', [...id3v2(audioBytes(500)), ...audio]);
      final b = await write('b.mp3', [
        ...id3v2(audioBytes(9000, seed: 13)),
        ...audio,
      ]);
      expect(
        coarseAudioFingerprint(a.path, 'mp3'),
        coarseAudioFingerprint(b.path, 'mp3'),
      );
      expect(
        fullAudioFingerprint(a.path, 'mp3'),
        fullAudioFingerprint(b.path, 'mp3'),
      );
    });

    test('改标签同音频命中：FLAC 元数据块与 MP4 moov', () async {
      final audio = audioBytes(120000);
      Uint8List flac(int commentLen) {
        final blocks = <int>[];
        // STREAMINFO 34B 非最后一块
        blocks.addAll([0x00, 0, 0, 34, ...List.filled(34, 0)]);
        // Vorbis comment 最后一块
        blocks.addAll([
          0x84,
          (commentLen >> 16) & 0xFF,
          (commentLen >> 8) & 0xFF,
          commentLen & 0xFF,
          ...audioBytes(commentLen, seed: 3),
        ]);
        return Uint8List.fromList([...'fLaC'.codeUnits, ...blocks, ...audio]);
      }

      final fa = await write('a.flac', flac(100));
      final fb = await write('b.flac', flac(5000));
      expect(
        fullAudioFingerprint(fa.path, 'flac'),
        fullAudioFingerprint(fb.path, 'flac'),
      );

      Uint8List box(String type, List<int> payload) {
        final size = 8 + payload.length;
        return Uint8List.fromList([
          (size >> 24) & 0xFF,
          (size >> 16) & 0xFF,
          (size >> 8) & 0xFF,
          size & 0xFF,
          ...type.codeUnits,
          ...payload,
        ]);
      }

      final ma = await write('a.m4a', [
        ...box('ftyp', 'M4A '.codeUnits),
        ...box('mdat', audio),
        ...box('moov', audioBytes(200)),
      ]);
      final mb = await write('b.m4a', [
        ...box('ftyp', 'M4A '.codeUnits),
        ...box('moov', audioBytes(8000, seed: 5)),
        ...box('mdat', audio),
      ]);
      expect(
        coarseAudioFingerprint(ma.path, 'm4a'),
        coarseAudioFingerprint(mb.path, 'm4a'),
      );
      expect(
        fullAudioFingerprint(ma.path, 'm4a'),
        fullAudioFingerprint(mb.path, 'm4a'),
      );
    });

    test('全哈希相同成组且自动勾选', () async {
      final audio = audioBytes(150000);
      final a = await write('a.mp3', [...id3v2(audioBytes(100)), ...audio]);
      final b = await write('b.mp3', [...id3v2(audioBytes(200)), ...audio]);
      final songs = [
        mk(path: a.path, title: 'aaa', durationMs: 200000, sizeBytes: 150110),
        mk(path: b.path, title: 'zzz', durationMs: 300000, sizeBytes: 150210),
      ];
      final gs = await SimilarityService.groupSimilarSongsWithFingerprint(
        songs,
      );
      expect(gs.length, 1);
      expect(gs.first.reason, '文件内容一致');
      expect(gs.first.noAutoSelect, isFalse);
    });

    test('缓存命中：粗筛与全哈希按路径+mtime+大小', () async {
      final c = await FingerprintCache.load();
      c.storeCoarse('/x/a.mp3', 100, 5000, 'coarse1');
      c.storeFull('/x/a.mp3', 100, 5000, 'full1');
      await c.save();
      final c2 = await FingerprintCache.load();
      expect(c2.lookupCoarse('/x/a.mp3', 100, 5000), 'coarse1');
      expect(c2.lookupFull('/x/a.mp3', 100, 5000), 'full1');
      // mtime 或大小变了不命中
      expect(c2.lookupCoarse('/x/a.mp3', 101, 5000), isNull);
      expect(c2.lookupFull('/x/a.mp3', 100, 5001), isNull);
    });
  });

  group('桥接组复验', () {
    // A 200s、C 204s、B 208s 同标题歌手：A-C、B-C 匹配，A-B 差 8s 不匹配
    SongFile s(String p, int dur) =>
        mk(path: p, title: 'Alpha', artist: 'X', durationMs: dur);

    test('桥接歌删除后旧组降级不再自动勾', () async {
      // 200s/208s 差 8s：Tier1 锚点容差不收；相对差 3.8%
      // 在 Tier3 铁规内，全量只会出模糊组，增量同判定降级。
      final old = DuplicateGroup(
        key: 'k',
        songs: [s('/a.mp3', 200000), s('/b.mp3', 208000)],
        displayTitle: 'Alpha',
        reason: '标题/歌手一致',
      );
      final revalidated = SimilarityService.revalidateGroups([old]);
      expect(revalidated.length, 1);
      expect(revalidated.first.noAutoSelect, isTrue);
      // 增量路径：无新增只有删除时同样复验
      final gs = await SimilarityService.groupIncremental(
        newSongs: const [],
        oldSongs: [s('/a.mp3', 200000), s('/b.mp3', 208000)],
        oldGroups: [old],
        enableFingerprint: false,
      );
      expect(gs.length, 1);
      expect(gs.first.noAutoSelect, isTrue);
    });

    test('只满足弱层证据的旧组降级模糊不自动勾（M8）', () {
      // 200s/204s 差 4s：全量 Tier1 锚点容差 2s 不收，
      // 只会出 Tier3 模糊组；增量复验同判定，降级不自动勾。
      final old = DuplicateGroup(
        key: 'k',
        songs: [s('/a.mp3', 200000), s('/c.mp3', 204000)],
        displayTitle: 'Alpha',
        reason: '标题/歌手一致',
      );
      final gs = SimilarityService.revalidateGroups([old]);
      expect(gs.length, 1);
      expect(gs.first.reason, '标题相似+时长相近');
      expect(gs.first.noAutoSelect, isTrue);
    });

    test('原层两两仍匹配的旧组原样保留', () {
      final old = DuplicateGroup(
        key: 'k',
        songs: [s('/a.mp3', 200000), s('/c.mp3', 201000)],
        displayTitle: 'Alpha',
        reason: '标题/歌手一致',
      );
      final gs = SimilarityService.revalidateGroups([old]);
      expect(gs.length, 1);
      expect(gs.first.noAutoSelect, isFalse);
    });
  });

  group('模糊组不自动勾选', () {
    test('标题相似+时长相近只展示，智能选中跳过', () async {
      SharedPreferences.setMockInitialValues({});
      await SettingsService.load();
      final songs = [
        mk(
          path: '/a.mp3',
          title: 'abcdefghijklmnopqrst',
          artist: 'X',
          durationMs: 200000,
        ),
        mk(
          path: '/b.mp3',
          title: 'abcdefghijklmnopqrstu',
          artist: 'X',
          durationMs: 204000,
        ),
      ];
      final gs = await SimilarityService.groupSimilarSongsWithFingerprint(
        songs,
        enableFingerprint: false,
      );
      expect(gs.length, 1);
      expect(gs.first.reason, '标题相似+时长相近');
      expect(gs.first.noAutoSelect, isTrue);

      final coord = ScanCoordinator();
      coord.groups = gs;
      coord.smartSelect();
      expect(coord.selections[gs.first.key], isEmpty);
    });

    test('确定组保持自动勾选', () async {
      final songs = [
        mk(path: '/a.mp3', title: '夜曲', artist: '周杰伦', durationMs: 200000),
        mk(path: '/b.mp3', title: '夜曲', artist: '周杰伦', durationMs: 201000),
      ];
      final gs = await SimilarityService.groupSimilarSongsWithFingerprint(
        songs,
        enableFingerprint: false,
      );
      expect(gs.length, 1);
      expect(gs.first.noAutoSelect, isFalse);
    });
  });

  group('音质分', () {
    test('opus 不垫底：128k opus 高于 192k MP3 与 128k AAC', () {
      final opus = mk(path: '/a.opus', ext: 'opus', bitrate: 128);
      final mp3 = mk(path: '/b.mp3', ext: 'mp3', bitrate: 192);
      final aac = mk(path: '/c.m4a', ext: 'm4a', bitrate: 128);
      expect(opus.qualityScore, greaterThan(mp3.qualityScore));
      expect(opus.qualityScore, greaterThan(aac.qualityScore));
    });

    test('ALAC 识别为无损：m4a 高码率按无损排名', () {
      final alac = mk(path: '/a.m4a', ext: 'm4a', bitrate: 850);
      final aac = mk(path: '/b.m4a', ext: 'm4a', bitrate: 256);
      final mp3 = mk(path: '/c.mp3', ext: 'mp3', bitrate: 320);
      expect(alac.isLosslessLike, isTrue);
      expect(aac.isLosslessLike, isFalse);
      expect(alac.qualityScore, greaterThan(mp3.qualityScore));
      final sorted = QualityService.sortByRuleDesc([mp3, alac], 'lossless', '');
      expect(sorted.first.path, '/a.m4a');
    });

    test('假无损检测关：低码率 FLAC 不压过真 320k MP3', () {
      final fakeFlac = mk(path: '/a.flac', ext: 'flac', bitrate: 400);
      final mp3 = mk(path: '/b.mp3', ext: 'mp3', bitrate: 320);
      expect(fakeFlac.qualityScore, lessThan(mp3.qualityScore));
      // 真无损仍明显领先
      final trueFlac = mk(path: '/c.flac', ext: 'flac', bitrate: 900);
      expect(trueFlac.qualityScore, greaterThan(mp3.qualityScore));
    });

    test('假无损检测开：假 FLAC 降权', () {
      final fakeFlac = mk(path: '/a.flac', ext: 'flac', bitrate: 900);
      fakeFlac.spectral = const SpectralResult(
        cutoffHz: 16500,
        sampleRate: 44100,
      );
      final mp3 = mk(path: '/b.mp3', ext: 'mp3', bitrate: 320);
      expect(fakeFlac.isFakeLossless, isTrue);
      expect(fakeFlac.effectiveQualityScore, lessThan(mp3.qualityScore));
    });
  });
}
