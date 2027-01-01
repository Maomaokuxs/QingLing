import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/duplicate_group.dart';
import '../models/song_file.dart';
import 'app_log.dart';
import 'audio_scanner.dart';
import 'ignore_service.dart';
import 'media_tags_service.dart';
import 'pending_fix_service.dart';
import 'quality_service.dart';
import 'scan_cache.dart';
import 'scan_history_service.dart';
import 'service_error.dart';
import 'settings_service.dart';
import 'similarity_service.dart';

export 'audio_scanner.dart' show EmptyScanScopeError;

/// 原生媒体扫描的函数签名，与 [AudioScanner.scanAll] 一致，测试可注入假实现。
typedef ScanAllFn =
    Future<ScanAllResult> Function({
      bool includeShort,
      bool? scanAllDirs,
      List<String>? scanDirs,
      Map<String, SongFile>? cachedSongs,
      void Function(String stage, double fraction, int processed, int total)?
      onMediaProgress,
    });

/// 一轮扫描的结局：完整跑完 / 清单零变化直接复用上次完整结果 /
/// 用户取消（半成品不生效）/ 失败（同上）。
enum ScanOutcome { completed, reused, cancelled, failed, busy }

/// 扫描方式三路：复用上次完整结果 / 局部扫描 / 全局扫描。
enum ScanMode { reuse, local, global }

/// 扫描协调器：扫描编排的唯一持有者。
///
/// 读缓存 → 调原生扫描 → 分组（全量/增量）→ 自动勾选 → 计时 →
/// 存缓存与历史，全在这里；启动恢复与自动扫描也走这里。
/// 界面只监听状态变化做显示、把点击转发进来，不再自己编排扫描。
class ScanCoordinator extends ChangeNotifier {
  ScanCoordinator({ScanAllFn? scanAll})
    : _scanAll = scanAll ?? AudioScanner().scanAll;

  final ScanAllFn _scanAll;

  bool scanning = false;
  String status = '准备就绪';

  /// 是否有过完整扫描结果（#11）：空态据此区分
  /// 未扫描/扫描中/失败/真空，不把未扫描显示成空曲库。
  bool hasCompletedScan = false;

  /// 曲库为空时的空态文案（纯函数可测，#11）。
  static String libraryEmptyText({
    required bool scanning,
    required bool hasCompletedScan,
    required bool scanFailed,
  }) {
    if (scanning) return '正在扫描曲库…';
    if (scanFailed) return '扫描失败，曲库状态未知\n下拉重试扫描';
    if (!hasCompletedScan) return '还没有扫描\n下拉刷新扫描曲库';
    return '共 0 首\n曲库为空，下拉刷新扫描';
  }

  /// 当前结果是否待重扫：启动恢复时完整章对不上（改过开关/范围）
  /// 仍展示上次完整结果，但标记待重扫，扫完清除。
  bool needsRescan = false;

  bool _cancelRequested = false;

  /// 扫描忙时收到的重扫请求（#16）：本轮结束自动再扫一轮，
  /// 不与用户取消混同、不丢弃。
  bool _rescanQueued = false;

  /// 扫描代次（M18）：每轮扫描递增；扫描期间的删除/忽略/
  /// 勾选变更记入本轮待合并集，完成时合并进新结果并落盘，
  /// 不被整轮覆盖、已删不复活。
  int _scanGeneration = 0;

  /// 测试钩子：盖章保存前调用，模拟盖章段期间变更（#1）。
  void Function()? debugOnBeforeStamp;
  final Set<String> _deletedDuringScan = {};
  final Set<String> _ignoredDuringScan = {};
  final Map<String, Set<String>> _selectionOverridesDuringScan = {};

  /// 取消正在进行的扫描：半成品不盖章、不覆盖上次完整结果。
  /// 原生遍历无法中途打断，取消在阶段检查点生效并丢弃本轮结果。
  void cancelScan() {
    if (scanning) _cancelRequested = true;
  }

  /// 最近一次扫描失败的异常（服务层错误只带错误码）；
  /// 失败文案由界面层按码映射，协调器不拼文案。
  Object? lastScanError;
  double scanProgress = 0;
  String scanPhase = '';

  /// 本次扫描已找到的歌曲数（媒体扫描 processed），整理页原地显示。
  int scanFound = 0;

  /// 进度数字独立通知：只刷新整理页两行数字，不整树 rebuild。
  /// 时间节流后更新（见 _updateScanProgress）。
  final ValueNotifier<int> scanFoundNotifier = ValueNotifier(0);

  // 整理页统计缓存：allSongs 对象不变就不重算全库求和/计数。
  List<SongFile>? _aggSource;
  int _aggBytes = 0;
  int _aggFake = 0;
  void _ensureAgg() {
    if (identical(_aggSource, allSongs)) return;
    _aggSource = allSongs;
    _aggBytes = allSongs.fold(0, (a, e) => a + e.sizeBytes);
    _aggFake = allSongs.where((e) => e.isFakeLossless).length;
  }

  int get totalBytes {
    _ensureAgg();
    return _aggBytes;
  }

  int get fakeLosslessCount {
    _ensureAgg();
    return _aggFake;
  }

