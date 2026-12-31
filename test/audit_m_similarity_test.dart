import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/duplicate_group.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/similarity_service.dart';

SongFile mk({
  required String path,
  String title = '夜曲',
  String artist = '周杰伦',
  int durationMs = 210000,
  int sizeBytes = 8000000,
  String ext = 'mp3',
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
);

Future<List<DuplicateGroup>> runGroup(List<SongFile> songs) =>
    SimilarityService.groupSimilarSongsWithFingerprint(
      songs,
      enableFingerprint: false,
    );

void main() {
  group('审计 M1-M8/M12/M13 相似度', () {
    test('M1 Tier1 锚点拆分：0/1.9/3.8/5.7s 不链式成一组', () async {
      final songs = [
        for (var i = 0; i < 4; i++)
          mk(path: '/a/$i.mp3', durationMs: 200000 + i * 1900),
      ];
      final gs = await runGroup(songs);
      // 锚点 200.0 收 201.9；203.8 与锚点差 3.8 另起，收 205.7
      expect(gs.length, 2);
      expect(gs.every((g) => g.songs.length == 2), isTrue);
      for (final g in gs) {
        final ds = g.songs.map((s) => s.durationMs).toList()..sort();
        expect(ds.last - ds.first, lessThanOrEqualTo(2000));
      }
    });

    test('M2 Tier3 长歌相对容差无 5s 上限：240s 差 6s 仍同组', () async {
      // 标题相似但不全等、歌手同：Tier1 不收（标题不同），
      // Tier2 时长差 >2s 不收，只剩 Tier3。
      final songs = [
        mk(path: '/a/long song version one.mp3', title: 'Long Song Version Alpha', artist: 'Singer', durationMs: 240000),
        mk(path: '/a/long song version two.mp3', title: 'Long Song Version Alphb', artist: 'Singer', durationMs: 246000),
      ];
      final gs = await runGroup(songs);
      expect(gs.length, 1);
      expect(gs.first.reason, '标题相似+时长相近');
      expect(gs.first.noAutoSelect, isTrue);
    });

    test('M2 Tier3 相对差超 5% 不分组：240s 差 13s', () async {
      final songs = [
        mk(path: '/a/long song version one.mp3', title: 'Long Song Version Alpha', artist: 'Singer', durationMs: 240000),
        mk(path: '/a/long song version two.mp3', title: 'Long Song Version Alphb', artist: 'Singer', durationMs: 253000),
      ];
      expect(await runGroup(songs), isEmpty);
    });

    test('M3 未知歌手不桥接互不兼容簇', () async {
      final songs = [
        mk(path: '/a/1.mp3', artist: '周杰伦'),
        mk(path: '/a/2.mp3', artist: '周杰伦'),
        mk(path: '/a/3.mp3', artist: '<unknown>'),
        mk(path: '/a/4.mp3', artist: '林俊杰'),
        mk(path: '/a/5.mp3', artist: '林俊杰'),
      ];
      final gs = await runGroup(songs);
      // 未知只能进一簇；周/林绝不同组
      for (final g in gs) {
        final artists = g.songs.map((s) => s.artist).toSet();
        expect(artists.contains('周杰伦') && artists.contains('林俊杰'), isFalse);
      }
      expect(gs.length, 2);
    });

    test('M4 元数据多簇全 noAutoSelect（含最大簇）', () {
      final songs = [
        mk(path: '/a/1.mp3'),
        mk(path: '/a/2.mp3'),
        mk(path: '/a/3.mp3'),
        mk(path: '/a/4.mp3', title: '夜曲 (Live)'),
        mk(path: '/a/5.mp3', title: '夜曲 (Live)'),
      ];
      final out = SimilarityService.subdivideByMetadata([
        DuplicateGroup(key: 'k', songs: songs, displayTitle: '夜曲', reason: '标题/歌手一致'),
      ]);
      expect(out.length, 2);
      expect(out.every((g) => g.noAutoSelect), isTrue);
    });

    test('M5 chroma 缺失隔离成单首簇，不塞最大簇', () {
      final songs = [mk(path: '/a/1.mp3'), mk(path: '/a/2.mp3'), mk(path: '/a/3.mp3')];
      final fp = List<double>.filled(36, 0)..[0] = 1..[12] = 1..[24] = 1;
      final clusters = SimilarityService.clusterByChroma(songs, {
        '/a/1.mp3': fp,
        '/a/2.mp3': List.of(fp),
      });
      final sizes = clusters.map((c) => c.length).toList()..sort();
      expect(sizes, [1, 2]);
      expect(clusters.firstWhere((c) => c.length == 1).single.path, '/a/3.mp3');
      // 全部缺失：每首单簇
      expect(SimilarityService.clusterByChroma(songs, {}).length, 3);
    });

    test('M6 Tier2 星形两两复验：成员互差 4s 不全同组', () async {
      // 标题归一化相同但歌手不同使 Tier1 拆不开？用标题相近
      // 走 Tier2：种子 200s，候选 198.1 与 201.9 都与种子差
      // 1.9s，但彼此差 3.8s，不能三首同组。
      final songs = [
        mk(path: '/a/song alpha.mp3', title: 'Song Alpha', artist: 'Singer', durationMs: 200000),
        mk(path: '/a/song alpha b.mp3', title: 'Song Alpha', artist: 'Singer', durationMs: 198100),
        mk(path: '/a/song alpha c.mp3', title: 'Song Alpha', artist: 'Singer', durationMs: 201900),
      ];
      final gs = await runGroup(songs);
      for (final g in gs) {
        final ds = g.songs.map((s) => s.durationMs).toList()..sort();
        if (ds.length > 1) {
          expect(ds.last - ds.first, lessThanOrEqualTo(2000),
              reason: '组内任意两首时长差不得超 Tier1/2 容差');
        }
      }
    });

    test('M7 跨桶不漏检：29.9s 与 30.1s 模糊同组', () async {
      final songs = [
        mk(path: '/a/fuzzy song one.mp3', title: 'Fuzzy Song Alpha', artist: 'Singer', durationMs: 29900),
        mk(path: '/a/fuzzy song two.mp3', title: 'Fuzzy Song Alphb', artist: 'Singer', durationMs: 30100),
      ];
      // 时长差 200ms 会先被 Tier2 收（标题相似度需 >=0.9 归一化）
      // 无论哪层，两首必须同组不漏检。
      final gs = await runGroup(songs);
      expect(gs.length, 1);
      expect(gs.first.songs.length, 2);
    });

    test('M7 单例不被 visited 吞：先单例后配对仍成组', () async {
      final songs = [
        mk(path: '/a/unique title here.mp3', title: 'Unique Title Here', artist: 'Singer', durationMs: 100000),
        mk(path: '/a/fuzzy song one.mp3', title: 'Fuzzy Song Alpha', artist: 'Singer', durationMs: 114900),
        mk(path: '/a/fuzzy song two.mp3', title: 'Fuzzy Song Alphb', artist: 'Singer', durationMs: 115100),
      ];
      final gs = await runGroup(songs);
      expect(gs.any((g) => g.songs.length == 2), isTrue);
    });

    test('M8 增量复验同全量：Tier1 组时长差 4s 降级不自动勾', () {
      final g = DuplicateGroup(
        key: 'k',
        songs: [mk(path: '/a/1.mp3'), mk(path: '/a/2.mp3', durationMs: 214000)],
        displayTitle: '夜曲',
        reason: '标题/歌手一致',
      );
      final out = SimilarityService.revalidateGroups([g]);
      expect(out.length, 1);
      expect(out.first.noAutoSelect, isTrue);
    });

    test('M8 增量复验查版本：原版+Live 残组不保留', () {
      final g = DuplicateGroup(
        key: 'k',
        songs: [mk(path: '/a/1.mp3'), mk(path: '/a/2.mp3', title: '夜曲 (Live)')],
        displayTitle: '夜曲',
        reason: '标题/歌手一致',
      );
      expect(SimilarityService.revalidateGroups([g]), isEmpty);
    });

    test('M12 同标题同时长桶不同成员组 key 不碰撞', () async {
      final songs = [
        mk(path: '/a/1.mp3', artist: '周杰伦'),
        mk(path: '/a/2.mp3', artist: '周杰伦'),
        mk(path: '/b/1.mp3', artist: '林俊杰'),
        mk(path: '/b/2.mp3', artist: '林俊杰'),
      ];
      final gs = await runGroup(songs);
      expect(gs.length, 2);
      expect(gs[0].key == gs[1].key, isFalse);
    });

    test('M13 时长 0 不进 Tier1-3', () async {
      final songs = [
        mk(path: '/a/1.mp3', durationMs: 0),
        mk(path: '/a/2.mp3', durationMs: 0),
        mk(path: '/a/3.mp3', durationMs: 210000),
      ];
      expect(await runGroup(songs), isEmpty);
    });
  });
}
