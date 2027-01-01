import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'cache_service.dart';

import '../models/duplicate_group.dart';
import '../models/song_file.dart';
import 'similarity_service.dart';
import 'app_log.dart';

/// 扫描结果持久化：groups + 全部文件清单 + 用户勾选 + 扫描范围指纹。
///
/// 用于增量扫描：重扫时对比当前文件清单与缓存的 [allFiles]，
/// 识别新增/删除/变更的文件，只对新增/变更做分组，旧组直接复用。
/// 变更判定用 MediaStore 的 DATE_MODIFIED + 文件大小（[SongFile.dateModified]
/// 与 [SongFile.sizeBytes]），不用 FileStat——scoped storage 下
/// FileStat 走文件路径可能无权限。
///
/// 缓存有效性：保存时写 [SimilarityService.groupingVersion]，
/// 加载时版本对不上（分组逻辑改过）→ 缓存失效、走全量扫描。
/// 没有这层校验，一次错分组会靠增量扫描永远复用下去。
class ScanCache {
  static const _fileName = 'scan_cache.json';

  /// 保存：分组结果 + 本次扫描的全部文件清单，即盖完整章。
  /// 返回是否写成功：写失败不算盖章，调用方不得替换当前结果。
  static Future<bool> save({
    required List<DuplicateGroup> groups,
    required Map<String, Set<String>> selections,
    required String scopeKey,
    required int totalSongs,
    required List<SongFile> allSongs,
  }) async {
    try {
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      // 原子写：先写临时文件再改名。写一半被杀进程只坏临时文件，
      // 上次完整扫描的缓存（完整章）不受影响。
      final tmp = File('${dir.path}/$_fileName.tmp');
      // 大曲库序列化分片让帧 + JSON 编码移 isolate，
      // 不在扫描收尾堵 UI 线程（动画/切页掉帧）。
      final allFilesJson = <Map<String, dynamic>>[];
      for (var i = 0; i < allSongs.length; i++) {
        allFilesJson.add(allSongs[i].toJson());
        if (i % 600 == 599) await Future<void>.delayed(Duration.zero);
      }
      final payload = <String, dynamic>{
        'savedAt': DateTime.now().toIso8601String(),
        'scopeKey': scopeKey,
        // 分组逻辑版本：加载时对不上即失效（见类文档）
        'groupingVersion': SimilarityService.groupingVersion,
        'totalSongs': totalSongs,
        'groups': [for (final g in groups) g.toJson()],
        'selections': {
          for (final e in selections.entries) e.key: e.value.toList(),
        },
        // 全部文件清单：增量 diff 用。存完整 SongFile（不只是
        // path/mtime/size），这样原生扫描跳过未变文件时，Dart 层能
        // 直接用缓存里的 SongFile，不用再读一遍元数据。
        'allFiles': allFilesJson,
      };
      final encoded = await Isolate.run(() => jsonEncode(payload));
      await tmp.writeAsString(encoded);
      await tmp.rename(f.path);
      await CacheService.enforceTotalLimit();
      return true;
    } catch (e) {
      AppLog.warn('scan_cache error', e);
      return false;
    }
  }

  /// 读缓存文件原始内容（盖章事务快照，M17）；不存在返回 null。
  static Future<String?> readRaw() async {
    try {
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      if (!await f.exists()) return null;
      return await f.readAsString();
    } catch (e) {
      AppLog.warn('scan_cache readRaw error', e);
      return null;
    }
  }

  /// 回滚盖章：恢复旧缓存内容；旧内容为 null 时删缓存文件。
  /// 原子写（临时文件+改名），失败返回 false。
  /// 测试注入回滚成败；生产保持 null。
  static bool? testRestoreSucceeds;

  static Future<bool> restoreRaw(String? raw) async {
    if (testRestoreSucceeds != null) return testRestoreSucceeds!;
    try {
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      if (raw == null) {
        if (await f.exists()) await f.delete();
        return true;
      }
      final tmp = File('${dir.path}/$_fileName.tmp');
      await tmp.writeAsString(raw, flush: true);
      await tmp.rename(f.path);
      return true;
    } catch (e) {
      AppLog.warn('scan_cache restoreRaw error', e);
      return false;
    }
  }

