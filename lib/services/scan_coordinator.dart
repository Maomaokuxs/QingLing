import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/duplicate_group.dart';
import '../models/song_file.dart';
import 'app_log.dart';
import 'audio_scanner.dart';
import 'ignore_service.dart';
import 'media_tags_service.dart';
import 'quality_service.dart';
import 'scan_cache.dart';
import 'scan_history_service.dart';
import 'settings_service.dart';
import 'similarity_service.dart';

/// 原生媒体扫描的函数签名，与 [AudioScanner.scanAll] 一致，测试可注入假实现。
typedef ScanAllFn =
    Future<List<SongFile>> Function({
      bool includeShort,
      Map<String, SongFile>? cachedSongs,
      void Function(String stage, double fraction, int processed, int total)?
      onMediaProgress,
    });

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

  /// 最近一次扫描失败的异常（服务层错误只带错误码）；
  /// 失败文案由界面层按码映射，协调器不拼文案。
  Object? lastScanError;
  double scanProgress = 0;
  String scanPhase = '';

  /// 本次扫描已找到的歌曲数（媒体扫描 processed），整理页原地显示。
  int scanFound = 0;
  List<DuplicateGroup> groups = [];
  List<SongFile> allSongs = [];
  final Map<String, Set<String>> selections = {};
  int totalSongs = 0;
  final Map<String, bool> hasCoverMap = {};
  final Map<String, bool> hasLyricsMap = {};

  /// 扫描失败回调：界面挂上后弹提示，协调器本身不碰 UI。
  void Function(Object error)? onScanError;

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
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

  /// 扫描范围指纹：范围、短音频开关或假无损开关变化则缓存失效，走全量扫描。
  String scanScopeKey() {
    final base = SettingsService.scanAllDirsNotifier.value
        ? 'all'
        : 'dirs:${(List<String>.from(SettingsService.scanDirsNotifier.value)..sort()).join(',')}';
    var key = SettingsService.includeShortSongsNotifier.value
        ? '$base+short'
        : base;
    if (SettingsService.spectralEnabledNotifier.value) key = '$key+spectral';
    return key;
  }

  /// 启动恢复：从扫描缓存恢复全部歌曲清单，未重新扫描也能进全部歌曲页看歌，
  /// 不必等扫完。缓存失效/无缓存时保持空列表，入口仍常驻可见。
  Future<void> loadCachedSongs() async {
    try {
      final cache = await ScanCache.load(scanScopeKey());
      if (cache == null || scanning || allSongs.isNotEmpty) return;
      allSongs = cache.allFiles;
      totalSongs = cache.totalSongs;
      notifyListeners();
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

  /// 节流更新扫描进度：变化超过 1% 或阶段变化时才通知界面。
  int _lastNotifiedFound = 0;
  void _updateScanProgress(double p, String phase) {
    final np = p.clamp(0.0, 1.0);
    if ((np - scanProgress).abs() >= 0.01 ||
        scanPhase != phase ||
        scanFound != _lastNotifiedFound) {
      _lastNotifiedFound = scanFound;
      scanProgress = np;
      scanPhase = phase;
      notifyListeners();
    }
  }

  /// 按保留规则给一组算自动勾选；同名不同版本组不自动勾选，用户手动决定。
  Set<String> autoSelectionFor(DuplicateGroup grp) {
    return grp.noAutoSelect
        ? <String>{}
        : QualityService.autoSelectByRule(
            grp.songs,
            keepBest: SettingsService.keepBestNotifier.value,
            rule: SettingsService.keepRuleNotifier.value,
            preferredDir: SettingsService.keepDirNotifier.value,
          );
  }

  /// 智能选中：按保留规则对全部组重新自动勾选。
  void smartSelect() {
    for (final g in groups) {
      selections[g.key] = autoSelectionFor(g);
    }
    notifyListeners();
  }

  /// 清空选择。
  void clearSelections() {
    selections.updateAll((k, v) => <String>{});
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
    notifyListeners();
  }

  /// 单组按保留规则重新勾选（组卡「选最差」）。
  void selectWorst(DuplicateGroup g) {
    selections[g.key] = autoSelectionFor(g);
    notifyListeners();
  }

  /// 单组反选。
  void invertSelection(DuplicateGroup g) {
    final sel = selections[g.key] ?? {};
    final all = g.songs.map((e) => e.path).toSet();
    selections[g.key] = all.difference(sel);
    notifyListeners();
  }

  /// 忽略一组：持久化标记并从当前结果移除。
  Future<void> ignoreGroup(DuplicateGroup g) async {
    await IgnoreService.ignore(g.key, label: g.displayTitle);
    groups.removeWhere((x) => x.key == g.key);
    selections.remove(g.key);
    status = '已忽略 1 组，剩余 ${groups.length} 组';
    notifyListeners();
  }

  /// 删除成功后把被删文件从结果里剔除，剩不足 2 首的组整组移除。
  void applyDeletion(Set<String> deletedPaths, int deletedCount) {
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
          ),
        );
      }
      selections[gg.key]?.removeAll(deletedPaths);
    }
    groups = ng;
    status = '已移至回收站 $deletedCount 个，剩余 ${groups.length} 组';
    notifyListeners();
  }

  /// 回到空状态（结果页返回键）。
  void clearResults() {
    groups = [];
    selections.clear();
    lastScanError = null;
    status = '准备就绪';
    notifyListeners();
  }

  /// 完整扫描一轮：读缓存 → 原生扫描 → 分组 → 自动勾选 → 存缓存/历史。
  Future<void> scan() async {
    final totalSw = Stopwatch()..start();
    final stageMs = <String, int>{};
    var newOrChanged = -1;
    scanning = true;
    lastScanError = null;
    status = '正在扫描媒体库...';
    scanProgress = 0;
    scanFound = 0;
    _lastNotifiedFound = 0;
    scanPhase = '扫描媒体库';
    groups = [];
    selections.clear();
    notifyListeners();
    try {
      // 先读缓存：供原生跳过未变文件（只读新增/变更的元数据），
      // 也供增量分组复用旧组。
      final scopeKey = scanScopeKey();
      var sw = Stopwatch()..start();
      final cache = await ScanCache.load(scopeKey);
      stageMs['cacheLoadMs'] = sw.elapsedMilliseconds;
      final cachedSongs = cache == null
          ? null
          : {for (final s in cache.allFiles) s.path: s};

      sw = Stopwatch()..start();
      // 媒体库扫描占大头：原生进度 0→60%，让进度条一直走、不停在 0。
      // walk=遍历目录（约占媒体扫描九成时间）映射到 0-50%，
      // meta=读元数据映射到 50-60%。
      final all = await _scanAll(
        includeShort: SettingsService.includeShortSongsNotifier.value,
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
      allSongs = all;
      totalSongs = all.length;
      // Tier 1~3 在后台 isolate 跑，界面保持响应
      _updateScanProgress(0.6, '标题时长分组');

      // 增量扫描：有缓存时只对新增/变更文件分组，旧组直接复用；
      // 无缓存（首次 / 范围变化 / 手动清除）走全量扫描。
      // 后续阶段占 60%→100%。
      List<DuplicateGroup> allGroups;
      if (cache == null) {
        allGroups = await SimilarityService.groupSimilarSongsWithFingerprint(
          all,
          enableFingerprint: SettingsService.fingerprintEnabledNotifier.value,
          enableCrossLingual: SettingsService.crossLingualEnabledNotifier.value,
          enableSpectral: SettingsService.spectralEnabledNotifier.value,
          onProgress: (done, total) {
            _updateScanProgress(
              0.6 + 0.4 * (done / (total == 0 ? 1 : total)),
              '文件指纹分析',
            );
          },
          onChromaProgress: (done, total) {
            _updateScanProgress(
              0.6 + 0.4 * (done / (total == 0 ? 1 : total)),
              '声学细分',
            );
          },
          onSpectralProgress: (done, total) {
            _updateScanProgress(
              0.6 + 0.4 * (done / (total == 0 ? 1 : total)),
              '频谱分析',
            );
          },
          stageMs: stageMs,
        );
      } else {
        final diff = ScanCache.splitNewVsOld(all, cache.allFiles);
        newOrChanged = diff.changed.length;
        final byPath = {for (final s in all) s.path: s};
        final changedPaths = diff.changed.map((s) => s.path).toSet();
        final oldGroups = ScanCache.refreshGroups(
          cache.groups,
          byPath,
          changedPaths,
        );
        if (diff.changed.isEmpty) {
          // 无新增/变更：旧组即最终结果，跳过分组计算
          allGroups = oldGroups;
        } else {
          allGroups = await SimilarityService.groupIncremental(
            newSongs: diff.changed,
            oldSongs: diff.unchanged,
            oldGroups: oldGroups,
            enableFingerprint: SettingsService.fingerprintEnabledNotifier.value,
            enableCrossLingual:
                SettingsService.crossLingualEnabledNotifier.value,
            enableSpectral: SettingsService.spectralEnabledNotifier.value,
            onProgress: (done, total) {
              _updateScanProgress(
                0.6 + 0.4 * (done / (total == 0 ? 1 : total)),
                '文件指纹分析',
              );
            },
            onChromaProgress: (done, total) {
              _updateScanProgress(
                0.6 + 0.4 * (done / (total == 0 ? 1 : total)),
                '声学细分',
              );
            },
            onSpectralProgress: (done, total) {
              _updateScanProgress(
                0.6 + 0.4 * (done / (total == 0 ? 1 : total)),
                '频谱分析',
              );
            },
            stageMs: stageMs,
          );
        }
      }

      final g = allGroups
          // 跳过用户标记"不是重复"的分组
          .where((grp) => !IgnoreService.isIgnored(grp.key))
          .toList();
      sw = Stopwatch()..start();
      for (final grp in g) {
        selections[grp.key] = autoSelectionFor(grp);
      }
      stageMs['autoSelectMs'] = sw.elapsedMilliseconds;
      // 保存扫描结果（过滤前，含被忽略的组——取消忽略后重扫能恢复）
      sw = Stopwatch()..start();
      await ScanCache.save(
        groups: allGroups,
        selections: selections,
        scopeKey: scopeKey,
        totalSongs: totalSongs,
        allSongs: all,
      );
      stageMs['cacheSaveMs'] = sw.elapsedMilliseconds;
      stageMs['totalMs'] = totalSw.elapsedMilliseconds;
      // 写扫描历史文本报告（供调试核验，adb 可直接读取）
      await ScanHistoryService.record(
        groups: g,
        selections: selections,
        totalSongs: totalSongs,
        scopeKey: scopeKey,
        stageMs: stageMs,
        newOrChanged: newOrChanged,
        includeShort: SettingsService.includeShortSongsNotifier.value,
        allSongs: allSongs,
      );
      groups = g;
      status = g.isEmpty ? '未发现重复（共 $totalSongs 首）' : '发现 ${g.length} 组重复';
      notifyListeners();
      // 扫描后后台批量检测封面/歌词
      _batchMediaTagsCheck();
      AppLog.info(
        '[song_dedup] scan done: ${g.length} groups, total=$totalSongs',
      );
      _recordScanTime();
      for (final grp in g.take(5)) {
        AppLog.info(
          '[song_dedup] group reason=${grp.reason} '
          'songs=${grp.songs.map((s) => '${s.displayName}@${s.bitrateKbps}kbps').toList()}',
        );
      }
    } catch (e) {
      lastScanError = e;
      notifyListeners();
      onScanError?.call(e);
    } finally {
      scanning = false;
      notifyListeners();
    }
  }

  /// 扫描后批量检测封面/歌词：后台逐个查，结果打标签。结果进 MediaTagsCache 持久化。
  Future<void> _batchMediaTagsCheck() async {
    if (groups.isEmpty) return;
    final targets = <SongFile>[];
    for (final g in groups) {
      for (final s in g.songs) {
        if (!hasCoverMap.containsKey(s.path) ||
            !hasLyricsMap.containsKey(s.path)) {
          targets.add(s);
        }
      }
    }
    if (targets.isEmpty) return;
    final cache = await MediaTagsCache.load();
    try {
      for (final s in targets) {
        if (_disposed) return;
        var r = cache.get(s.path, s.sizeBytes);
        r ??= await MediaTagsService.checkTags(s.id, s.path);
        if (r != null) {
          await cache.put(s.path, s.sizeBytes, r['hasCover']!, r['hasLyrics']!);
          hasCoverMap[s.path] = r['hasCover']!;
          hasLyricsMap[s.path] = r['hasLyrics']!;
          notifyListeners();
        }
        await Future.delayed(const Duration(milliseconds: 30));
      }
    } finally {}
  }
}