  List<DuplicateGroup> groups = [];
  List<SongFile> allSongs = [];
  final Map<String, Set<String>> selections = {};
  int totalSongs = 0;
  final Map<String, bool> hasCoverMap = {};
  final Map<String, bool> hasLyricsMap = {};

  /// 封面/歌词检测结果的版本：maps 每批更新就加一，
  /// 待完善分组缓存靠它判断要不要重算。
  int _tagsVersion = 0;

  /// 封面/歌词批量检测是否正在后台跑（待完善页显示检测中）。
  bool mediaTagsChecking = false;
  int mediaTagsCheckFailed = 0;

  /// 检测结果持久缓存的内存实例：批量检测与失效共用同一份，
  /// 避免各 load 一份互相覆盖落盘。
  MediaTagsCache? _tagsCache;

  // 待完善分组缓存：allSongs 对象、检测版本、假无损开关任一不变就不重算。
  List<SongFile>? _pendingSource;
  int _pendingTagsVersion = -1;
  bool _pendingSpectral = false;
  PendingFixResult? _pendingCache;

  /// 待完善队列分组（无封面/无歌词/标签不全/假无损），
  /// 数据口径见 [computePendingFix]。整理页一行与二级页共用。
  PendingFixResult get pendingFix {
    final spectral = SettingsService.spectralEnabledNotifier.value;
    final cached = _pendingCache;
    if (cached != null &&
        identical(_pendingSource, allSongs) &&
        _pendingTagsVersion == _tagsVersion &&
        _pendingSpectral == spectral) {
      return cached;
    }
    final result = computePendingFix(
      songs: allSongs,
      hasCover: hasCoverMap,
      hasLyrics: hasLyricsMap,
      spectralEnabled: spectral,
    );
    _pendingSource = allSongs;
    _pendingTagsVersion = _tagsVersion;
    _pendingSpectral = spectral;
    _pendingCache = result;
    return result;
  }

  /// 扫描失败回调：界面挂上后弹提示，协调器本身不碰 UI。
  void Function(Object error)? onScanError;

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    scanFoundNotifier.dispose();
    super.dispose();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  int get totalSelected => selections.values.fold(0, (p, e) => p + e.length);

  int get totalSelectedBytes {
    int s = 0;
    for (final g in groups) {
      final sel = selections[g.key] ?? {};
      for (final f in g.songs) {
        if (sel.contains(f.path)) s += f.sizeBytes;
      }
    }
    return s;
  }

  /// 该组已勾选（待删除）文件的总大小，即可释放空间。
  int freeBytesOf(DuplicateGroup g) {
    final sel = selections[g.key];
    if (sel == null || sel.isEmpty) return 0;
    return g.songs
        .where((s) => sel.contains(s.path))
        .fold(0, (p, e) => p + e.sizeBytes);
  }

  /// 完整章指纹：范围与全部相关开关（短音频/假无损/文件指纹/
  /// 组内版本细分）任一变化，章失效，走全局扫描。
  /// 保留规则/每组保留数不在内：自动勾选每轮按当前设置重算。
  String scanScopeKey() {
    final base = SettingsService.scanAllDirsNotifier.value
        ? 'all'
        : 'dirs:${(List<String>.from(SettingsService.scanDirsNotifier.value)..sort()).join(',')}';
    var key = base;
    if (SettingsService.includeShortSongsNotifier.value) key = '$key+short';
    if (SettingsService.spectralEnabledNotifier.value) key = '$key+spectral';
    if (SettingsService.fingerprintEnabledNotifier.value) {
      key = '$key+fingerprint';
    }
    if (SettingsService.crossLingualEnabledNotifier.value) {
      key = '$key+subdivide';
    }
    return key;
  }

  /// 完整性判定（纯函数，便于测试）：盖章须同时满足遍历走完、
  /// 没有目录读不了被跳过、每个发现文件都有结果（读到/明确过滤/
  /// 失败计数对账）。单个文件损坏可跳过计数，失败超过少量阈值
  /// （>5 首或 >发现总数 1%）视为批量失败，不完整。
  /// 分组跑完与缓存写成功在 scan() 后段另行判定。
  static bool isCompleteScan(ScanAllResult r) {
    if (r.unreadableDirs > 0) return false;
    if (!r.accounted) return false;
    if (r.failedFiles > 5) return false;
    if (r.discovered > 0 && r.failedFiles > r.discovered * 0.01) {
      return false;
    }
    return true;
  }

  /// 三路决策（纯函数，便于测试）：验章不过→全局；章有效且清单
  /// 零变化→复用；变化（新增+变更+删除）≤总数 20% 且 ≤200 首→局部；
  /// 超阈值→全局。判断依据是文件变化，不是距上次扫描的时间。
  static ScanMode decideScanMode({
    required bool stampValid,
    required int changed,
    required int deleted,
    required int total,
  }) {
    if (!stampValid) return ScanMode.global;
    final diff = changed + deleted;
    if (diff == 0) return ScanMode.reuse;
    if (diff <= 200 && diff <= total * 0.2) return ScanMode.local;
    return ScanMode.global;
  }

