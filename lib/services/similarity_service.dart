import 'dart:isolate';
import 'dart:math';

import '../models/duplicate_group.dart';
import '../models/song_file.dart';
import 'chroma_fp_cache.dart';
import 'chroma_fingerprint_service.dart';
import 'fingerprint_cache.dart';
import 'hash_worker_pool.dart';
import 'quality_service.dart';
import 'spectral_analysis_service.dart';
import 'spectral_cache.dart';
import 'app_log.dart';

/// 每首歌预计算一次的相似度键。
/// 原逻辑在 O(n²) 内层对每对歌曲反复做 toLowerCase/归一化/分词，
/// 大曲库下是主要耗时；预计算后内层只做集合交集。
class _SimKey {
  final String path;
  final int durationMs;
  final String normKey; // _normalizeKey（含歌手）
  final String normTitle; // _normText(标题)
  final String lowerTitle; // (title/displayName).toLowerCase()
  final String lowerName; // displayName.toLowerCase()
  final String artist; // 原始歌手（Tier 3 歌手兼容检查用）
  final Set<String> normTitleBigrams;
  final Set<String> titleBigrams;
  final Set<String> nameBigrams;

  const _SimKey({
    required this.path,
    required this.durationMs,
    required this.normKey,
    required this.normTitle,
    required this.lowerTitle,
    required this.lowerName,
    required this.artist,
    required this.normTitleBigrams,
    required this.titleBigrams,
    required this.nameBigrams,
  });
}

class SimilarityService {
  /// 本轮重复分析失败/尝试计数（#20）：哈希/chroma/频谱
  /// 任一分析失败都计数，扫描完整性据此判定是否盖章，
  /// 部分失败不冒充完整分析。
  static int lastAnalysisFailures = 0;
  static int lastAnalysisTargets = 0;

  /// 分析完整性阈值（纯函数）：失败 >5 或 >尝试数 1%
  /// 视为不完整（与扫描文件失败阈值同口径）。
  static bool analysisIncomplete(int failures, int targets) =>
      failures > 5 || (targets > 0 && failures > targets * 0.01);

  /// 分组逻辑版本号：改动任何分组/细分/兼容判定逻辑时必须 +1。
  /// ScanCache 靠它判断缓存是否过期——版本对不上就丢弃缓存、全量重扫，
  /// 否则一次错分组会靠增量扫描永远复用下去（一次错、次次错）。
  /// 历史：1 = 初始逻辑；2 = 版本关键词加 Live/Remix/不插电/Demo，
  /// 歌手笔误容忍封顶 2 处；3 = Tier 1 时长细拆阈值 15s → 2s
  /// （「以太虚境++」19.2s 与「以太虚境」24.0s 曾被合成一组）；
  /// 4 = Tier 1 组 key 加时长桶（同上两组曾撞 key，selections 互覆）。
  /// 10 = 分层指纹（跳标签粗筛+全哈希复核）、模糊组不自动勾选、
  /// 增量旧组两两复验拆桥接组、音质分修正（opus/ALAC/假无损）；
  /// 11 = 语言版关键词扩充（国语/韩语/日语/粤语等别名归一、
  /// 英文语言名、更多语种），通用"版本"标签被具体标签消解；
  /// 12 = 审计 M1-M8/M12/M13：Tier1 锚点拆分防链式、Tier3
  /// 相对容差去 5s 上限、未知歌手不桥接、多簇全不自动勾选、
  /// chroma 缺失隔离、Tier2/3 入组两两复验、跨桶不漏检、
  /// 增量复验与全量同判定、组 key 带成员哈希、时长 0 不进
  /// Tier1-3。
  static const int groupingVersion = 12;

  /// 主入口：四层递进，每层只处理上层剩下的歌曲。
  ///
  /// 宁可漏过，不可错选：分组时证据不足 → 不分组（漏过）；细分时
  /// 有疑点 → 拆组（漏过）；不确定的组永不自动删除。
  ///
  /// 1. 粗分组：归一化标题相同 + 歌手兼容（最常见：同标题同歌手多版本）。
  ///    歌手完全不同 → 不分组。
  /// 2. 时长锚定：同时长（±2s）+ 歌手兼容 + 标题相近（归一化标题相似度 ≥0.9）
  ///    + 文件大小比合理（≤30x，防时长撞车）→ 跨格式/转码副本。
  /// 3. 模糊匹配：标题相似度（≥0.9）+ 时长相近 + 歌手兼容。
  /// 4. 文件内容哈希全等：字节级相同的副本（文件名不同也认得）。
  ///    注意这是字节哈希不是声学指纹，转码过的认不出——那是第 2 层的事。
  ///
  /// 组内验证层（Tier 1~3 出组后，subdivideByMetadata）：对每个组跑元数据
  /// 兼容检查（脚本/版本关键词/歌手/feat.），有不兼容的对 → 拆成
  /// reason='同名不同版本' 的新组。防 Tier 1 错分一路带下去。
  /// 注意 Tier 4（文件哈希）组不经过这层：字节相同即同一音频，
  /// 元数据差异只是标签差异，不拆。
  ///
  /// 组内元数据版本检测（不走开关，每次扫描都做，纯字符串比对）：
  /// 同名组内用文字脚本/版本关键词/歌手区分不同语言/版本。
  /// 不同版本拆成新组（reason='同名不同版本'，noAutoSelect=true，
  /// 不自动勾选、不进删除项）。chroma 抓旋律，分辨不了同旋律换语言。
  ///
  /// 组内版本细分（enableCrossLingual=true 时）：对 Tier 1 同名组做 chroma
  /// 二次验证，同一录音保留原组，不同版本/语言拆成新组（reason='同名不同版本'，
  /// noAutoSelect=true，不自动勾选、不进删除项）。
  static Future<List<DuplicateGroup>> groupSimilarSongsWithFingerprint(
    List<SongFile> all, {
    double titleThreshold = 0.9,
    int durationToleranceMs = 5000,
    bool enableFingerprint = true,
    bool enableCrossLingual = false,
    bool enableSpectral = false,
    void Function(int done, int total)? onProgress,
    void Function(int done, int total)? onChromaProgress,
    void Function(int done, int total)? onSpectralProgress,
    // 分阶段耗时（毫秒），由调用方传入空 Map，方法内填入，供扫描历史统计。
    Map<String, int>? stageMs,
    // 取消检查点：指纹层批次间检查，取消即停算（结果由调用方丢弃）。
    bool Function()? isCancelled,
  }) async {
    lastAnalysisFailures = 0;
    lastAnalysisTargets = 0;
    if (all.isEmpty) return [];
    // Tier 1~3：同步 CPU 密集计算（O(n²) 字符串比对），在后台 isolate
    // 执行，避免大曲库卡住 UI 线程导致界面冻结/ANR。
    // isolate 消息不支持自定义对象，边界处用 JSON 序列化。
    // 序列化分片让帧：3000 首一口气 toJson 会堵扫描动画帧。
    final songsJson = <Map<String, dynamic>>[];
    for (var i = 0; i < all.length; i++) {
      songsJson.add(all[i].toJson());
      if (i % 600 == 599) await Future<void>.delayed(Duration.zero);
    }
    var sw = Stopwatch()..start();
    final syncOut = await Isolate.run<Map<String, dynamic>>(
      () => _syncTiersJson(<String, dynamic>{
        'songs': songsJson,
        'durationToleranceMs': durationToleranceMs,
        'titleThreshold': titleThreshold,
      }),
    );
    stageMs?['tier123Ms'] = sw.elapsedMilliseconds;
    // 结果转换分片让帧，同上。
    var result = <DuplicateGroup>[];
    final groupsRaw = syncOut['groups'] as List;
    for (var i = 0; i < groupsRaw.length; i++) {
      result.add(
        DuplicateGroup.fromJson(Map<String, dynamic>.from(groupsRaw[i] as Map)),
      );
      if (i % 200 == 199) await Future<void>.delayed(Duration.zero);
    }

    // 组内验证层（见类文档）：Tier 1~3 出组后跑元数据兼容检查，
    // 不兼容的对拆成 reason='同名不同版本' 的新组。不同版本拆出且
    // 不自动勾选，不进删除项。
    sw = Stopwatch()..start();
    result = subdivideByMetadata(result);
    stageMs?['metadataMs'] = sw.elapsedMilliseconds;

    // 组内版本细分（设置页"组内版本细分"开关）：同一标题/歌手下，用 chroma 指纹
    // 区分同一录音与不同版本/语言。不同版本拆出且不自动勾选，不进删除项。
    // 关闭则跳过，扫描更快。
    if (enableCrossLingual) {
      sw = Stopwatch()..start();
      result = await _subdivideTitleGroupsByChroma(
        result,
        onProgress: onChromaProgress,
        isCancelled: isCancelled,
      );
      stageMs?['chromaMs'] = sw.elapsedMilliseconds;
    } else {
      stageMs?['chromaMs'] = 0;
    }

    // Tier 4: 文件内容哈希（可开关，IO 开销大）
    // 候选 = 所有不在最终组里的歌：既包括 Tier 1~3 未分组的 remaining，
    // 也包括被元数据/chroma 细分拆成单首后丢弃的。字节完全相同的文件
    // 必须在这里被抓回——以前只跑 remaining，拆成单首的漏网
    // （三Z-STUDIO (1)(2) 副本案）。字节相同即同一音频，元数据差异
    // 只是标签差异，Tier 4 组不经过元数据细分。
    if (enableFingerprint) {
      final inResult = result.expand((g) => g.songs.map((s) => s.path)).toSet();
      final tier4Candidates = all
          .where((s) => !inResult.contains(s.path))
          .toList();
      stageMs?['tier4Candidates'] = tier4Candidates.length;
      if (tier4Candidates.length >= 2) {
        sw = Stopwatch()..start();
        final gs = await _fileHashGroups(
          tier4Candidates,
          durationToleranceMs,
          onProgress,
          isCancelled: isCancelled,
          stageMs: stageMs,
        );
        stageMs?['fileHashMs'] = sw.elapsedMilliseconds;
        result.addAll(gs);
      } else {
        stageMs?['fileHashMs'] = 0;
      }
    } else {
      stageMs?['tier4Candidates'] = 0;
      stageMs?['fileHashMs'] = 0;
    }

    // 假无损检测（设置页"假无损检测"开关，默认关）：对组内无损文件做
    // 频谱分析，填入 spectral 字段，再按有效音质分重排各组（假 FLAC
    // 降级，不再排第一、不会被保留）。只分析组内文件（待删决策只与
    // 组内比较有关），全库无损不逐个分析。关闭则跳过，扫描更快。
    if (enableSpectral) {
      sw = Stopwatch()..start();
      result = await _analyzeSpectralInGroups(
        result,
        onProgress: onSpectralProgress,
        isCancelled: isCancelled,
      );
      stageMs?['spectralMs'] = sw.elapsedMilliseconds;
    } else {
      stageMs?['spectralMs'] = 0;
    }

    // 按组大小排序：大组优先
    result.sort((a, b) => b.songs.length.compareTo(a.songs.length));
    return result;
  }