  /// 缓存的分组版本是否与当前逻辑一致（纯函数，便于测试）。
  /// 旧缓存无 groupingVersion 字段 → null != 当前版本 → false。
  static bool isGroupingVersionCurrent(Map<String, dynamic> raw) {
    return raw['groupingVersion'] == SimilarityService.groupingVersion;
  }

  /// 加载并验完整章：scopeKey 不符 / 分组版本不符 / 解析失败 /
  /// 旧格式（allFiles 只有 path/mtime/size、无完整 SongFile）→ null，
  /// 走全局扫描。章只在完整跑完的扫描保存时盖，取消/失败的半成品
  /// 从不写缓存，所以能读到的必是某次完整扫描的结果。
  static Future<ScanCacheData?> load(String scopeKey) =>
      _load(requireScopeKey: scopeKey);

  /// 不验章加载：只供启动恢复曲库列表。改开关后章对不上，
  /// 曲库也不能变空——先用上次完整结果顶着，标记待重扫。
  static Future<ScanCacheData?> loadAny() => _load();

  static Future<ScanCacheData?> _load({String? requireScopeKey}) async {
    try {
      final dir = await CacheService.cacheDir();
      final f = File('${dir.path}/$_fileName');
      if (!await f.exists()) return null;
      final text = await f.readAsString();
      // JSON 解码移 isolate：3000 首缓存约数 MB，主线程解码堵启动帧。
      final raw = await Isolate.run(() => jsonDecode(text));
      if (raw is! Map<String, dynamic>) return null;
      if (requireScopeKey != null) {
        if (raw['scopeKey'] != requireScopeKey) return null;
        // 分组逻辑改过（或旧缓存无版本号）→ 章失效，全局重扫
        if (!isGroupingVersionCurrent(raw)) return null;
      }
      final allFilesRaw = raw['allFiles'];
      if (allFilesRaw is! List) return null; // 旧格式，无文件清单
      final allFiles = <SongFile>[];
      final seenPaths = <String>{};
      var converted = 0;
      for (final e in allFilesRaw) {
        // 对象转换分片让帧，避免一口气转 3000 首堵 UI。
        if (++converted % 600 == 0) {
          await Future<void>.delayed(Duration.zero);
        }
        if (e is! Map) return null; // 坏条目整章失效（#18）
        final m = Map<String, dynamic>.from(e);
        // 旧格式只有 path/mtime/size，没有 title 等字段 → 整体失效
        if (m['title'] is! String || m['durationMs'] is! num) return null;
        try {
          final song = SongFile.fromJson(m);
          // 语义校验+path 去重：坏条目整表失效走全局（清单
          // 是盖章依据，宁可重扫不拿脏清单当完整章）。
          if (song.path.isEmpty ||
              song.durationMs < 0 ||
              song.sizeBytes < 0 ||
              !seenPaths.add(song.path)) {
            return null;
          }
          allFiles.add(song);
        } catch (e) {
          AppLog.warn('scan_cache error', e);
          return null;
        }
      }
      // 完整性严格验章（#18）：单组损坏/组内歌曲不在清单/
      // 组键重复/勾选指向不存在组或歌曲/totalSongs 对不上/
      // savedAt 解析不了，任一成立整章失效走全局重扫，
      // 不拿残缺缓存当完整章复用，savedAt 不伪造新鲜。
      final groupsRaw = raw['groups'];
      if (groupsRaw is! List) return null;
      final groups = <DuplicateGroup>[];
      final groupKeys = <String>{};
      for (final gj in groupsRaw) {
        if (gj is! Map) return null;
        final DuplicateGroup group;
        try {
          group = DuplicateGroup.fromJson(Map<String, dynamic>.from(gj));
        } catch (e) {
          AppLog.warn('scan_cache group corrupt, stamp invalid', e);
          return null;
        }
        if (!groupKeys.add(group.key) || group.songs.length < 2) {
          return null;
        }
        if (group.songs.any((s) => !seenPaths.contains(s.path))) {
          return null;
        }
        groups.add(group);
      }
      final selections = <String, Set<String>>{};
      final selRaw = raw['selections'];
      if (selRaw != null) {
        if (selRaw is! Map) return null;
        for (final e in selRaw.entries) {
          if (e.key is! String || e.value is! List) return null;
          final key = e.key as String;
          if (!groupKeys.contains(key)) return null;
          final paths = <String>{};
          for (final v in e.value as List) {
            if (v is! String || !seenPaths.contains(v)) return null;
            paths.add(v);
          }
          selections[key] = paths;
        }
      }
      final totalSongs = raw['totalSongs'];
      if (totalSongs is! int || totalSongs != allFiles.length) {
        return null;
      }
      final savedAt = DateTime.tryParse(raw['savedAt'] as String? ?? '');
      if (savedAt == null) return null;
      if (raw['scopeKey'] is! String) return null;
      return ScanCacheData(
        groups: groups,
        selections: selections,
        totalSongs: totalSongs,
        savedAt: savedAt,
        allFiles: allFiles,
        scopeKey: raw['scopeKey'] as String,
        groupingVersion: (raw['groupingVersion'] as int?) ?? 0,
      );
    } catch (e) {
      AppLog.warn('scan_cache error', e);
      return null;
    }
  }