  /// 启动恢复：从上次完整扫描缓存恢复曲库与整理结果，未重新扫描
  /// 也能看歌听歌。不验章——改过开关/范围后章对不上，曲库也不能
  /// 变空，先用上次完整结果顶着并标记待重扫，下次扫描走全局。
  Future<void> loadCachedSongs() async {
    final gen = _scanGeneration;
    try {
      final cache = await ScanCache.loadAny();
      if (cache == null || scanning || allSongs.isNotEmpty) return;
      if (gen != _scanGeneration) return; // 期间已开扫，不覆盖
      backfillSpectral(cache.allFiles, cache.groups);
      hasCompletedScan = true;
      allSongs = cache.allFiles;
      totalSongs = cache.totalSongs;
      groups = cache.groups
          .where((grp) => !IgnoreService.isIgnored(grp.key))
          .toList();
      for (final grp in groups) {
        selections[grp.key] = autoSelectionFor(grp);
      }
      needsRescan =
          cache.scopeKey != scanScopeKey() ||
          cache.groupingVersion != SimilarityService.groupingVersion;
      if (groups.isNotEmpty) {
        status = '发现 ${groups.length} 组重复';
      } else if (totalSongs > 0) {
        status = '未发现重复（共 $totalSongs 首）';
      }
      notifyListeners();
      // 启动空闲后台预建封面缩略图，跳字母直接出图。
      unawaited(
        CoverArtService.prebuild(allSongs, delay: const Duration(seconds: 2)),
      );
      // 封面/歌词检测结果从持久缓存水合：冷启动待完善数字就是真的，
      // 不等重扫。只读缓存不调原生，未检测的仍显示待检测。
      unawaited(_hydrateMediaTags());
    } catch (e) {
      AppLog.warn('scan_coordinator ignored error', e);
    }
  }

  /// 自动扫描判定：距上次扫描超过设定天数才扫（纯函数，便于测试）。
  static bool shouldAutoScan(int lastScanMs, int days, int nowMs) =>
      nowMs - lastScanMs > days * 24 * 3600 * 1000;