  /// 对各组内的无损文件做频谱截止分析（假无损检测）。
  ///
  /// 带缓存（path + mtime 绑定，文件未变直接复用）。分析完把结果
  /// 填到 SongFile.spectral，再按有效音质分重排各组——假无损降级
  /// 后排到真高音质后面，自动勾选就不会误删真货、保留假货。
  static Future<List<DuplicateGroup>> _analyzeSpectralInGroups(
    List<DuplicateGroup> groups, {
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final targets = <SongFile>[];
    for (final g in groups) {
      for (final s in g.songs) {
        if (SpectralAnalysisService.isLosslessExt(s.extension)) {
          targets.add(s);
        }
      }
    }
    if (targets.isEmpty) return groups;
    final cache = await SpectralCache.load();
    var done = 0;
    var changed = false;
    for (final s in targets) {
      if (isCancelled?.call() ?? false) break;
      var r = cache.lookup(s.path, s.dateModified, s.sizeBytes);
      if (r == null) {
        lastAnalysisTargets++;
        r = await SpectralAnalysisService.analyze(s.id, s.path);
        if (r != null) {
          cache.store(s.path, s.dateModified, s.sizeBytes, r);
          changed = true;
        } else {
          lastAnalysisFailures++;
        }
      }
      if (r != null) s.spectral = r;
      done++;
      onProgress?.call(done, targets.length);
    }
    if (changed) await cache.save();
    return groups.map((g) {
      if (g.songs.any((s) => s.isFakeLossless)) {
        return DuplicateGroup(
          key: g.key,
          songs: QualityService.sortByQualityDesc(g.songs),
          displayTitle: g.displayTitle,
          reason: g.reason,
          noAutoSelect: g.noAutoSelect,
        );
      }
      return g;
    }).toList();
  }

  /// 增量分组：重扫时只处理新增/变更文件，旧组直接复用。
  ///
  /// - [newSongs]：新增或内容变更（mtime/size 对不上）的文件；
  /// - [oldSongs]：未变的文件（新鲜元数据）；
  /// - [oldGroups]：已刷新过的旧组（删除/变更已剔除，<2 首已丢弃）。
  ///
  /// 做法：新文件先通过标题 key / 时长窗口找到可能匹配的旧歌
  /// （候选旧歌，含未分组的旧歌），再把"新文件 + 候选旧歌 +
  /// 候选旧歌所在的旧组"取并集，用完整流程
  /// [groupSimilarSongsWithFingerprint] 重算该并集，
  /// 未触碰的旧组原样保留。
  ///
  /// 候选旧歌的覆盖性：Tier 1 要求同标题 key；Tier 2/3 要求时长在
  /// 容差内（±durationToleranceMs 覆盖 Tier 2 的 2s 与 Tier 3 的 5s，
  /// 含标题/文件名相似兜底）；Tier 4 要求哈希相同——同哈希即同字节，
  /// 同字节时长必然相同，也落在时长窗口里。三种情况都被标题/时长
  /// 索引覆盖，新文件不会漏掉与旧文件的重复（除 duration=0 的极端脏数据）。
  static Future<List<DuplicateGroup>> groupIncremental({
    required List<SongFile> newSongs,
    required List<SongFile> oldSongs,
    required List<DuplicateGroup> oldGroups,
    double titleThreshold = 0.9,
    int durationToleranceMs = 5000,
    bool enableFingerprint = true,
    bool enableCrossLingual = false,
    bool enableSpectral = false,
    void Function(int done, int total)? onProgress,
    void Function(int done, int total)? onChromaProgress,
    void Function(int done, int total)? onSpectralProgress,
    // 分阶段耗时（毫秒），透传给全量分组方法，供扫描历史统计。
    Map<String, int>? stageMs,
    bool Function()? isCancelled,
  }) async {
    // 无新增/变更（可能只有删除）：旧组也要复验——桥接歌被删后
    // 剩下成员未必还两两匹配，不复验会残留成组自动勾选。
    if (newSongs.isEmpty) {
      return revalidateGroups(
        oldGroups,
        titleThreshold: titleThreshold,
        durationToleranceMs: durationToleranceMs,
      );
    }

    // 候选旧歌：与任一新文件同标题 key，或时长在 ±durationToleranceMs 内。
    // 覆盖性：Tier 1 要求同标题 key；Tier 2 要求时长 ±2s；
    // Tier 3 要求时长 ±durationToleranceMs（标题/文件名相似兜底都走这条）；
    // Tier 4 要求哈希相同——同哈希即同字节，同字节时长必然相同，
    // 也落在时长窗口里。三种情况都被标题/时长索引覆盖，
    // 新文件不会漏掉与旧文件的重复（除 duration=0 的极端脏数据）。
    final titleIndex = <String, List<SongFile>>{};
    for (final s in oldSongs) {
      final key = _normText(s.title.isNotEmpty ? s.title : s.displayName);
      if (key.length >= 2) {
        titleIndex.putIfAbsent(key, () => []).add(s);
      }
    }
    final matchedOld = <SongFile>[];
    final matchedOldPaths = <String>{};
    void addMatched(SongFile s) {
      if (matchedOldPaths.add(s.path)) matchedOld.add(s);
    }

    for (final n in newSongs) {
      final key = _normText(n.title.isNotEmpty ? n.title : n.displayName);
      if (key.length >= 2) {
        for (final s in titleIndex[key] ?? const <SongFile>[]) {
          addMatched(s);
        }
      }
      for (final s in oldSongs) {
        // Tier3 容差为相对 5%（下限 2s、无上限）：长歌差 6s 以上
        // 也可能同组，候选窗口必须同宽，否则增量漏检（M2）。
        // 时长 0 不进 Tier1-3，只能靠标题 key 进候选给 Tier4。
        if (s.durationMs > 0 &&
            n.durationMs > 0 &&
            (s.durationMs - n.durationMs).abs() <=
                _tier3DurationTolerance(s.durationMs, n.durationMs)) {
          addMatched(s);
        }
      }
    }

    // 被触碰的旧组：含任一候选旧歌。未触碰的旧组原样保留。
    final untouched = <DuplicateGroup>[];
    final touchedSongs = <SongFile>[];
    for (final grp in oldGroups) {
      if (grp.songs.any((s) => matchedOldPaths.contains(s.path))) {
        touchedSongs.addAll(grp.songs);
      } else {
        untouched.add(grp);
      }
    }

    // 并集重算：新文件 + 候选旧歌（含未分组的旧歌，新文件可能与它们重复）
    // + 被触碰旧组的全部歌曲。并集通常很小，全量流程便宜，
    // 且 Tier 1 的时长拆分、歌手聚类、细分等逻辑与全量扫描完全一致。
    final subset = <SongFile>[];
    final seen = <String>{};
    for (final s in [...newSongs, ...matchedOld, ...touchedSongs]) {
      if (seen.add(s.path)) subset.add(s);
    }
    final rederived = await groupSimilarSongsWithFingerprint(
      subset,
      titleThreshold: titleThreshold,
      durationToleranceMs: durationToleranceMs,
      enableFingerprint: enableFingerprint,
      enableCrossLingual: enableCrossLingual,
      enableSpectral: enableSpectral,
      onProgress: onProgress,
      onChromaProgress: onChromaProgress,
      onSpectralProgress: onSpectralProgress,
      stageMs: stageMs,
      isCancelled: isCancelled,
    );

    // 未触碰旧组同样复验：桥接成员删除/变更后组可能已不成立。
    final result = [
      ...revalidateGroups(
        untouched,
        titleThreshold: titleThreshold,
        durationToleranceMs: durationToleranceMs,
      ),
      ...rederived,
    ];
    result.sort((a, b) => b.songs.length.compareTo(a.songs.length));
    return result;
  }

  /// Tier 1~3 的同步分组逻辑，仅在后台 isolate 内执行。
  /// 入参/返回值均为 JSON 兼容类型；内部只调用纯静态方法。
  static Map<String, dynamic> _syncTiersJson(Map<String, dynamic> args) {
    final songs = (args['songs'] as List)
        .map((e) => SongFile.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList();
    final durationToleranceMs = args['durationToleranceMs'] as int;
    final titleThreshold = (args['titleThreshold'] as num).toDouble();

    final result = <DuplicateGroup>[];
    var remaining = List<SongFile>.from(songs);

    void takeTier(List<DuplicateGroup> Function(List<SongFile>) tier) {
      if (remaining.isEmpty) return;
      final gs = tier(remaining);
      if (gs.isEmpty) return;
      final grouped = gs.expand((g) => g.songs.map((s) => s.path)).toSet();
      result.addAll(gs);
      remaining = remaining.where((s) => !grouped.contains(s.path)).toList();
    }

    // Tier 1: 粗分组
    takeTier((ss) => _coarseGroup(ss, durationToleranceMs));
    // Tier 2: 时长锚定（跨格式）
    takeTier(_durationAnchored);
    // Tier 3: 模糊匹配（分桶）
    takeTier((ss) => _fuzzyBucketed(ss, titleThreshold, durationToleranceMs));

    return {
      'groups': result.map((g) => g.toJson()).toList(),
      'remaining': remaining.map((s) => s.toJson()).toList(),
    };
  }

  /// 构造预计算的相似度键
  static _SimKey _simKeyOf(SongFile s) {
    final lt = (s.title.isNotEmpty ? s.title : s.displayName).toLowerCase();
    final ln = s.displayName.toLowerCase();
    final nt = _normText(s.title.isNotEmpty ? s.title : s.displayName);
    return _SimKey(
      path: s.path,
      durationMs: s.durationMs,
      normKey: _normalizeKey(s),
      normTitle: nt,
      lowerTitle: lt,
      lowerName: ln,
      artist: s.artist,
      normTitleBigrams: _bigrams(nt),
      titleBigrams: _bigrams(lt),
      nameBigrams: _bigrams(ln),
    );
  }

  static Set<String> _bigrams(String s) {
    final set = <String>{};
    for (var i = 0; i < s.length - 1; i++) {
      set.add(s.substring(i, i + 2));
    }
    return set;
  }

  // ---------- Tier 1: 粗分组 ----------
  //
  // 按归一化标题粗分组，桶内再按歌手兼容聚类（并查集）：同标题但
  // 歌手完全不同 → 不分组（宁可漏过）。歌手包含且人数差不大/笔误
  // 视为兼容；子集人数差 >= 2x 或 >= 3 人 → 不兼容，拆组。
  // 组 key 取首歌的 _normalizeKey（标题::歌手）+ 时长桶（2s 桶，
  // 与 Tier 2 同格式）：同标题不同时长的组 key 不能撞，否则
  // selections/忽略/缓存按 key 存取时会互相覆盖。
  static List<DuplicateGroup> _coarseGroup(
    List<SongFile> all,
    int durationToleranceMs,
  ) {
    // 先按归一化标题粗分组（去符号、去空格小写）
    final Map<String, List<SongFile>> coarse = {};
    for (final s in all) {
      // 时长 0/负数是脏数据：无时长证据不进 Tier1-3（M13），
      // 只能靠 Tier4 字节哈希判同。
      if (s.durationMs <= 0) continue;
      final key = _normText(s.title.isNotEmpty ? s.title : s.displayName);
      // 空或单字 key 不参与粗分组，避免不同名歌曲因空串碰撞
      if (key.length < 2) continue;
      coarse.putIfAbsent(key, () => []).add(s);
    }

    final result = <DuplicateGroup>[];
    for (final entry in coarse.entries) {
      if (entry.value.length < 2) continue;
      // 歌手兼容聚类：同标题但歌手完全不同的歌分到不同簇
      final artistClusters = _clusterByArtistCompatible(entry.value);
      for (final cluster in artistClusters) {
        if (cluster.length < 2) continue;
        // 再按时长细拆：同标题同歌手但时长差 >2s 很可能不是同一首，拆成子组。
        // 同一录音转不同格式的时长差来自编码器填充，通常 <1s；Tier 2 也是 ±2s。
        // 曾用 durationToleranceMs*3（15s），「以太虚境++」（19.2s）与
        // 「以太虚境」（24.0s）差 4.8s 拆不开、合成一组导致错删整首。
        final subGroups = _splitByDuration(cluster, 2000);
        for (final g in subGroups) {
          if (g.length < 2) continue;
          final sorted = QualityService.sortByQualityDesc(g);
          result.add(
            DuplicateGroup(
              // key 带时长桶（与 Tier 2 同格式）：同标题不同时长的组
              // （如「以太虚境++」19.2s 与「以太虚境」24.0s）归一化
              // 标题相同，不带时长桶会撞 key，selections Map 里后一组
              // 覆盖前一组，以太虚境 6 首全变保留、总数还重复计数。
              // 桶宽 2000ms 与上方细拆容差一致，拆开的组桶一定不同。
              key: _groupKey(
                '${_normalizeKey(sorted.first)}::${sorted.first.durationMs ~/ 2000}',
                sorted,
              ),
              songs: sorted,
              displayTitle: _displayTitle(sorted.first),
              reason: '标题/歌手一致',
            ),
          );
        }
      }
    }
    return result;
  }

  /// 按歌手兼容聚类（并查集）：兼容即同簇。空/未知歌手视为兼容，
  /// 无法判断时不拆（宁可漏过）。
  static List<List<SongFile>> _clusterByArtistCompatible(List<SongFile> songs) {
    // 贪心团聚类（M3）：入簇须与簇内每个成员歌手兼容，未知歌手
    // 只与未知/同簇全员兼容时才入簇，绝不作桥把两个互不兼容的
    // 已知歌手簇传递闭包连起来（旧并查集单链会误合并）。
    // 顺序稳定：已知歌手优先作种子，未知最后分配——未知歌若先
    // 成簇，后来的已知歌会被迫二选一；已知簇先成形，未知歌
    // 只能加入与全员兼容的那一簇，多个候选时取第一簇且该簇
    // 之后不再接收与它不兼容的已知歌（团判定保证）。
    bool unknownArtist(SongFile s) {
      final n = _normText(s.artist);
      return n.isEmpty ||
          n == 'unknown' ||
          n == 'unknownartist' ||
          n.length < 2;
    }

    final ordered = [
      ...songs.where((s) => !unknownArtist(s)),
      ...songs.where(unknownArtist),
    ];
    final clusters = <List<SongFile>>[];
    for (final s in ordered) {
      var placed = false;
      for (final c in clusters) {
        if (c.every((m) => artistsCompatible(m.artist, s.artist))) {
          c.add(s);
          placed = true;
          break;
        }
      }
      if (!placed) clusters.add([s]);
    }
    return clusters;
  }

  // ---------- Tier 2: 时长锚定（跨格式/转码） ----------

  /// 同一首歌转成不同格式/码率后，标题可能略有差异、文件哈希完全不同，
  /// 但时长几乎不变（±2s 内）。按 2s 时长桶分组，桶内标题相近即判重复。
  ///
  /// 宁可漏过：只时长相同 → 不分组（防时长撞车）。还要求歌手兼容
  /// （同标题不同歌手是不同版本）+ 文件大小比合理（≤30x；WAV 对
  /// 低码率 MP3 约 22x，超过即异常，宁可漏过）。
  static List<DuplicateGroup> _durationAnchored(List<SongFile> songs) {
    const bucketMs = 2000;
    final buckets = <int, List<SongFile>>{};
    for (final s in songs) {
      if (s.durationMs <= 0) continue; // M13：无时长不进 Tier2
      buckets.putIfAbsent(s.durationMs ~/ bucketMs, () => []).add(s);
    }
    final keys = buckets.keys.toList()..sort();
    final result = <DuplicateGroup>[];
    final grouped = <String>{};

    for (var i = 0; i < keys.length; i++) {
      // 相似度键预计算一次：O(n²) 内层不再反复 normalize/分词
      final simKeys = <String, _SimKey>{};
      _SimKey kOf(SongFile s) =>
          simKeys.putIfAbsent(s.path, () => _simKeyOf(s));

      // 滑窗合并相邻桶，处理桶边界（1999ms 与 2001ms 本是同一首）
      final window = <SongFile>[];
      for (var k = i; k <= i + 1 && k < keys.length; k++) {
        if (keys[k] - keys[i] <= 1) window.addAll(buckets[keys[k]]!);
      }
      final local = window.where((s) => !grouped.contains(s.path)).toList();
      final visited = <String>{};
      for (var a = 0; a < local.length; a++) {
        if (visited.contains(local[a].path)) continue;
        final cur = <SongFile>[local[a]];
        visited.add(local[a].path);
        for (var b = a + 1; b < local.length; b++) {
          if (visited.contains(local[b].path)) continue;
          // 入组两两复验（M6）：候选须与组内每个成员都满足
          // 时长/歌手/大小比/判同，星形只比种子会让成员互差
          // 达 4s、歌手互不兼容也同组。
          final ok = cur.every(
            (m) =>
                (m.durationMs - local[b].durationMs).abs() <= bucketMs &&
                artistsCompatible(m.artist, local[b].artist) &&
                _sizeRatioPlausible(m, local[b]) &&
                _sameSongLooseKey(kOf(m), kOf(local[b])),
          );
          if (ok) {
            cur.add(local[b]);
            visited.add(local[b].path);
          }
        }
        if (cur.length >= 2) {
          final sorted = QualityService.sortByQualityDesc(cur);
          result.add(
            DuplicateGroup(
              key: _groupKey(
                'dur::${_normalizeKey(sorted.first)}::${sorted.first.durationMs ~/ bucketMs}',
                sorted,
              ),
              songs: sorted,
              displayTitle: _displayTitle(sorted.first),
              reason: '跨格式/转码重复',
            ),
          );
          grouped.addAll(cur.map((s) => s.path));
        }
      }
    }
    return result;
  }

  /// 判同：归一化 key 全等，或归一化标题相似度 ≥ 0.9。
  /// 调用方已保证两者时长在 ±2s 内。
  ///
  /// 注意：旧逻辑用原始标题相似度 ≥ 0.6，太松——"testsongA"/"testsongB"
  /// （不同音频、仅一字之差）bi-gram 相似度 0.875，会被误判为跨格式重复。
  /// 改用归一化标题（去括号/空格/符号，抓住"标题 (Remastered)"这类合法
  /// 差异）+ 0.9 阈值，一字之差的不同歌能被挡住。
  static bool _sameSongLooseKey(_SimKey a, _SimKey b) {
    if (a.normKey.length >= 2 && a.normKey == b.normKey) return true;
    if (a.normTitle.length < 2 || b.normTitle.length < 2) return false;
    return _simOf(
          a.normTitle,
          b.normTitle,
          a.normTitleBigrams,
          b.normTitleBigrams,
        ) >=
        0.9;
  }

  /// 文件大小比是否合理：同一录音转码后，大小比由码率比决定。
  /// WAV(1411kbps) 对 64kbps MP3 约 22x；超过 30x 即异常（如 100KB
  /// 对 50MB），宁可漏过。任一方大小未知（0）时无法判断，不拦截。
  static bool _sizeRatioPlausible(SongFile a, SongFile b) {
    if (a.sizeBytes <= 0 || b.sizeBytes <= 0) return true;
    final big = a.sizeBytes > b.sizeBytes ? a.sizeBytes : b.sizeBytes;
    final small = a.sizeBytes < b.sizeBytes ? a.sizeBytes : b.sizeBytes;
    return big / small <= 30;
  }

  // ---------- Tier 3: 模糊匹配（时长分桶） ----------

  /// 原来 leftovers > 800 就整个跳过模糊匹配（静默降级）。
  /// 改按 15s 时长分桶 + 滑窗，只在桶内两两比较：O(n²) → O(n·k)，
  /// 曲库再大也不用跳过。
  static List<DuplicateGroup> _fuzzyBucketed(
    List<SongFile> songs,
    double titleThreshold,
    int durationToleranceMs,
  ) {
    // 分桶窗口（M2/M7）：容差 = max(2s, 较长一方 5%)，长歌
    // 容差可达几十秒，固定 15s 桶+相邻窗会漏检。按时长排序
    // 滑窗：种子时长 d 的候选上限满足 x-d <= max(2s, 5%x)，
    // 即 x <= max(d+2s, d/0.95)；窗口内逐个比，跨桶不漏。
    // visited 只记已入组成员：未入组的单例不能被全局 visited
    // 吞掉（旧实现 29.9s/30.1s 跨桶永不相遇，M7）。
    final sorted = songs.where((s) => s.durationMs > 0).toList()
      ..sort((a, b) => a.durationMs.compareTo(b.durationMs));
    final simKeys = <String, _SimKey>{};
    _SimKey kOf(SongFile s) => simKeys.putIfAbsent(s.path, () => _simKeyOf(s));
    final result = <DuplicateGroup>[];
    final grouped = <String>{};
    for (var a = 0; a < sorted.length; a++) {
      final sa = sorted[a];
      if (grouped.contains(sa.path)) continue;
      final cur = <SongFile>[sa];
      final limit = max(sa.durationMs + 2000, (sa.durationMs / 0.95).ceil());
      for (var b = a + 1; b < sorted.length; b++) {
        final sb = sorted[b];
        if (sb.durationMs > limit) break;
        if (grouped.contains(sb.path)) continue;
        // 入组两两复验（M6）：与组内每个成员都相似才入组。
        if (cur.every((m) => _isSimilarKey(kOf(m), kOf(sb), titleThreshold))) {
          cur.add(sb);
        }
      }
      if (cur.length >= 2) {
        grouped.addAll(cur.map((s) => s.path));
        final byQuality = QualityService.sortByQualityDesc(cur);
        result.add(
          DuplicateGroup(
            key: _groupKey(
              'fuzzy::${_normalizeKey(byQuality.first)}::${byQuality.first.durationMs ~/ 2000}',
              byQuality,
            ),
            songs: byQuality,
            displayTitle: _displayTitle(byQuality.first),
            reason: '标题相似+时长相近',
            // 模糊组证据不足：只展示不自动勾选（智能选中同样跳过），
            // 用户手动确认。确定组（标题歌手时长全对/全哈希一致）
            // 才自动勾。
            noAutoSelect: true,
          ),
        );
      }
    }
    return result;
  }

  // ---------- Tier 4: 分层文件指纹 ----------

  /// 旧组复验（增量/局部扫描）：成员必须两两仍匹配才保留整组。
  ///
  /// 桥接组问题：A 与桥 C 像、B 与 C 像凑成一组，C 删除或变更后
  /// A、B 未必还匹配；旧逻辑原样复用旧组会残留自动勾选。
  /// 复验按贪心团拆分：每团内两两匹配才成立，单首丢弃；
  /// 拆出的团保留原 reason 与 noAutoSelect（模糊团仍不自动勾）。
  /// 公开以便测试。
  static List<DuplicateGroup> revalidateGroups(
    List<DuplicateGroup> groups, {
    double titleThreshold = 0.9,
    int durationToleranceMs = 5000,
  }) {
    final out = <DuplicateGroup>[];
    for (final g in groups) {
      if (g.songs.length < 2) continue;
      bool matches(SongFile a, SongFile b) => _pairStillMatches(
        a,
        b,
        g.reason,
        titleThreshold,
        durationToleranceMs,
      );
      // 弱层证据：全量扫描下能以任一层（Tier1/2/3）成组。
      // 只满足弱层的残组降级为模糊组不自动勾选（M8）：如
      // Tier1 组时长差 4s，全量只会出 Tier3 模糊组，增量
      // 不能保留 Tier1 的自动勾选，也不应直接丢弃。
      bool matchesAny(SongFile a, SongFile b) => _pairStillMatches(
        a,
        b,
        '同名不同版本',
        titleThreshold,
        durationToleranceMs,
      );
      bool isClique(List<SongFile> songs, bool Function(SongFile, SongFile) f) {
        for (var i = 0; i < songs.length; i++) {
          for (var j = i + 1; j < songs.length; j++) {
            if (!f(songs[i], songs[j])) return false;
          }
        }
        return true;
      }

      if (g.reason == '文件内容一致' || isClique(g.songs, matches)) {
        // 文件内容组 matches 即全哈希判定；其余原层两两成立才原样保留。
        if (isClique(g.songs, matches)) {
          out.add(g);
          continue;
        }
      }
      // 贪心拆团（弱层证据）：按音质序取种子，只收与团内
      // 每个成员都匹配的；拆出/降级的团一律不自动勾选。
      final pool = QualityService.sortByQualityDesc(g.songs);
      final used = <String>{};
      var part = 0;
      for (final seed in pool) {
        if (used.contains(seed.path)) continue;
        final members = [seed];
        used.add(seed.path);
        for (final cand in pool) {
          if (used.contains(cand.path)) continue;
          if (members.every((m) => matchesAny(m, cand))) {
            members.add(cand);
            used.add(cand.path);
          }
        }
        if (members.length < 2) continue;
        final strong = isClique(members, matches);
        out.add(
          DuplicateGroup(
            key: _groupKey('${g.key}::reval$part', members),
            songs: QualityService.sortByQualityDesc(members),
            displayTitle: g.displayTitle,
            reason: strong ? g.reason : '标题相似+时长相近',
            noAutoSelect: true,
          ),
        );
        part++;
      }
      AppLog.info(
        '[song_dedup] revalidate split songs=${g.songs.length} '
        '-> $part groups',
      );
    }
    return out;
  }

  /// 复验用两两匹配：与各层分组证据对齐。
  /// - 文件内容一致组：全哈希相同（无全哈希时退粗筛相同）；
  /// - 其余：标题歌手时长全对，或时长锚定判同，或模糊相似。
  static bool _pairStillMatches(
    SongFile a,
    SongFile b,
    String reason,
    double titleThreshold,
    int durationToleranceMs,
  ) {
    if (reason == '文件内容一致') {
      if (a.fullFingerprint.isNotEmpty && b.fullFingerprint.isNotEmpty) {
        return a.fullFingerprint == b.fullFingerprint;
      }
      return a.fingerprint.isNotEmpty && a.fingerprint == b.fingerprint;
    }
    // 与全量同判定（M8）：先过元数据细分层（脚本/版本/歌手/
    // feat.），再按原组所在层证据复验。旧实现 Tier1 允许 5s、
    // 不查脚本/版本，桥接删除后残组比全量宽松。
    if (!_metadataCompatible(a, b)) return false;
    if (a.durationMs <= 0 || b.durationMs <= 0) return false;
    final ka = _simKeyOf(a);
    final kb = _simKeyOf(b);
    final durDiff = (a.durationMs - b.durationMs).abs();
    switch (reason) {
      case '标题/歌手一致':
        // Tier1：归一化标题相同 + 歌手兼容（元数据层已查）+
        // 时长锚点容差 2s（与 _splitByDuration 一致）。
        return ka.normTitle.length >= 2 &&
            ka.normTitle == kb.normTitle &&
            durDiff <= 2000;
      case '跨格式/转码重复':
        return durDiff <= 2000 &&
            _sizeRatioPlausible(a, b) &&
            _sameSongLooseKey(ka, kb);
      case '标题相似+时长相近':
        return _isSimilarKey(ka, kb, titleThreshold);
      case '同名不同版本':
        // 细分拆出组：成员须元数据兼容（已查）且满足任一
        // 全量层证据（Tier1/2/3），不比全量宽松。
        return (ka.normTitle.length >= 2 &&
                ka.normTitle == kb.normTitle &&
                durDiff <= 2000) ||
            (durDiff <= 2000 &&
                _sizeRatioPlausible(a, b) &&
                _sameSongLooseKey(ka, kb)) ||
            _isSimilarKey(ka, kb, titleThreshold);
      default:
        return false;
    }
  }

  /// 分层指纹分组：粗筛（跳标签头/中/尾三段）找候选，
  /// 候选才算全音频哈希复核，全哈希相同才判「文件内容一致」
  /// 并自动勾选；粗筛同全哈希不同拆组不成立。
  /// 证据标注与模糊组区分：本层 reason 恒为「文件内容一致」，
  /// 模糊组为「标题相似+时长相近」且不自动勾选，不混。
  /// 跨格式/不同语言同曲不归本层（字节不同），靠标题时长层
  /// 与版本细分声学指纹。
  static Future<List<DuplicateGroup>> _fileHashGroups(
    List<SongFile> songs,
    int durationToleranceMs,
    void Function(int done, int total)? onProgress, {
    bool Function()? isCancelled,
    Map<String, int>? stageMs,
  }) async {
    final cache = await FingerprintCache.load();
    final pool = HashWorkerPool();
    await pool.start();
    try {
      const batch = 50;
      final total = songs.length;
      // 第零层快速预筛：全库只读音频长+头尾各 4KB，同值才可能
      // 音频一致。已有粗筛（字段/缓存）的直接进候选池；其余先
      // 快速预筛，唯一值的不再读三段粗筛——冷缓存整库 96KB/首
      // 是旧扫描指纹层 34 秒的来源。相同音频快速值必然相同，
      // 不影响「文件内容一致」判定（仍由全哈希定案）。
      final plausible = <SongFile>[];
      final toQuick = <SongFile>[];
      final quickOf = <SongFile, String>{};
      for (final s in songs) {
        if (s.fingerprint.isNotEmpty) {
          plausible.add(s);
          continue;
        }
        final coarseHit = cache.lookupCoarse(
          s.path,
          s.dateModified,
          s.sizeBytes,
        );
        if (coarseHit != null) {
          s.fingerprint = coarseHit;
          plausible.add(s);
          continue;
        }
        final quickHit = cache.lookupQuick(s.path, s.dateModified, s.sizeBytes);
        if (quickHit != null) {
          quickOf[s] = quickHit;
        } else {
          toQuick.add(s);
        }
      }
      var done = total - toQuick.length;
      onProgress?.call(done, total);
      for (var i = 0; i < toQuick.length; i += batch) {
        if (isCancelled?.call() ?? false) return [];
        final slice = toQuick.sublist(i, min(i + batch, toQuick.length));
        final fps = await Future.wait(
          slice.map((s) => pool.hashFileQuick(s.path, s.extension)),
        );
        for (var j = 0; j < slice.length; j++) {
          lastAnalysisTargets++;
          if (fps[j].isEmpty) {
            lastAnalysisFailures++;
            continue;
          }
          quickOf[slice[j]] = fps[j];
          cache.storeQuick(
            slice[j].path,
            slice[j].dateModified,
            slice[j].sizeBytes,
            fps[j],
          );
        }
        done += slice.length;
        onProgress?.call(done, total);
        await Future.delayed(const Duration(milliseconds: 8));
      }
      final byQuick = <String, List<SongFile>>{};
      quickOf.forEach((s, q) => byQuick.putIfAbsent(q, () => []).add(s));
      for (final e in byQuick.entries) {
        if (e.value.length >= 2) plausible.addAll(e.value);
      }
      stageMs?['quickCandidates'] = plausible.length;

      // 第一层粗筛：只对快速预筛同值的少数候选读头/中/尾三段。
      final toHash = <SongFile>[
        for (final s in plausible)
          if (s.fingerprint.isEmpty) s,
      ];
      for (var i = 0; i < toHash.length; i += batch) {
        if (isCancelled?.call() ?? false) return [];
        final slice = toHash.sublist(i, min(i + batch, toHash.length));
        final fps = await Future.wait(
          slice.map((s) => pool.hashFile(s.path, s.sizeBytes, s.extension)),
        );
        for (var j = 0; j < slice.length; j++) {
          lastAnalysisTargets++;
          if (fps[j].isEmpty) lastAnalysisFailures++;
          slice[j].fingerprint = fps[j];
          if (fps[j].isNotEmpty) {
            cache.storeCoarse(
              slice[j].path,
              slice[j].dateModified,
              slice[j].sizeBytes,
              fps[j],
            );
          }
        }
        await Future.delayed(const Duration(milliseconds: 8));
      }
      onProgress?.call(total, total);

      // 粗筛候选组：同粗筛 >=2 首才值得算全哈希（候选优先，
      // 全哈希任务只对候选下发，绝大多数文件不读全文件）。
      final byCoarse = <String, List<SongFile>>{};
      for (final s in plausible) {
        if (s.fingerprint.isEmpty) continue;
        byCoarse.putIfAbsent(s.fingerprint, () => []).add(s);
      }
      final candidates = [
        for (final e in byCoarse.entries)
          if (e.value.length >= 2) ...e.value,
      ];
      stageMs?['fileHashCandidates'] = candidates.length;

      // 第二层精确复核：全音频哈希（跳标签），缓存命中零重算。
      final toFull = <SongFile>[];
      for (final s in candidates) {
        if (s.fullFingerprint.isNotEmpty) continue;
        final hit = cache.lookupFull(s.path, s.dateModified, s.sizeBytes);
        if (hit != null) {
          s.fullFingerprint = hit;
        } else {
          toFull.add(s);
        }
      }
      for (var i = 0; i < toFull.length; i += batch) {
        if (isCancelled?.call() ?? false) return [];
        final slice = toFull.sublist(i, min(i + batch, toFull.length));
        final fps = await Future.wait(
          slice.map((s) => pool.hashFileFull(s.path, s.extension)),
        );
        for (var j = 0; j < slice.length; j++) {
          lastAnalysisTargets++;
          if (fps[j].isEmpty) lastAnalysisFailures++;
          slice[j].fullFingerprint = fps[j];
          if (fps[j].isNotEmpty) {
            cache.storeFull(
              slice[j].path,
              slice[j].dateModified,
              slice[j].sizeBytes,
              fps[j],
            );
          }
        }
        await Future.delayed(const Duration(milliseconds: 8));
      }
      await cache.save();

      // 全哈希相同才成组；粗筛同、全哈希不同自然拆开。
      final byFull = <String, List<SongFile>>{};
      for (final s in candidates) {
        if (s.fullFingerprint.isEmpty) continue;
        byFull.putIfAbsent(s.fullFingerprint, () => []).add(s);
      }
      final result = <DuplicateGroup>[];
      for (final e in byFull.entries) {
        if (e.value.length < 2) continue;
        final sorted = QualityService.sortByQualityDesc(e.value);
        result.add(
          DuplicateGroup(
            key: _groupKey('hash::${e.key}', sorted),
            songs: sorted,
            displayTitle: _displayTitle(sorted.first),
            reason: '文件内容一致',
          ),
        );
      }
      AppLog.info(
        '[song_dedup] file-hash groups=${result.length} '
        'coarseCandidates=${candidates.length}/${songs.length}',
      );
      return result;
    } finally {
      await pool.stop();
    }
  }

  // ---------- helpers ----------

  /// 归一化文本：小写、去括号内容、去符号空格，只留字母数字。
  /// "夜曲 (Live)"、"夜曲[Remastered]" 都会变成 "夜曲"。
  static String _normText(String input) {
    var x = input.toLowerCase().trim();
    // 去除括号内容： (Live), [Remastered] 等保留核心
    x = x.replaceAll(RegExp(r'\(.*?\)'), '');
    x = x.replaceAll(RegExp(r'\[.*?\]'), '');
    // 保留全部 Unicode 字母数字（中文/韩文/日文假名/字母）
    try {
      x = x.replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');
    } catch (e) {
      AppLog.warn('similarity_service error', e);
      // 兼容旧引擎：显式保留 中文/韩文/日文 区间
      x = x.replaceAll(
        RegExp(
          r'[^\w\u4e00-\u9fa5\u3040-\u309F\u30A0-\u30FF\uAC00-\uD7AF\u1100-\u11FF\u3130-\u318F]',
        ),
        '',
      );
    }
    return x;
  }

  static String _normalizeKey(SongFile s) {
    final t = _normText(s.title.isNotEmpty ? s.title : s.displayName);
    final ar = _normText(s.artist);
    // 如果 artist 为 <unknown> 则只用 title
    if (ar.isEmpty || ar == 'unknown' || ar == 'unknownartist') {
      return t;
    }
    return '$t::$ar';
  }

  static String _displayTitle(SongFile s) {
    if (s.title.isNotEmpty && s.artist.isNotEmpty && s.artist != '<unknown>') {
      return '${s.artist} - ${s.title}';
    }
    return s.displayName;
  }

  static List<List<SongFile>> _splitByDuration(
    List<SongFile> list,
    int tolerance,
  ) {
    list.sort((a, b) => a.durationMs.compareTo(b.durationMs));
    final groups = <List<SongFile>>[];
    List<SongFile> cur = [list.first];
    for (int i = 1; i < list.length; i++) {
      // 锚点比（M1）：与组内最短（锚点）比，不是与上一首比。
      // 链式比 0/1.9/3.8/5.7s 会无限链成一组，成员互差远超容差。
      if ((list[i].durationMs - cur.first.durationMs).abs() <= tolerance) {
        cur.add(list[i]);
      } else {
        groups.add(cur);
        cur = [list[i]];
      }
    }
    groups.add(cur);
    return groups;
  }

  /// Tier3 时长容差（铁规）：相对差 ≤ 较长一方 5%，下限 2s，
  /// 无上限——240s 长歌差 6s（2.5%）是同歌证据内，旧实现
  /// min(5s, ...) 把它拒掉（M2）。
  static int _tier3DurationTolerance(int aMs, int bMs) {
    final longer = aMs > bMs ? aMs : bMs;
    final rel = longer * 5 ~/ 100;
    return rel > 2000 ? rel : 2000;
  }

  static bool _isSimilarKey(_SimKey a, _SimKey b, double threshold) {
    if (a.durationMs <= 0 || b.durationMs <= 0) return false; // M13
    final durDiff = (a.durationMs - b.durationMs).abs();
    if (durDiff > _tier3DurationTolerance(a.durationMs, b.durationMs)) {
      return false;
    }
    // 歌手完全不同 → 不同版本，不分组（宁可漏过）
    if (!artistsCompatible(a.artist, b.artist)) return false;
    if (_simOf(a.lowerTitle, b.lowerTitle, a.titleBigrams, b.titleBigrams) >=
        threshold) {
      return true;
    }
    // 标题相似度不够，尝试文件名相似度兜底
    return _simOf(a.lowerName, b.lowerName, a.nameBigrams, b.nameBigrams) >=
        0.90;
  }

  /// 组 key 带成员哈希（M12）：同标题/同时长桶的不同成员组
  /// （如两簇歌手、两组模糊）key 不碰撞，selections/忽略
  /// 按 key 存取不互覆。成员路径排序后 FNV-1a 哈希，成员
  /// 变化 key 随之变化（旧忽略记录自然失效，宁可重问）。
  static String _groupKey(String base, List<SongFile> members) {
    final paths = members.map((s) => s.path).toList()..sort();
    var h = 0x811c9dc5;
    for (final path in paths) {
      for (final unit in path.codeUnits) {
        h ^= unit;
        h = (h * 0x01000193) & 0xffffffff;
      }
      h ^= 0x2f;
      h = (h * 0x01000193) & 0xffffffff;
    }
    return '$base::m${h.toRadixString(16).padLeft(8, '0')}';
  }

  /// 带预计算 bigram 的相似度：O(n²) 内层用此版本，避免反复分词
  static double _simOf(String a, String b, Set<String> bgA, Set<String> bgB) {
    if (a == b) return 1.0;
    if (a.isEmpty || b.isEmpty) return 0.0;
    if (bgA.isEmpty || bgB.isEmpty) {
      // 退化为编辑距离
      return 1 - _levenshtein(a, b) / max(a.length, b.length);
    }
    final intersection = bgA.intersection(bgB).length;
    final dice = 2 * intersection / (bgA.length + bgB.length);
    // 对短标题加权编辑距离修正
    if (a.length < 6 || b.length < 6) {
      final lev = 1 - _levenshtein(a, b) / max(a.length, b.length);
      return max(dice, lev);
    }
    return dice;
  }

  static int _levenshtein(String s, String t) {
    final m = s.length, n = t.length;
    if (m == 0) return n;
    if (n == 0) return m;
    final dp = List.generate(m + 1, (_) => List<int>.filled(n + 1, 0));
    for (int i = 0; i <= m; i++) {
      dp[i][0] = i;
    }
    for (int j = 0; j <= n; j++) {
      dp[0][j] = j;
    }
    for (int i = 1; i <= m; i++) {
      for (int j = 1; j <= n; j++) {
        final cost = s[i - 1] == t[j - 1] ? 0 : 1;
        dp[i][j] = min(
          dp[i - 1][j] + 1,
          min(dp[i][j - 1] + 1, dp[i - 1][j - 1] + cost),
        );
      }
    }
    return dp[m][n];
  }

  /// 同名声学细分阈值：3 段 chroma 余弦均值。
  /// 实测：同一录音转格式 = 1.0；不同歌曲 <= 0.972。取 0.99，
  /// 宁可把边界情况判为"不同版本"（不自动删，用户手动看）。
  static const double _chromaSameAudioThreshold = 0.99;

  // ---------- 组内元数据版本检测 ----------

  /// 文字脚本。kana/hangul 只在日/韩文出现，最具区分性；拉丁字母
  /// 在各语言元数据里都常见（艺人名/罗马音），优先级最低。
  static const _scriptPriority = ['kana', 'hangul', 'han', 'latin'];

  /// 版本关键词（按优先级排序，先匹配先赢）：
  /// 伴奏/听障类最具体；语言版次之；通用"版本"最后。
  /// ASCII 关键词用词边界正则，避免 "Instinct" 误含 "inst"。
  /// 和声伴奏是独立标签（不是伴奏的子类），排在伴奏之前；
  /// 子串消解（见 _versionTagInText）保证"和声伴奏"不被拆成"伴奏"。
  static final _versionKeywordPatterns = <(Pattern, String)>[
    // 和声伴奏（独立标签，优先于伴奏）
    ('和声伴奏', '和声伴奏'),
    (RegExp(r'\bharmony\b'), '和声伴奏'),
    ('和声', '和声伴奏'),
    // 伴奏
    ('伴奏', '伴奏'),
    (RegExp(r'\binstrumental\b'), '伴奏'),
    (RegExp(r'\boff vocal\b'), '伴奏'),
    (RegExp(r'\bkaraoke\b'), '伴奏'),
    (RegExp(r'\binst\b'), '伴奏'),
    // 听障
    ('听障', '听障'),
    ('低频', '听障'),
    (RegExp(r'\bhearing\b'), '听障'),
    // 合唱
    ('合唱', '合唱'),
    (RegExp(r'\bduet\b'), '合唱'),
    // 重制
    ('重制', '重制'),
    (RegExp(r'\bremaster(?:ed)?\b'), '重制'),
    // 现场版
    ('现场', '现场版'),
    (RegExp(r'\blive\b'), '现场版'),
    // 混音版
    ('混音', '混音版'),
    (RegExp(r'\bremix\b'), '混音版'),
    // 不插电
    ('不插电', '不插电'),
    (RegExp(r'\bacoustic\b'), '不插电'),
    (RegExp(r'\bunplugged\b'), '不插电'),
    // Demo
    (RegExp(r'\bdemo\b'), 'Demo'),
    // 语言版：别名归一到同一标签（国语版=中文版、广东话版=粤语版），
    // 同语言不同叫法不拆组；不同语言拆组防误删。
    ('中文版', '中文版'),
    ('国语版', '中文版'),
    ('普通话版', '中文版'),
    ('华语版', '中文版'),
    (RegExp(r'\bchinese\b'), '中文版'),
    ('英文版', '英文版'),
    ('英语版', '英文版'),
    (RegExp(r'\benglish\b'), '英文版'),
    ('韩文版', '韩文版'),
    ('韩语版', '韩文版'),
    ('朝鲜语版', '韩文版'),
    (RegExp(r'\bkorean\b'), '韩文版'),
    ('日文版', '日文版'),
    ('日语版', '日文版'),
    (RegExp(r'\bjapanese\b'), '日文版'),
    ('粤语版', '粤语版'),
    ('广东话版', '粤语版'),
    ('广府话版', '粤语版'),
    (RegExp(r'\bcantonese\b'), '粤语版'),
    ('闽南语版', '闽南语版'),
    ('台语版', '闽南语版'),
    ('藏语版', '藏语版'),
    ('维吾尔语版', '维吾尔语版'),
    ('维语版', '维吾尔语版'),
    ('蒙古语版', '蒙古语版'),
    ('蒙语版', '蒙古语版'),
    ('法语版', '法语版'),
    (RegExp(r'\bfrench\b'), '法语版'),
    ('德语版', '德语版'),
    (RegExp(r'\bgerman\b'), '德语版'),
    ('西班牙语版', '西班牙语版'),
    ('西语版', '西班牙语版'),
    (RegExp(r'\bspanish\b'), '西班牙语版'),
    ('俄语版', '俄语版'),
    (RegExp(r'\brussian\b'), '俄语版'),
    ('泰语版', '泰语版'),
    (RegExp(r'\bthai\b'), '泰语版'),
    ('越南语版', '越南语版'),
    (RegExp(r'\bvietnamese\b'), '越南语版'),
    ('印尼语版', '印尼语版'),
    ('马来语版', '马来语版'),
    ('印地语版', '印地语版'),
    ('阿拉伯语版', '阿拉伯语版'),
    ('葡萄牙语版', '葡萄牙语版'),
    ('葡语版', '葡萄牙语版'),
    ('意大利语版', '意大利语版'),
    ('意语版', '意大利语版'),
    // 无"版"后缀的语言标注（"夜曲中文"、"夜曲 - 韩语"），排在带版之后
    ('中文', '中文版'),
    ('国语', '中文版'),
    ('英文', '英文版'),
    ('韩语', '韩文版'),
    ('日语', '日文版'),
    ('粤语', '粤语版'),
    // 通用版本
    (RegExp(r'\bver\.'), '版本'),
    (RegExp(r'\bversion\b'), '版本'),
    ('版本', '版本'),
  ];

  /// 歌曲的主要文字脚本：统计标题+歌手的各脚本字符数，取最多者。
  /// 并列（无明显多数）时返回 'unknown'：无法确定，不拆组（宁可漏过，
  /// 证据不足不拆）。无脚本字符时返回 'unknown'。
  /// 先去掉括号内容（"夜曲 (Remastered)" 是中文歌，括号英文不算），
  /// displayName 兜底时先去扩展名（".flac" 里的拉丁字母不算）。
  /// 公开以便测试。
  static String dominantScriptOf(SongFile s) {
    var text = '${s.title} ${s.artist}';
    if (text.trim().isEmpty) {
      text = s.displayName.replaceAll(RegExp(r'\.[a-zA-Z0-9]+$'), '');
    }
    // 去括号内容：(Live) / [Remastered] 等标注不是歌曲语言
    text = text.replaceAll(RegExp(r'\(.*?\)'), '');
    text = text.replaceAll(RegExp(r'\[.*?\]'), '');
    final counts = <String, int>{};
    for (final c in text.runes) {
      String? script;
      if ((c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)) {
        script = 'latin';
      } else if ((c >= 0xAC00 && c <= 0xD7AF) ||
          (c >= 0x1100 && c <= 0x11FF) ||
          (c >= 0x3130 && c <= 0x318F)) {
        script = 'hangul';
      } else if ((c >= 0x3040 && c <= 0x309F) || (c >= 0x30A0 && c <= 0x30FF)) {
        script = 'kana';
      } else if (c >= 0x4E00 && c <= 0x9FFF) {
        script = 'han';
      }
      if (script != null) counts[script] = (counts[script] ?? 0) + 1;
    }
    if (counts.isEmpty) return 'unknown';
    var best = '';
    var bestCount = -1;
    var tied = false;
    for (final script in _scriptPriority) {
      final n = counts[script] ?? 0;
      if (n > bestCount) {
        bestCount = n;
        best = script;
        tied = false;
      } else if (n == bestCount && n > 0) {
        tied = true;
      }
    }
    // 并列无明显多数 → 无法确定，返回 unknown（不拆组，宁可漏过）
    if (tied) return 'unknown';
    return best;
  }

  /// 版本标签：组合标签，多个标记用 + 连接，按优先级排序
  /// （Part > 年份 > 静态标签）。例如 "Part2+重制"、"2021年+伴奏"。
  /// 无标记 → '原版'。公开以便测试。
  static String versionTagOf(SongFile s) {
    // 逐字段检查：标题 → 文件名（去扩展名），首个命中为准
    for (final field in [
      s.title,
      s.displayName.replaceAll(RegExp(r'\.[a-zA-Z0-9]+$'), ''),
    ]) {
      final tag = _versionTagInText(field);
      if (tag != '原版') return tag;
    }
    return '原版';
  }

  /// 在单段文本里找版本标签（见 versionTagOf）。
  /// 标注 = 括号内容（"歌名 (Instrumental)"）、强分隔符后的尾部
  /// （"歌名 - 伴奏"）、最后一个词（"夜曲 低频听障版"）、中文关键词
  /// 后缀（"夜曲中文版"）。
  /// Part 编号（"Part.2"）与年份（"2021"）全文本扫描：Part.2/Part.3
  /// 是不同歌曲、(2021) 版是不同版本，必须区分。
  /// 歌名本身叫《Instrumental》/《伴奏》不误拆（关键词是整个标题，
  /// 前面无其他内容）；关键词在标题中间（"My Instrumental Song"）
  /// 也不认。
  static String _versionTagInText(String text) {
    // 先去下载副本后缀："歌名 (1)" / "歌名[2]" / "歌名（3）" 里的 (数字)
    // 是系统下载重命名后缀，不是版本标记。只去 1~2 位数字，避免误删
    // (2021) 这类年份标注；去完为空则整段无标签。
    var lower = text.toLowerCase().replaceAll(
      RegExp(r'\s*[\(\[（]\d{1,2}[\)\]）]\s*$'),
      '',
    );
    final candidates = <String>{};

    // 1. 括号内容：(…)、[…]、【…】、（…）、〈…〉、『…』、「…」
    for (final m in RegExp(
      r'[\(\[\【\（\〈\『\「](.*?)[\)\]\】\）\〉\』\」]',
    ).allMatches(lower)) {
      _collectVersionTags(m.group(1) ?? '', candidates);
    }

    // 2. 强分隔符后的部分：取第一个分隔符之后的所有内容
    // （"A - B - 伴奏" → "B - 伴奏"，能抓到伴奏；"Artist - Title"
    // 里歌手部分的关键词不会漏进来）
    final sepMatch = RegExp(
      r'\s*-\s*|\s*–\s*|\s*—\s*|\s*\|\s*|\s*_\s*|\s*~\s*|::',
    ).firstMatch(lower);
    if (sepMatch != null) {
      _collectVersionTags(lower.substring(sepMatch.end), candidates);
    }

    // 3. 最后一个词（前面须有其他词）："夜曲 低频听障版" → 听障
    final tokens = lower
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .toList();
    if (tokens.length > 1) {
      _collectVersionTags(tokens.last, candidates);
    }

    // 4. 中文关键词后缀（前缀非空）："夜曲中文版" → 中文版；
    // "中文版" 本身 → 前缀为空 → 不认
    for (final (pattern, tag) in _versionKeywordPatterns) {
      if (pattern is! String) continue; // 只处理中文关键词
      if (lower.endsWith(pattern) && lower.length > pattern.length) {
        candidates.add(tag);
      }
    }

    // 5. Part 编号：全文本扫描（Part 在标题中间也认）
    final partTag = _extractPartTag(lower);
    if (partTag != null) candidates.add(partTag);

    // 6. 年份：全文本扫描
    final yearTag = _extractYearTag(lower);
    if (yearTag != null) candidates.add(yearTag);

    // 子串消解：和声伴奏 包含 伴奏，保留更具体的
    if (candidates.contains('和声伴奏')) candidates.remove('伴奏');
    // 通用"版本"被具体标签消解："Chinese Version" 与 "中文版"
    // 同为中文版，不因多一个 Version 字样被拆成两组。
    if (candidates.length > 1) candidates.remove('版本');

    if (candidates.isEmpty) return '原版';

    // 按优先级排序，组合返回
    final ordered = candidates.toList()
      ..sort((a, b) {
        final pa = _tagOrder(a);
        final pb = _tagOrder(b);
        if (pa != pb) return pa.compareTo(pb);
        return a.compareTo(b);
      });
    return ordered.join('+');
  }

  /// 提取 Part 编号：Part.2 / Part 2 / Pt.2 / Part2 / 第2部分 / 第2章。
  /// 返回 "Part2" 格式；无 Part 标记返回 null。公开以便测试。
  static String? _extractPartTag(String text) {
    final m = RegExp(
      r'\b(?:part|pt)\.?\s*(\d+)\b|第\s*(\d+)\s*(?:部分|章)',
      caseSensitive: false,
    ).firstMatch(text);
    if (m == null) return null;
    final num = m.group(1) ?? m.group(2);
    if (num == null) return null;
    return 'Part$num';
  }

  /// 提取年份：(2021) / 2021版 / 标题里的 2021 → 返回 "2021年"。
  /// 只认 1900-2099 的 4 位年份。无年份返回 null。公开以便测试。
  static String? _extractYearTag(String text) {
    final m = RegExp(r'\b(?:19|20)\d{2}\b').firstMatch(text);
    if (m == null) return null;
    return '${m.group(0)}年';
  }

  /// 版本标签排序优先级：Part > 年份 > 静态标签
  /// （_versionKeywordPatterns 顺序，越前越高）。
  static int _tagOrder(String tag) {
    if (tag.startsWith('Part')) return -2;
    if (RegExp(r'^\d{4}年$').hasMatch(tag)) return -1;
    for (var i = 0; i < _versionKeywordPatterns.length; i++) {
      if (_versionKeywordPatterns[i].$2 == tag) return i;
    }
    return 999;
  }

  /// 在一段标注文本里收集命中的版本标签。
  static void _collectVersionTags(String segment, Set<String> out) {
    for (final (pattern, tag) in _versionKeywordPatterns) {
      if (pattern.allMatches(segment).isNotEmpty) out.add(tag);
    }
  }

  /// 歌手是否兼容：归一化后相等，或一方包含另一方且人数差不大，
  /// 或编辑距离在笔误容忍内（"周杰伦" vs "周杰轮" 是元数据笔误，不拆）。
  /// 任一方为空/未知/过短时无法判断，视为兼容，不拆。公开以便测试。
  ///
  /// 子集关系收紧：大集合人数 >= 小集合人数 × 2，或差 >= 3，视为不兼容。
  /// 例：Beethoven 9人版 vs 钢琴二人版（9 vs 1）→ 拆；
  /// 沉默是金 独唱 vs 合唱（1 vs 2）→ 拆；
  /// 周杰伦 vs 周杰伦&方文山（1 vs 2）→ 拆（多拆是漏过，安全）。
  static bool artistsCompatible(String a, String b) {
    final na = _normText(a);
    final nb = _normText(b);
    if (na.isEmpty || nb.isEmpty) return true;
    if (na == 'unknown' ||
        na == 'unknownartist' ||
        nb == 'unknown' ||
        nb == 'unknownartist') {
      return true;
    }
    if (na == nb) return true;
    if (na.length < 2 || nb.length < 2) return true;
    if (na.contains(nb) || nb.contains(na)) {
      // 子集关系：再看人数差
      final ca = _artistCount(a);
      final cb = _artistCount(b);
      final big = ca > cb ? ca : cb;
      final small = ca < cb ? ca : cb;
      if (big >= small * 2 || big - small >= 3) return false;
      return true;
    }
    // 笔误容忍：编辑距离 ≤ max(1, 短名长度/3)，但封顶 2 处。
    // 真笔误通常 1-2 字；容忍再大就会把不同歌手误判为同一人——
    // "Test Artist One" vs "Test Artist Two"（3 处不同）曾被误判兼容。
    // 宁可漏过：封顶后多处不同的名字一律视为不同歌手。
    final minLen = na.length < nb.length ? na.length : nb.length;
    var tol = minLen ~/ 3;
    if (tol < 1) tol = 1;
    if (tol > 2) tol = 2;
    return _editDistance(na, nb) <= tol;
  }

  /// 歌手人数：按分隔符拆分（& / 、 ， , ; ； + ／ / ・ 与）。
  /// feat. 后的歌手不计入（featCompatible 另行比对）。
  /// 无法拆分时返回 1。公开以便测试。
  static int _artistCount(String artist) {
    var text = artist;
    // 去掉 feat. 部分
    final featMatch = RegExp(
      r'\b(?:featuring|feat\.?|ft\.?)\b',
      caseSensitive: false,
    ).firstMatch(text);
    if (featMatch != null) text = text.substring(0, featMatch.start);
    final parts = text
        .split(RegExp(r'[&\/、，,;；+／/・]|\band\b|与'))
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    return parts.isEmpty ? 1 : parts.length;
  }

  /// Levenshtein 编辑距离（小串，O(m*n) 可接受）。
  static int _editDistance(String a, String b) {
    final m = a.length;
    final n = b.length;
    if (m == 0) return n;
    if (n == 0) return m;
    var prev = List<int>.generate(n + 1, (j) => j);
    var cur = List<int>.filled(n + 1, 0);
    for (var i = 1; i <= m; i++) {
      cur[0] = i;
      for (var j = 1; j <= n; j++) {
        final cost = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1;
        var best = prev[j] + 1;
        if (cur[j - 1] + 1 < best) best = cur[j - 1] + 1;
        if (prev[j - 1] + cost < best) best = prev[j - 1] + cost;
        cur[j] = best;
      }
      final tmp = prev;
      prev = cur;
      cur = tmp;
    }
    return prev[n];
  }

  /// feat. 歌手集合：从标题/歌手/文件名提取 feat./featuring/ft. 后的歌手名。
  /// 格式多样：`feat. A`、`featuring A`、`ft. A`、`(feat. A)`、`feat A`、
  /// 多人用 &/、/，/与/and 分隔（`feat. A & B`）。
  /// 逐字段查找（标题 → 歌手 → 文件名），首个含 feat. 的字段为准；
  /// 返回归一化后的名字集合；无 feat. 信息时返回空集合。
  /// 公开以便测试。
  static Set<String> featArtistsOf(SongFile s) {
    final fields = [
      s.title,
      s.artist,
      s.displayName.replaceAll(RegExp(r'\.[a-zA-Z0-9]+$'), ''),
    ];
    for (final field in fields) {
      final found = _featArtistsInText(field);
      if (found.isNotEmpty) return found;
    }
    return {};
  }

  /// 从单段文本提取 feat. 后的歌手名集合。
  static Set<String> _featArtistsInText(String text) {
    final m = RegExp(
      r'\b(?:featuring|feat\.?|ft\.?)\b\s*[:：]?\s*',
      caseSensitive: false,
    ).firstMatch(text);
    if (m == null) return {};
    var rest = text.substring(m.end);
    // 截断：右括号/分隔符/新括号标注都表示 feat. 部分结束
    final cut = RegExp(r'[\)\]\}\|\n]|\(|\[| - | – | — ').firstMatch(rest);
    if (cut != null) rest = rest.substring(0, cut.start);
    final out = <String>{};
    for (final part in rest.split(RegExp(r'[&、，,;；+／/・]|\band\b|与'))) {
      final name = _normText(part);
      if (name.isNotEmpty) out.add(name);
    }
    return out;
  }

  /// feat. 是否兼容：都无 feat. → 兼容；一方有、一方无 → 不兼容；
  /// 都有 → 集合相等才兼容。公开以便测试。
  static bool featCompatible(SongFile a, SongFile b) {
    final fa = featArtistsOf(a);
    final fb = featArtistsOf(b);
    if (fa.isEmpty && fb.isEmpty) return true;
    if (fa.isEmpty || fb.isEmpty) return false;
    return fa.length == fb.length && fa.containsAll(fb);
  }

  /// 元数据兼容：脚本、版本标签、歌手、feat. 四项都兼容才算兼容，任一不同即拆组。
  /// 脚本 unknown（无脚本字符）视为通配，不拆。
  static bool _metadataCompatible(SongFile a, SongFile b) {
    final sa = dominantScriptOf(a);
    final sb = dominantScriptOf(b);
    if (sa != 'unknown' && sb != 'unknown' && sa != sb) return false;
    if (versionTagOf(a) != versionTagOf(b)) return false;
    if (!artistsCompatible(a.artist, b.artist)) return false;
    if (!featCompatible(a, b)) return false;
    return true;
  }

  /// 组内按元数据聚类：贪心团（与簇内全员兼容才入簇）。公开以便测试。
  static List<List<SongFile>> clusterByMetadata(List<SongFile> songs) {
    // 贪心团聚类（M3）：入簇须与簇内每个成员元数据兼容。
    // 旧并查集单链下，未知歌手/未知脚本作桥能把互不兼容的
    // 两簇连成一簇（传递闭包误合并）。
    final clusters = <List<SongFile>>[];
    for (final s in songs) {
      var placed = false;
      for (final c in clusters) {
        if (c.every((m) => _metadataCompatible(m, s))) {
          c.add(s);
          placed = true;
          break;
        }
      }
      if (!placed) clusters.add([s]);
    }
    return clusters;
  }

  /// 对所有组做元数据细分：多簇时全部 noAutoSelect=true
  /// （最大簇保留原 reason，其余 reason='同名不同版本'）。
  /// 只保留长度 >= 2 的簇：单首簇丢弃，全是单首簇时整组丢弃。
  /// 公开以便测试。纯字符串比对，不走开关，每次扫描都做。
  static List<DuplicateGroup> subdivideByMetadata(List<DuplicateGroup> groups) {
    final out = <DuplicateGroup>[];
    for (final g in groups) {
      if (g.songs.length < 2) {
        continue;
      }
      final clusters = clusterByMetadata(g.songs);
      if (clusters.length <= 1) {
        out.add(g);
        continue;
      }
      clusters.sort((a, b) => b.length.compareTo(a.length));
      final valid = clusters.where((c) => c.length >= 2).toList();
      if (valid.isEmpty) {
        AppLog.info(
          '[song_dedup] metadata subdivided songs=${g.songs.length}: '
          'all singletons, group dropped',
        );
        continue;
      }
      // 多簇全不自动勾选（M4）：已证组内混有不同版本，最大簇
      // 也不能自动勾——簇划分本身可能错，自动删风险不由大小豁免。
      for (var i = 0; i < valid.length; i++) {
        final sorted = QualityService.sortByQualityDesc(valid[i]);
        out.add(
          DuplicateGroup(
            key: _groupKey('${g.key}::meta$i', sorted),
            songs: sorted,
            displayTitle: g.displayTitle,
            reason: i == 0 ? g.reason : '同名不同版本',
            noAutoSelect: true,
          ),
        );
      }
      AppLog.info(
        '[song_dedup] metadata subdivided songs=${g.songs.length}: '
        '${clusters.map((c) => c.length).toList()}',
      );
    }
    return out;
  }

  /// 对 Tier 1（标题/歌手一致）组做 chroma 细分。
  /// 同一录音的保留原组；不同版本拆成新组。只要发生细分
  /// （多簇或有缺失隔离），全部结果 noAutoSelect=true。
  /// 指纹按 path+mtime 缓存，3 路并行计算。
  static Future<List<DuplicateGroup>> _subdivideTitleGroupsByChroma(
    List<DuplicateGroup> groups, {
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final targets = <SongFile>[];
    for (final g in groups) {
      if (g.reason == '标题/歌手一致' && g.songs.length >= 2) {
        targets.addAll(g.songs);
      }
    }
    if (targets.length < 2) return groups;

    final cache = await ChromaFpCache.load();
    final fps = <String, List<double>>{};
    final toCompute = <SongFile>[];
    for (final s in targets) {
      final hit = cache.lookup(s.path, s.dateModified, s.sizeBytes);
      if (hit != null) {
        fps[s.path] = hit;
      } else {
        toCompute.add(s);
      }
    }
    var done = targets.length - toCompute.length;
    onProgress?.call(done, targets.length);

    var dirty = false;
    await _parallel(toCompute, 3, (s) async {
      if (isCancelled?.call() ?? false) return;
      List<double>? fp;
      try {
        fp = await ChromaFingerprintService.getChroma(
          s.id,
          s.path,
        ).timeout(const Duration(seconds: 60), onTimeout: () => null);
      } catch (e) {
        AppLog.warn('similarity_service error', e);
        fp = null;
      }
      lastAnalysisTargets++;
      if (fp != null) {
        cache.store(s.path, s.dateModified, s.sizeBytes, fp);
        dirty = true;
        fps[s.path] = fp;
      } else {
        lastAnalysisFailures++;
      }
      done++;
      onProgress?.call(done, targets.length);
    });
    if (dirty) await cache.save();

    final out = <DuplicateGroup>[];
    for (final g in groups) {
      if (g.reason != '标题/歌手一致' || g.songs.length < 2) {
        out.add(g);
        continue;
      }
      final clusters = clusterByChroma(g.songs, fps);
      if (clusters.length <= 1) {
        out.add(g);
        continue;
      }
      clusters.sort((a, b) => b.length.compareTo(a.length));
      // 只保留 >= 2 的簇，单首簇丢弃（含 chroma 缺失隔离的
      // 单首，M5）；全是单首簇时整组丢弃。
      final valid = clusters.where((c) => c.length >= 2).toList();
      if (valid.isEmpty) {
        AppLog.info(
          '[song_dedup] chroma subdivided songs=${g.songs.length}: '
          'all singletons, group dropped',
        );
        continue;
      }
      // 多簇/有缺失隔离全不自动勾选（M4/M5）：细分已证组内
      // 不纯，最大簇也不自动勾。
      for (var i = 0; i < valid.length; i++) {
        final sorted = QualityService.sortByQualityDesc(valid[i]);
        out.add(
          DuplicateGroup(
            key: _groupKey('${g.key}::ver$i', sorted),
            songs: sorted,
            displayTitle: g.displayTitle,
            reason: i == 0 ? g.reason : '同名不同版本',
            noAutoSelect: true,
          ),
        );
      }
      AppLog.info(
        '[song_dedup] chroma subdivided songs=${g.songs.length}: '
        '${clusters.map((c) => c.length).toList()}',
      );
    }
    return out;
  }

  /// 团聚类：与簇内全员 chroma 相似度 >= 阈值才入簇；
  /// 指纹缺失的歌曲隔离成单首簇（不塞进最大簇）。
  static List<List<SongFile>> clusterByChroma(
    List<SongFile> songs,
    Map<String, List<double>> fps,
  ) {
    // 贪心团聚类 + 缺失隔离（M5）：有指纹的入簇须与簇内每个
    // 成员相似度达阈值（单链会链式合并不同版本）；指纹缺失
    // 的每首自成一簇，绝不塞进最大簇冒充同一录音——调用方
    // 丢弃单首簇并对剩余组不自动勾选。全部缺失时每首单簇，
    // 整组被丢弃（证据不足宁可漏过，不自动删）。
    final clusters = <List<SongFile>>[];
    for (final s in songs) {
      final fp = fps[s.path];
      if (fp == null) {
        clusters.add([s]);
        continue;
      }
      var placed = false;
      for (final c in clusters) {
        // 只并入全员有指纹且两两达阈值的簇（缺失簇不接收）。
        if (c.every((m) {
          final mf = fps[m.path];
          return mf != null &&
              ChromaFingerprintService.similarity(mf, fp) >=
                  _chromaSameAudioThreshold;
        })) {
          c.add(s);
          placed = true;
          break;
        }
      }
      if (!placed) clusters.add([s]);
    }
    return clusters;
  }

  /// 简单并行：concurrency 个 worker 消费队列。
  /// Dart 单线程，取任务与自增之间无 await，原子安全。
  static Future<void> _parallel<T>(
    List<T> items,
    int concurrency,
    Future<void> Function(T) fn,
  ) async {
    if (items.isEmpty) return;
    var idx = 0;
    Future<void> worker() async {
      while (true) {
        if (idx >= items.length) {
          return;
        }
        final item = items[idx++];
        await fn(item);
      }
    }

    await Future.wait(List.generate(concurrency, (_) => worker()));
  }
}