  /// 增量 diff：当前扫描结果 vs 缓存文件清单。
  ///
  /// - 新增：path 不在缓存里；
  /// - 变更：path 在缓存里但 dateModified 或 sizeBytes 对不上（重编码/换标签）；
  /// - 其余：未变。
  /// 返回 (新增+变更, 未变)。删除的文件（缓存有、当前无）不需要返回，
  /// 调用方用 [refreshGroups] 剔除即可。
  static ({List<SongFile> changed, List<SongFile> unchanged}) splitNewVsOld(
    List<SongFile> current,
    List<SongFile> cached,
  ) {
    final cachedByPath = {for (final c in cached) c.path: c};
    final changed = <SongFile>[];
    final unchanged = <SongFile>[];
    for (final s in current) {
      final c = cachedByPath[s.path];
      // 未变须 mtime/size 都有效且相等、元数据全等（M15）：
      // mtime=0 永久相等会误判未变；同秒换标签 size 不变时
      // 靠标题/歌手/时长等元数据兜底。任一对不上按变更重算。
      final unchangedSong =
          c != null &&
          s.dateModified > 0 &&
          c.dateModified == s.dateModified &&
          s.sizeBytes > 0 &&
          c.sizeBytes == s.sizeBytes &&
          c.title == s.title &&
          c.artist == s.artist &&
          c.album == s.album &&
          c.displayName == s.displayName &&
          c.durationMs == s.durationMs &&
          c.extension == s.extension;
      if (unchangedSong) {
        unchanged.add(s);
      } else {
        changed.add(s);
      }
    }
    return (changed: changed, unchanged: unchanged);
  }

  /// 刷新旧组：用本次扫描的新鲜 [SongFile] 替换组内对象；
  /// 剔除已删除（不在当前扫描里）与已变更（在 [changedPaths] 里，视为新文件）的歌；
  /// 组内 <2 首则整组丢弃。
  static List<DuplicateGroup> refreshGroups(
    List<DuplicateGroup> oldGroups,
    Map<String, SongFile> byPath,
    Set<String> changedPaths,
  ) {
    final result = <DuplicateGroup>[];
    for (final grp in oldGroups) {
      final fresh = <SongFile>[];
      for (final s in grp.songs) {
        if (changedPaths.contains(s.path)) continue;
        final f = byPath[s.path];
        if (f == null) continue;
        fresh.add(f);
      }
      if (fresh.length < 2) continue;
      result.add(
        DuplicateGroup(
          key: grp.key,
          songs: fresh,
          displayTitle: grp.displayTitle,
          reason: grp.reason,
          noAutoSelect: grp.noAutoSelect,
        ),
      );
    }
    return result;
  }
}

class ScanCacheData {
  final List<DuplicateGroup> groups;
  final Map<String, Set<String>> selections;
  final int totalSongs;
  final DateTime savedAt;

  /// 全部文件清单（完整 SongFile）：增量 diff 与原生跳读共用。
  final List<SongFile> allFiles;

  /// 完整章内容：保存时的扫描范围指纹与分组版本，
  /// 与 [savedAt]（完成时间）一起构成完整扫描的凭据。
  final String scopeKey;
  final int groupingVersion;
  ScanCacheData({
    required this.groups,
    required this.selections,
    required this.totalSongs,
    required this.savedAt,
    required this.allFiles,
    this.scopeKey = '',
    this.groupingVersion = 0,
  });
}