  /// 启动时：若开启自动扫描且距离上次扫描超过设定天数，则自动扫描。
  Future<void> maybeAutoScan() async {
    if (!SettingsService.autoScanNotifier.value) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final last = prefs.getInt('last_scan_time') ?? 0;
      final days = SettingsService.autoScanDaysNotifier.value;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (shouldAutoScan(last, days, now)) {
        // 等 UI 就绪再扫
        await Future.delayed(const Duration(seconds: 2));
        if (!scanning) scan();
      }
    } catch (e) {
      AppLog.warn('scan_coordinator ignored error', e);
    }
  }

  Future<void> _recordScanTime() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        'last_scan_time',
        DateTime.now().millisecondsSinceEpoch,
      );
    } catch (e) {
      AppLog.warn('scan_coordinator ignored error', e);
    }
  }

  /// 节流更新扫描进度：按时间节流（120ms）只推独立 notifier，
  /// 不 notifyListeners 整树重建。此前每找到一首就整树 rebuild，
  /// 3000 首时扫描动画帧被通知洪水挤掉。阶段变化立即推。
  DateTime _lastProgressPush = DateTime.fromMillisecondsSinceEpoch(0);
  void _updateScanProgress(double p, String phase) {
    scanProgress = p.clamp(0.0, 1.0);
    final phaseChanged = scanPhase != phase;
    scanPhase = phase;
    final now = DateTime.now();
    if (phaseChanged ||
        now.difference(_lastProgressPush).inMilliseconds >= 120) {
      _lastProgressPush = now;
      if (scanFoundNotifier.value != scanFound) {
        scanFoundNotifier.value = scanFound;
      }
    }
  }

  /// 扫描设置快照（M10）：扫描开始时捕获范围与全部相关
  /// 开关/保留规则，全程只用快照；扫描中切开关不盖错章，
  /// 完成时若当前设置已变，标记待重扫。
  ({
    String scopeKey,
    bool includeShort,
    bool scanAllDirs,
    List<String> scanDirs,
    bool fingerprint,
    bool crossLingual,
    bool spectral,
    int keepBest,
    String keepRule,
    String keepDir,
  })
  _captureSettings() => (
    scopeKey: scanScopeKey(),
    includeShort: SettingsService.includeShortSongsNotifier.value,
    scanAllDirs: SettingsService.scanAllDirsNotifier.value,
    scanDirs: List<String>.from(SettingsService.scanDirsNotifier.value),
    fingerprint: SettingsService.fingerprintEnabledNotifier.value,
    crossLingual: SettingsService.crossLingualEnabledNotifier.value,
    spectral: SettingsService.spectralEnabledNotifier.value,
    keepBest: SettingsService.keepBestNotifier.value,
    keepRule: SettingsService.keepRuleNotifier.value,
    keepDir: SettingsService.keepDirNotifier.value,
  );

  /// 按保留规则给一组算自动勾选；同名不同版本组不自动勾选，用户手动决定。
  /// [settings] 非空时用扫描快照的保留规则（M10）。
  Set<String> autoSelectionFor(
    DuplicateGroup grp, {
    ({int keepBest, String keepRule, String keepDir})? settings,
  }) {
    return grp.noAutoSelect
        ? <String>{}
        : QualityService.autoSelectByRule(
            grp.songs,
            keepBest:
                settings?.keepBest ?? SettingsService.keepBestNotifier.value,
            rule: settings?.keepRule ?? SettingsService.keepRuleNotifier.value,
            preferredDir:
                settings?.keepDir ?? SettingsService.keepDirNotifier.value,
          );
  }

  /// 假无损结果回填 allSongs（M9）：频谱分析填在分组副本上，
  /// 曲库列表对象没有；按 path 把 spectral 同步回清单对象，
  /// 待完善/假无损计数与落盘清单才不漏列。
  static void backfillSpectral(
    List<SongFile> all,
    List<DuplicateGroup> groups,
  ) {
    final byPath = <String, SongFile>{};
    for (final g in groups) {
      for (final s in g.songs) {
        if (s.spectral != null) byPath[s.path] = s;
      }
    }
    if (byPath.isEmpty) return;
    for (final s in all) {
      final src = byPath[s.path];
      if (src != null && s.spectral == null) s.spectral = src.spectral;
    }
  }

  /// 智能选中：按保留规则对全部组重新自动勾选。
  void smartSelect() {
    for (final g in groups) {
      selections[g.key] = autoSelectionFor(g);
      if (scanning) {
        _selectionOverridesDuringScan[g.key] = {...selections[g.key]!};
      }
    }
    notifyListeners();
  }

  /// 清空选择。
  void clearSelections() {
    selections.updateAll((k, v) => <String>{});
    if (scanning) {
      for (final k in selections.keys) {
        _selectionOverridesDuringScan[k] = <String>{};
      }
    }
    notifyListeners();
  }

  /// 勾选/取消一首歌。
  void toggleSelection(SongFile s, String key, bool v) {
    final set = selections[key] ?? <String>{};
    if (v) {
      set.add(s.path);
    } else {
      set.remove(s.path);
    }
    selections[key] = set;
    if (scanning) _selectionOverridesDuringScan[key] = {...set};
    notifyListeners();
  }

  /// 单组按保留规则重新勾选（组卡「选最差」）。
  void selectWorst(DuplicateGroup g) {
    selections[g.key] = autoSelectionFor(g);
    if (scanning) {
      _selectionOverridesDuringScan[g.key] = {...selections[g.key]!};
    }
    notifyListeners();
  }

  /// 整组全勾、一个不保留的组数（#26）：删除确认据此
  /// 单独警告，不能再套「每组保留 N 个」的说法。
  static int zeroRetentionGroupCount(
    List<DuplicateGroup> groups,
    Map<String, Set<String>> selections,
  ) {
    var count = 0;
    for (final g in groups) {
      final sel = selections[g.key] ?? const <String>{};
      if (g.songs.isNotEmpty && g.songs.every((s) => sel.contains(s.path))) {
        count++;
      }
    }
    return count;
  }

  /// 单组反选。
  void invertSelection(DuplicateGroup g) {
    final sel = selections[g.key] ?? {};
    final all = g.songs.map((e) => e.path).toSet();
    selections[g.key] = all.difference(sel);
    if (scanning) {
      _selectionOverridesDuringScan[g.key] = {...selections[g.key]!};
    }
    notifyListeners();
  }

  /// 忽略一组：持久化标记并从当前结果移除。
  Future<void> ignoreGroup(DuplicateGroup g) async {
    if (scanning) _ignoredDuringScan.add(g.key);
    final ok = await IgnoreService.ignore(g.key, label: g.displayTitle);
    if (!ok) {
      // 落盘失败：组保留、期间变更集撤回，不假装已忽略（#1）。
      _ignoredDuringScan.remove(g.key);
      status = '忽略失败，请稍后再试';
      notifyListeners();
      return;
    }
    groups.removeWhere((x) => x.key == g.key);
    selections.remove(g.key);
    status = '已忽略 1 组，剩余 ${groups.length} 组';
    notifyListeners();
  }

  /// 删除成功后把被删文件从结果里剔除，剩不足 2 首的组整组移除。
  void applyDeletion(Set<String> deletedPaths, int deletedCount) {
    if (scanning) _deletedDuringScan.addAll(deletedPaths);
    final ng = <DuplicateGroup>[];
    for (final gg in groups) {
      final rem = gg.songs
          .where((s) => !deletedPaths.contains(s.path))
          .toList();
      if (rem.length >= 2) {
        ng.add(
          DuplicateGroup(
            key: gg.key,
            songs: QualityService.sortByQualityDesc(rem),
            displayTitle: gg.displayTitle,
            reason: gg.reason,
            // 删除后保留 noAutoSelect（M11）：剩余组不能因为
            // 删了一首就变成可自动勾选。
            noAutoSelect: gg.noAutoSelect,
          ),
        );
      }
      selections[gg.key]?.removeAll(deletedPaths);
    }
    groups = ng;
    // 曲库列表同步移除已删歌曲，不等下次扫描
    allSongs = allSongs.where((s) => !deletedPaths.contains(s.path)).toList();
    totalSongs = allSongs.length;
    status = '已移至回收站 $deletedCount 个，剩余 ${groups.length} 组';
    notifyListeners();
  }

  /// 回到空状态（结果页返回键）。
  void clearResults() {
    // 扫描中回空状态：取消本轮，不让扫描完成覆盖用户刚清掉的结果（#1）。
    if (scanning) cancelScan();
    groups = [];
    selections.clear();
    lastScanError = null;
    status = '准备就绪';
    notifyListeners();
  }

  /// 完整扫描一轮：验章 → 清单比对三路（复用/局部/全局）→
  /// 分组 → 自动勾选 → 盖章存缓存/历史。
  ///
  /// 只有完整跑完才替换当前结果并盖章；取消/失败是半成品，
  /// 不覆盖上次完整结果，状态行恢复扫描前，不卡「正在扫描」。
  Future<ScanOutcome> scan() async {
    if (scanning) {
      _rescanQueued = true;
      return ScanOutcome.busy;
    }
    // 空范围守卫（#13）：没选目录不启动扫描、不覆盖上次
    // 完整结果、不盖章；明确报错让用户去设置选目录。
    if (AudioScanner.hasEmptyScope(
      scanAllDirs: SettingsService.scanAllDirsNotifier.value,
      scanDirs: SettingsService.scanDirsNotifier.value,
    )) {
      const error = EmptyScanScopeError();
      lastScanError = error;
      needsRescan = true;
      notifyListeners();
      onScanError?.call(error);
      return ScanOutcome.failed;
    }
    final totalSw = Stopwatch()..start();
    final stageMs = <String, int>{};
    var newOrChanged = -1;
    final prevStatus = status;
    // 设置快照（M10）+ 本轮代次与待合并变更清零（M18）。
    final settings = _captureSettings();
    // 空范围守卫：不调扫描、不盖章、不覆盖上次完整结果，只报错。
    if (SettingsService.isEmptyScanScope(
      settings.scanAllDirs,
      settings.scanDirs,
    )) {
      const error = ServiceError(ServiceErrorCode.scanScopeEmpty);
      lastScanError = error;
      status = prevStatus;
      notifyListeners();
      onScanError?.call(error);
      return ScanOutcome.failed;
    }
    final generation = ++_scanGeneration;
    _deletedDuringScan.clear();
    _ignoredDuringScan.clear();
    _selectionOverridesDuringScan.clear();
    scanning = true;
    _cancelRequested = false;
    lastScanError = null;
    status = '正在扫描媒体库...';
    scanProgress = 0;
    scanFound = 0;
    scanFoundNotifier.value = 0;
    scanPhase = '扫描媒体库';
    notifyListeners();
    try {
      final scopeKey = settings.scopeKey;
      var sw = Stopwatch()..start();
      final cache = await ScanCache.load(scopeKey);
      stageMs['cacheLoadMs'] = sw.elapsedMilliseconds;
      if (_cancelRequested) return _finishCancelled(prevStatus);
      final cachedSongs = cache == null
          ? null
          : {for (final s in cache.allFiles) s.path: s};

      sw = Stopwatch()..start();
      final scanResult = await _scanAll(
        includeShort: settings.includeShort,
        scanAllDirs: settings.scanAllDirs,
        scanDirs: settings.scanDirs,
        cachedSongs: cachedSongs,
        onMediaProgress: (stage, fraction, processed, total) {
          final overall = stage == 'walk'
              ? 0.5 * fraction
              : 0.5 + 0.1 * fraction;
          final label = stage == 'walk' ? '正在查找文件' : '扫描媒体库';
          if (processed > scanFound) scanFound = processed;
          _updateScanProgress(overall, label);
        },
      );
      stageMs['mediaScanMs'] = sw.elapsedMilliseconds;
      if (_cancelRequested) return _finishCancelled(prevStatus);
      if (!isCompleteScan(scanResult)) {
        AppLog.error(
          '[song_dedup] scan incomplete: discovered=${scanResult.discovered} '
          'unreadableDirs=${scanResult.unreadableDirs} '
          'failedFiles=${scanResult.failedFiles} '
          'filtered=${scanResult.filtered} songs=${scanResult.songs.length}',
        );
        throw const ServiceError(ServiceErrorCode.scanIncomplete);
      }
      var all = scanResult.songs;

      var mode = ScanMode.global;
      ({List<SongFile> changed, List<SongFile> unchanged})? diff;
      var deletedCount = 0;
      if (cache != null) {
        diff = ScanCache.splitNewVsOld(all, cache.allFiles);
        final currentPaths = all.map((s) => s.path).toSet();
        deletedCount = cache.allFiles
            .where((s) => !currentPaths.contains(s.path))
            .length;
        newOrChanged = diff.changed.length;
        mode = decideScanMode(
          stampValid: true,
          changed: diff.changed.length,
          deleted: deletedCount,
          total: all.length,
        );
      }
      stageMs['scanMode'] = mode.index;

      List<DuplicateGroup> allGroups;
      if (mode == ScanMode.reuse) {
        allGroups = cache!.groups;
      } else {
        _updateScanProgress(0.6, '标题时长分组');
        void progress(double f, String label) =>
            _updateScanProgress(0.6 + 0.4 * f, label);
        if (mode == ScanMode.local) {
          final byPath = {for (final s in all) s.path: s};
          final changedPaths = diff!.changed.map((s) => s.path).toSet();
          final oldGroups = ScanCache.refreshGroups(
            cache!.groups,
            byPath,
            changedPaths,
          );
          allGroups = await SimilarityService.groupIncremental(
            newSongs: diff.changed,
            oldSongs: diff.unchanged,
            oldGroups: oldGroups,
            enableFingerprint: settings.fingerprint,
            enableCrossLingual: settings.crossLingual,
            enableSpectral: settings.spectral,
            onProgress: (done, total) =>
                progress(total == 0 ? 1 : done / total, '文件指纹分析'),
            onChromaProgress: (done, total) =>
                progress(total == 0 ? 1 : done / total, '声学细分'),
            onSpectralProgress: (done, total) =>
                progress(total == 0 ? 1 : done / total, '频谱分析'),
            stageMs: stageMs,
            isCancelled: () => _cancelRequested,
          );
        } else {
          allGroups = await SimilarityService.groupSimilarSongsWithFingerprint(
            all,
            enableFingerprint: settings.fingerprint,
            enableCrossLingual: settings.crossLingual,
            enableSpectral: settings.spectral,
            onProgress: (done, total) =>
                progress(total == 0 ? 1 : done / total, '文件指纹分析'),
            onChromaProgress: (done, total) =>
                progress(total == 0 ? 1 : done / total, '声学细分'),
            onSpectralProgress: (done, total) =>
                progress(total == 0 ? 1 : done / total, '频谱分析'),
            stageMs: stageMs,
            isCancelled: () => _cancelRequested,
          );
        }
      }
      if (_cancelRequested) return _finishCancelled(prevStatus);

      // 合并扫描期间变更（M18/#1）：已删路径从清单/组中剔除并
      // 复验残组，忽略组过滤，手动勾选覆盖自动勾选。盖章保存
      // 期间新到的变更不能被 finally 清掉：保存后比对变更集，
      // 变了就再合并再盖章（最多三轮），仍在变则结果照常合并
      // 最后一轮并标记待重扫，绝不整轮覆盖期间变更。
      // 重复分析完整性（#20）：部分分析失败超阈值时结果
      // 照常展示但不盖完整章、标记待重扫。
      final analysisIncomplete =
          mode != ScanMode.reuse &&
          SimilarityService.analysisIncomplete(
            SimilarityService.lastAnalysisFailures,
            SimilarityService.lastAnalysisTargets,
          );
      if (analysisIncomplete) {
        AppLog.error(
          '[song_dedup] analysis incomplete: '
          'failures=${SimilarityService.lastAnalysisFailures}/'
          '${SimilarityService.lastAnalysisTargets}',
        );
      }
      var g = <DuplicateGroup>[];
      var newSelections = <String, Set<String>>{};
      var hasMutations = false;
      var mutationsSettled = true;
      var historyRecorded = false;
      String? stampSnapshot;
      var stampSnapshotTaken = false;
      bool setEq<T>(Set<T> a, Set<T> b) =>
          a.length == b.length && a.containsAll(b);
      for (var attempt = 0; attempt < 3; attempt++) {
        final deletedDuring = {..._deletedDuringScan};
        final ignoredDuring = {..._ignoredDuringScan};
        final overrides = {
          for (final e in _selectionOverridesDuringScan.entries)
            e.key: {...e.value},
        };
        if (deletedDuring.isNotEmpty) {
          all = all.where((s) => !deletedDuring.contains(s.path)).toList();
          allGroups = [
            for (final grp in allGroups)
              if (grp.songs.any((s) => !deletedDuring.contains(s.path)))
                DuplicateGroup(
                  key: grp.key,
                  songs: grp.songs
                      .where((s) => !deletedDuring.contains(s.path))
                      .toList(),
                  displayTitle: grp.displayTitle,
                  reason: grp.reason,
                  noAutoSelect: grp.noAutoSelect,
                ),
          ].where((grp) => grp.songs.length >= 2).toList();
          allGroups = SimilarityService.revalidateGroups(allGroups);
        }
        backfillSpectral(all, allGroups);
        g = allGroups
            .where(
              (grp) =>
                  !ignoredDuring.contains(grp.key) &&
                  !IgnoreService.isIgnored(grp.key),
            )
            .toList();
        final keepSettings = (
          keepBest: settings.keepBest,
          keepRule: settings.keepRule,
          keepDir: settings.keepDir,
        );
        newSelections = <String, Set<String>>{};
        sw = Stopwatch()..start();
        for (final grp in g) {
          final override = overrides[grp.key];
          if (override != null) {
            final memberPaths = grp.songs.map((s) => s.path).toSet();
            newSelections[grp.key] = override.intersection(memberPaths);
          } else {
            newSelections[grp.key] = autoSelectionFor(
              grp,
              settings: keepSettings,
            );
          }
        }
        stageMs['autoSelectMs'] = sw.elapsedMilliseconds;
        if (_cancelRequested) return _finishCancelled(prevStatus);
        hasMutations =
            deletedDuring.isNotEmpty ||
            ignoredDuring.isNotEmpty ||
            overrides.isNotEmpty;
        if (!analysisIncomplete && (mode != ScanMode.reuse || hasMutations)) {
          if (!stampSnapshotTaken) {
            stampSnapshot = await ScanCache.readRaw();
            stampSnapshotTaken = true;
            if (_cancelRequested) return _finishCancelled(prevStatus);
          }
          debugOnBeforeStamp?.call();
          sw = Stopwatch()..start();
          final saved = await ScanCache.save(
            groups: allGroups,
            selections: newSelections,
            scopeKey: scopeKey,
            totalSongs: all.length,
            allSongs: all,
          );
          if (!saved) {
            throw const ServiceError(ServiceErrorCode.scanIncomplete);
          }
          stageMs['cacheSaveMs'] = sw.elapsedMilliseconds;
          if (_cancelRequested) {
            if (!await ScanCache.restoreRaw(stampSnapshot)) {
              return _finishCancelRollbackFailed(prevStatus);
            }
            return _finishCancelled(prevStatus);
          }
        }
        final changedSinceSnapshot =
            !setEq(deletedDuring, _deletedDuringScan) ||
            !setEq(ignoredDuring, _ignoredDuringScan) ||
            overrides.length != _selectionOverridesDuringScan.length ||
            overrides.entries.any(
              (e) => !setEq(
                e.value,
                _selectionOverridesDuringScan[e.key] ?? const {},
              ),
            );
        mutationsSettled = !changedSinceSnapshot;
        if (changedSinceSnapshot && attempt < 2) continue;
        if (!analysisIncomplete &&
            (mode != ScanMode.reuse || hasMutations) &&
            !historyRecorded) {
          stageMs['totalMs'] = totalSw.elapsedMilliseconds;
          await ScanHistoryService.record(
            groups: g,
            selections: newSelections,
            totalSongs: all.length,
            scopeKey: scopeKey,
            stageMs: stageMs,
            newOrChanged: newOrChanged,
            includeShort: settings.includeShort,
            allSongs: all,
          );
          historyRecorded = true;
          if (_cancelRequested) {
            if (!await ScanCache.restoreRaw(stampSnapshot)) {
              return _finishCancelRollbackFailed(prevStatus);
            }
            return _finishCancelled(prevStatus);
          }
          // 历史记录期间又来变更：再合并一轮（不重复记历史）。
          final changedDuringHistory =
              !setEq(deletedDuring, _deletedDuringScan) ||
              !setEq(ignoredDuring, _ignoredDuringScan);
          if (changedDuringHistory && attempt < 2) {
            mutationsSettled = false;
            continue;
          }
          mutationsSettled = !changedDuringHistory;
        } else {
          stageMs['totalMs'] = totalSw.elapsedMilliseconds;
        }
        break;
      }
      if (generation != _scanGeneration) return ScanOutcome.cancelled;

      hasCompletedScan = true;
      allSongs = all;
      totalSongs = all.length;
      groups = g;
      selections
        ..clear()
        ..addAll(newSelections);
      // 扫描中改过设置：本轮按快照完成，标记待重扫（M10）。
      needsRescan = scanScopeKey() != settings.scopeKey || !mutationsSettled;
      status = g.isEmpty ? '未发现重复（共 $totalSongs 首）' : '发现 ${g.length} 组重复';
      if (analysisIncomplete) status = '$status（部分分析失败，待重扫）';
      notifyListeners();
      unawaited(CoverArtService.prebuild(allSongs));
      ensureMediaTagsChecked();
      AppLog.info(
        '[song_dedup] scan done: ${g.length} groups, total=$totalSongs',
      );
      _recordScanTime();
      for (final grp in g.take(5)) {
        AppLog.info(
          '[song_dedup] group reason=${grp.reason} '
          'songs=${grp.songs.length} '
          'bitrates=${grp.songs.map((s) => s.bitrateKbps).toList()}',
        );
      }
      return mode == ScanMode.reuse && !hasMutations
          ? ScanOutcome.reused
          : ScanOutcome.completed;
    } catch (e) {
      lastScanError = e;
      status = prevStatus;
      notifyListeners();
      onScanError?.call(e);
      return ScanOutcome.failed;
    } finally {
      scanning = false;
      _cancelRequested = false;
      _deletedDuringScan.clear();
      _ignoredDuringScan.clear();
      _selectionOverridesDuringScan.clear();
      notifyListeners();
      if (_rescanQueued && !_disposed) {
        _rescanQueued = false;
        unawaited(scan());
      }
    }
  }

  /// 取消后旧章回滚失败（#10）：新章可能已落盘，不能报
  /// 「取消成功」；如实报失败并标记待重扫，下轮全量校正。
  ScanOutcome _finishCancelRollbackFailed(String prevStatus) {
    needsRescan = true;
    const error = ServiceError(ServiceErrorCode.scanIncomplete);
    lastScanError = error;
    status = prevStatus;
    AppLog.error('[song_dedup] scan cancel rollback failed, needs rescan');
    onScanError?.call(error);
    return ScanOutcome.failed;
  }

  ScanOutcome _finishCancelled(String prevStatus) {
    status = prevStatus;
    AppLog.info('[song_dedup] scan cancelled, keep last complete result');
    return ScanOutcome.cancelled;
  }

  Future<MediaTagsCache> _loadTagsCache() async =>
      _tagsCache ??= await MediaTagsCache.load();

  /// 冷启动水合：把持久缓存里已有的封面/歌词检测结果填进 maps。
  /// 只认 path+size 对得上的条目（文件变过大小对不上，自然待检测）；
  /// 不调原生检测，未查过的歌保持待检测。
  Future<void> _hydrateMediaTags() async {
    try {
      final cache = await _loadTagsCache();
      var changed = false;
      for (final song in allSongs) {
        if (hasCoverMap.containsKey(song.path)) continue;
        final lrcSig = await MediaTagsCache.lrcSignature(song.path);
        final r = cache.get(
          song.path,
          song.sizeBytes,
          mtime: song.dateModified,
          lrcSig: lrcSig,
        );
        if (r == null) continue;
        hasCoverMap[song.path] = r['hasCover']!;
        hasLyricsMap[song.path] = r['hasLyrics']!;
        changed = true;
      }
      if (changed && !_disposed) {
        _tagsVersion++;
        notifyListeners();
      }
    } catch (e) {
      AppLog.warn('scan_coordinator ignored error', e);
    }
  }

  /// 后台批量检测封面/歌词：全库逐个查，结果进 maps 并持久化。
  ///
  /// 待完善队列要全库口径，所以目标是 allSongs 里还没结果的歌，
  /// 不再只查重复组内（组外歌曲的无封面/无歌词同样要进队列）。
  /// 先查持久缓存（path+size 命中直接用，不调原生），未命中才调
  /// 原生 mediaTags；攒批落盘+通知，不每首整树刷新。重复调用
  /// （扫描完成、进待完善页）靠 [mediaTagsChecking] 防并发重入，
  /// 查完后 maps 齐全，再调直接返回。
  void ensureMediaTagsChecked() {
    if (mediaTagsChecking || _disposed) return;
    final targets = [
      for (final song in allSongs)
        if (!hasCoverMap.containsKey(song.path) ||
            !hasLyricsMap.containsKey(song.path))
          song,
    ];
    if (targets.isEmpty) return;
    mediaTagsChecking = true;
    unawaited(_runMediaTagsCheck(targets));
  }

  Future<void> _runMediaTagsCheck(List<SongFile> targets) async {
    var filled = 0;
    mediaTagsCheckFailed = 0;
    try {
      final cache = await _loadTagsCache();
      var sinceFlush = 0;
      for (final song in targets) {
        // 逐首隔离（#19）：单首异常只记失败继续下一首，
        // 不整轮卡死、其余歌的检测不被拖住。
        try {
          await _checkOneMediaTag(song, cache, () {
            filled++;
            sinceFlush++;
          });
        } catch (e) {
          mediaTagsCheckFailed++;
          AppLog.warn('media tags check one failed', e);
          continue;
        }
        if (sinceFlush >= 25) {
          sinceFlush = 0;
          try {
            await cache.flush();
          } catch (e) {
            AppLog.warn('media tags flush failed', e);
          }
          notifyListeners();
        }
      }
      if (sinceFlush > 0) {
        try {
          await cache.flush();
        } catch (e) {
          AppLog.warn('media tags flush failed', e);
        }
      }
    } catch (e) {
      AppLog.warn('scan_coordinator ignored error', e);
    } finally {
      mediaTagsChecking = false;
      notifyListeners();
      if (filled > 0 && !_disposed) ensureMediaTagsChecked();
    }
  }

  Future<void> _checkOneMediaTag(
    SongFile song,
    MediaTagsCache cache,
    void Function() onFilled,
  ) async {
    {
      {
        if (_disposed) return;
        // 等待期间可能已被别的路径填上（如编辑后失效重查），跳过。
        if (hasCoverMap.containsKey(song.path) &&
            hasLyricsMap.containsKey(song.path)) {
          return;
        }
        final lrcSig = await MediaTagsCache.lrcSignature(song.path);
        var r = cache.get(
          song.path,
          song.sizeBytes,
          mtime: song.dateModified,
          lrcSig: lrcSig,
        );
        final fromCache = r != null;
        final generation = cache.generation;
        r ??= await MediaTagsService.checkTags(song.id, song.path);
        if (r != null) {
          cache.putMemory(
            song.path,
            song.sizeBytes,
            r['hasCover']!,
            r['hasLyrics']!,
            mtime: song.dateModified,
            lrcSig: lrcSig,
            generation: generation,
          );
          hasCoverMap[song.path] = r['hasCover']!;
          hasLyricsMap[song.path] = r['hasLyrics']!;
          _tagsVersion++;
          onFilled();
        } else {
          mediaTagsCheckFailed++;
        }
        // 原生调用后稍歇，别和封面预建抢原生线程池；缓存命中不歇。
        if (!fromCache) {
          await Future.delayed(const Duration(milliseconds: 10));
        }
      }
    }
  }

  /// Lyrico 编辑保存后失效该歌的封面/歌词检测结果：文件可能已变
  /// （加封面改大小），同名 .lrc 也可能刚生成（音频文件本身没变、
  /// 缓存按 size 命中会给旧结果），所以内存与持久缓存一起清掉，
  /// 随后重扫+重查，已修好的自动从待完善队列划掉。
  Future<void> invalidateMediaTags(String path) async {
    hasCoverMap.remove(path);
    hasLyricsMap.remove(path);
    _tagsVersion++;
    CoverArtService.invalidatePath(path);
    try {
      final cache = await _loadTagsCache();
      cache.invalidate(path);
      await cache.flush();
    } catch (e) {
      AppLog.warn('scan_coordinator ignored error', e);
    }
    notifyListeners();
  }
}
