import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/song_file.dart';
import '../app_log.dart';
import '../cache_service.dart';
import '../data_dir.dart';
import '../data_safety.dart';
import 'aggregate_search.dart';
import 'link_platform.dart';
import 'lx_runtime.dart';
import 'lx_source.dart';
import 'musicfree_runtime.dart';
import 'online_models.dart';
import 'platform_search.dart';
import 'resolve_race.dart';
import 'plugin_host.dart';
import 'plugin_store.dart';

/// 在线音源门面：界面与播放层只跟这里打交道，统一模型进出；
/// MusicFree 协议细节（方法名、参数形状、结果映射）收在
/// 这一层与运行时里。没导入音源时 [hasAnySource] 为假，
/// 全应用无在线入口（边栏据此显隐）。
///
/// 内置平台层（platform_search）只在已导入音源后提供
/// 各平台公开搜索/歌单/歌词，播放解析仍只走用户导入的
/// 落雪源 / MusicFree 插件，本体不内置任何解析源。
/// 批量导入单个文件的结果（成功带显示名，失败带原因）。
class PluginImportOutcome {
  const PluginImportOutcome({
    required this.fileName,
    this.importedName,
    this.error,
    this.replacedFromVersion,
    this.importedVersion,
    this.skipped = false,
  });
  final String fileName;
  final String? importedName;
  final String? error;

  /// 同名替换时旧/新版本号（无版本为空串），给用户
  /// 「已更新 vA → vB」反馈；非替换为 null。
  final String? replacedFromVersion;
  final String? importedVersion;

  /// 同名替换被用户取消：不算失败，旧插件原样保留。
  final bool skipped;
  bool get ok => error == null && !skipped;
  bool get replaced => replacedFromVersion != null;

  String get replacedText =>
      '已更新 ${replacedFromVersion!.isEmpty ? '旧版' : 'v$replacedFromVersion'}'
      ' → ${importedVersion == null || importedVersion!.isEmpty ? '新版' : 'v$importedVersion'}';
}

/// 同名替换被取消的内部信号，批量导入据此记为跳过。
class PluginReplaceCancelled implements Exception {
  const PluginReplaceCancelled(this.platform);
  final String platform;
}

/// 批量导入汇总文案：成功几个、失败哪几个及原因。
String summarizePluginImports(List<PluginImportOutcome> outcomes) {
  final ok = outcomes.where((e) => e.ok).toList();
  final skipped = outcomes.where((e) => e.skipped).toList();
  final bad = outcomes.where((e) => !e.ok && !e.skipped).toList();
  final buf = StringBuffer('成功导入 ${ok.length} 个');
  if (ok.isNotEmpty) {
    buf.write(
      '：${ok.map((e) => '${e.importedName ?? e.fileName}'
          '${e.replaced ? '（${e.replacedText}）' : ''}').join('、')}',
    );
  }
  if (skipped.isNotEmpty) {
    buf.write(
      '\n已跳过 ${skipped.length} 个（未替换现有插件）：'
      '${skipped.map((e) => e.importedName ?? e.fileName).join('、')}',
    );
  }
  if (bad.isNotEmpty) {
    buf.write('\n失败 ${bad.length} 个：');
    for (final e in bad) {
      buf.write('\n· ${e.fileName}：${e.error}');
    }
  }
  return buf.toString();
}

/// 解析直链优先升级 https：只改 scheme（及去掉默认 80
/// 端口），path/query 原样保留、签名不动。IP 字面量、
/// localhost、.local 与非 80 端口的 http 链接升级多半
/// 证书/端口对不上，保持原样走明文兜底。返回升级后
/// 链接与是否真的升了级（播放失败回退原链接要用）。
({String url, bool upgraded}) upgradeMediaUrl(String url) {
  final lower = url.toLowerCase();
  if (!lower.startsWith('http://')) return (url: url, upgraded: false);
  final rest = url.substring(7);
  final cut = rest.indexOf(RegExp(r'[/?#]'));
  final authority = cut < 0 ? rest : rest.substring(0, cut);
  final tail = cut < 0 ? '' : rest.substring(cut);
  final at = authority.lastIndexOf('@');
  final userinfo = at < 0 ? '' : authority.substring(0, at + 1);
  final hostPort = at < 0 ? authority : authority.substring(at + 1);
  if (hostPort.startsWith('[')) return (url: url, upgraded: false);
  final colon = hostPort.lastIndexOf(':');
  var host = hostPort;
  if (colon >= 0) {
    final port = hostPort.substring(colon + 1);
    if (!RegExp(r'^\d+$').hasMatch(port)) {
      return (url: url, upgraded: false);
    }
    if (port != '80') return (url: url, upgraded: false);
    host = hostPort.substring(0, colon);
  }
  final h = host.toLowerCase();
  if (h.isEmpty ||
      h == 'localhost' ||
      h.endsWith('.local') ||
      RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(h)) {
    return (url: url, upgraded: false);
  }
  return (url: 'https://$userinfo$host$tail', upgraded: true);
}

/// https 直链还原 http（升级链接播放失败时回退原链接）。
String downgradeMediaUrl(String url) => url.toLowerCase().startsWith('https://')
    ? 'http://${url.substring(8)}'
    : url;

/// 聚合搜索全失败判定：至少一个平台成功返回（哪怕
/// 空列表）才算「没有结果」；全部失败抛错，不拿空
/// 列表冒充无结果，也不猜失败原因。
void throwIfAggregateAllFailed(int succeeded, String message) {
  if (succeeded <= 0) throw OnlineException(message);
}

/// 循环拉完分页歌单：直到 isEnd、空页或上限。
/// 后页失败/空页冒充未完/触顶时保留已拉部分并标
/// complete=false，调用方明示只拉到一部分；
/// 第一页就失败原样抛，不拿空冒充拉完。
Future<({List<OnlineSong> items, bool complete})> collectPagedSongs(
  Future<OnlinePage<OnlineSong>> Function(int page) fetch, {
  int maxPages = 50,
  int maxItems = 5000,
}) async {
  final items = <OnlineSong>[];
  for (var page = 1; page <= maxPages; page++) {
    final OnlinePage<OnlineSong> result;
    try {
      result = await fetch(page);
    } catch (_) {
      if (items.isEmpty) rethrow;
      return (items: items, complete: false);
    }
    items.addAll(result.items);
    if (result.isEnd) return (items: items, complete: result.complete);
    if (result.items.isEmpty || items.length >= maxItems) {
      return (items: items, complete: false);
    }
  }
  return (items: items, complete: false);
}

/// 浏览缓存 TTL（#17）：10 分钟内算新鲜，过期重拉；
/// 无时间戳（旧缓存/未记录）算过期。纯函数可测。
const browseCacheTtl = Duration(minutes: 10);
bool browseCacheFresh(DateTime? cachedAt, DateTime now) =>
    cachedAt != null && now.difference(cachedAt) < browseCacheTtl;

class OnlineService {
  OnlineService._();

  static final PluginStore _store = PluginStore.instance;
  static final MusicFreeRuntimePool _pool = MusicFreeRuntimePool();
  static final LxRuntimePool _lxPool = LxRuntimePool(
    onUpdateAlert: recordUpdateAlert,
  );

  static ValueNotifier<List<OnlineSourceMeta>> get sourcesNotifier =>
      _store.sources;
  static List<OnlineSourceMeta> get sources => _store.sources.value;
  static List<OnlineSourceMeta> get enabledSources => _store.enabled;

  /// 已启用的曲库型插件（MusicFree）：推荐/排行榜认这类，
  /// 搜索另有内置平台来源可选。
  static List<OnlineSourceMeta> get enabledLibrarySources =>
      librarySourcesOf(sources);

  /// 已启用的落雪源：只负责播放解析，优先于曲库插件自身解析。
  static List<OnlineSourceMeta> get enabledLxSources => lxSourcesOf(sources);

  /// 插件存储问题提示（索引损坏/文件丢失/保存失败），
  /// 管理页监听显示，与真空状态区分。
  static ValueNotifier<String?> get storeLoadIssue => _store.loadIssue;
  static ValueNotifier<String?> get storeSaveIssue => _store.saveIssue;

  static bool get hasAnySource => _store.hasAny;
  static bool get hasLibrarySource => enabledLibrarySources.isNotEmpty;

  /// 已解析播放 URL 缓存有效期：插件给的直链多有时效，
  /// 超过就重新解析，不拿过期链接喂引擎。
  static const mediaUrlTtl = Duration(minutes: 20);

  /// 解析源健康分：每源每平台最近成功/耗时，竞速排序用。
  static final ResolveHealthBook _health = ResolveHealthBook();
  static const _healthKey = 'online_resolve_health_v1';

  /// 健康记录版本号：每次记录成败 +1，管理页监听刷新
  /// 行状态，不用整表重建。
  static final ValueNotifier<int> healthRevision = ValueNotifier(0);

  /// 脚本更新提示（源 id → 更新说明文本）：管理页标记
  /// 「有更新」并可查看文本，不自动打开/下载。
  static final ValueNotifier<Map<String, String>> updateAlerts = ValueNotifier(
    const {},
  );

  static void recordUpdateAlert(String sourceId, String log) {
    final text = log.trim();
    if (text.isEmpty) return;
    final clipped = text.length > 2000 ? text.substring(0, 2000) : text;
    if (updateAlerts.value[sourceId] == clipped) return;
    updateAlerts.value = {...updateAlerts.value, sourceId: clipped};
  }

  static String? updateAlertOf(String sourceId) => updateAlerts.value[sourceId];

  /// 某源健康汇总（成功率/最近成败/失败原因），管理页展示。
  static SourceHealthSummary healthSummaryOf(String sourceId) =>
      _health.summaryOf(sourceId);

  static void _recordHealth(void Function() record) {
    record();
    healthRevision.value++;
    _saveHealth();
  }

  /// 退出时所在页面（重启恢复口径）：上次停在在线页
  /// 重启直接恢复在线页，停在本地恢复本地；平台/标签
  /// 一并恢复。main 启动已 await 本 load（只读本地
  /// prefs 与插件索引，不等在线直链/插件加载），
  /// 首帧即可定页面，不闪不卡。音源删光时调用方
  /// 不恢复在线（回曲库）。
  static bool restoreOnlinePage = false;
  static int restoreBrowseTab = 0;
  static String restoreBrowsePlatform = 'wy';

  static Future<void> load() async {
    try {
      _quality = await loadQuality();
      _downloadQuality = await loadDownloadQuality();
      final prefs = await SharedPreferences.getInstance();
      _health.decode(prefs.getString(_healthKey));
      restoreOnlinePage = prefs.getBool('last_page_online') ?? false;
      restoreBrowseTab = (prefs.getInt('online_browse_tab') ?? 0).clamp(0, 4);
      restoreBrowsePlatform = validBrowsePlatform(
        prefs.getString('online_browse_platform'),
      );
    } catch (_) {}
    await _store.load();
    // 健康簿与现存源对账，清掉已删源的孤儿记录。
    _health.pruneTo({for (final m in sources) m.id});
  }

  static Future<bool> saveLastPageOnline(bool online) async {
    final prev = restoreOnlinePage;
    restoreOnlinePage = online;
    final prefs = await SharedPreferences.getInstance();
    final ok = await prefs.setBool('last_page_online', online);
    if (!ok) {
      restoreOnlinePage = prev;
      AppLog.warn('online prefs write failed last_page_online');
    }
    return ok;
  }

  static Future<bool> saveBrowseTab(int tab) async {
    final prev = restoreBrowseTab;
    restoreBrowseTab = tab.clamp(0, 4);
    final prefs = await SharedPreferences.getInstance();
    final ok = await prefs.setInt('online_browse_tab', restoreBrowseTab);
    if (!ok) {
      restoreBrowseTab = prev;
      AppLog.warn('online prefs write failed online_browse_tab');
    }
    return ok;
  }

  static void _saveHealth() {
    SharedPreferences.getInstance()
        .then((prefs) => prefs.setString(_healthKey, _health.encode()))
        .then((ok) {
          if (!ok) AppLog.warn('online prefs write failed health');
        })
        .catchError((_) {});
  }

  /// 预热已启用落雪源运行时（进在线页/导入后调用）：
  /// 脚本加载与令牌预取后台完成，点播解析不用冷等。
  static void prewarmLx() {
    for (final meta in enabledLxSources) {
      _lxPool
          .obtain(meta, () => _store.readCode(meta.id))
          .then((runtime) => runtime.prewarm())
          .catchError((_) {});
    }
  }

  /// 导入音源插件文件：自动识别 MusicFree / 落雪源，
  /// 探针验证后落盘进索引。失败抛 [OnlineException]，
  /// 不留半成品。本体不内置、不推荐任何具体音源。
  static Future<({OnlineSourceMeta saved, OnlineSourceMeta? replaced})>
  importPluginFile(
    String path, {
    Future<bool> Function(OnlineSourceMeta existing, OnlineSourceMeta incoming)?
    confirmReplace,
  }) async {
    final file = File(path);
    if (!await file.exists()) {
      throw const OnlineException('插件文件不存在');
    }
    final code = await file.readAsString();
    if (code.trim().isEmpty) throw const OnlineException('插件文件是空的');
    if (code.length > 8 * 1024 * 1024) {
      throw const OnlineException('插件文件过大，不像音源插件');
    }
    final kind = detectSourceKind(code);
    if (kind == null) {
      throw const OnlineException('无法识别的音源插件：既不是 MusicFree 插件，也不是落雪源脚本');
    }
    final id = 'src_${DateTime.now().microsecondsSinceEpoch}';
    String? probeUpdateLog;
    final OnlineSourceMeta meta;
    if (kind == SourceKind.lx) {
      final header = parseLxHeader(code);
      // 缺 @name 不拒绝：用文件名兜底显示名。
      final lxName = lxNameOrFallback(header.name, path);
      final probeInfo = LxScriptInfo(
        name: lxName,
        description: header.description,
        version: header.version,
        author: header.author,
        homepage: header.homepage,
      );
      final inited = await LxRuntime.probe(code, probeInfo);
      probeUpdateLog = inited['_updateAlertLog'] as String?;
      final lxSources = filterLxInitedSources(inited);
      if (lxSources.isEmpty) {
        throw const OnlineException(
          '落雪源没有声明可用的平台（需要 kw/kg/tx/wy/mg/local 之一的 musicUrl）',
        );
      }
      meta = OnlineSourceMeta.fromLx(
        id: id,
        fileName: '$id.js',
        name: lxName,
        version: header.version,
        author: header.author,
        description: header.description,
        homepage: header.homepage,
        lxSources: lxSources,
      );
    } else {
      final probe = await MusicFreeRuntime.probe(code);
      meta = OnlineSourceMeta.fromProbe(
        id: id,
        fileName: '$id.js',
        probe: probe,
      );
    }
    // 同名替换先确认：探针已拿到新插件身份、尚未落盘，
    // 取消则旧插件原样保留、不留半成品。
    var replaceConfirmed = false;
    if (confirmReplace != null) {
      OnlineSourceMeta? existing;
      for (final m in sources) {
        if (m.kind == meta.kind && m.platform == meta.platform) {
          existing = m;
        }
      }
      if (existing != null) {
        if (!await confirmReplace(existing, meta)) {
          throw PluginReplaceCancelled(existing.platform);
        }
        replaceConfirmed = true;
      }
    }
    final result = await _store.save(
      meta,
      code,
      inheritFromReplaced: replaceConfirmed,
    );
    final saved = result.saved;
    _pool.invalidate(saved.id);
    _lxPool.invalidate(saved.id);
    if (result.replaced != null) {
      // 同名替换：旧源健康记录与更新提示清掉，不留孤儿。
      _recordHealth(() => _health.removeSource(result.replaced!.id));
      if (updateAlerts.value.containsKey(result.replaced!.id)) {
        updateAlerts.value = {...updateAlerts.value}
          ..remove(result.replaced!.id);
      }
      _pool.invalidate(result.replaced!.id);
      _lxPool.invalidate(result.replaced!.id);
    }
    if (probeUpdateLog != null) {
      recordUpdateAlert(saved.id, probeUpdateLog);
    }
    AppLog.info(
      'online source imported kind=${saved.kind.name} '
      'platform=${saved.platform} caps=${saved.capabilities.length}'
      '${saved.isLx ? ' lxPlatforms=${saved.lxSources.keys.join(',')}' : ''}',
    );
    return result;
  }

  /// 批量导入：逐个识别/校验/导入，单个失败不影响其余；
  /// 同名替换口径与单个导入一致（store.save 内处理）。
  static Future<List<PluginImportOutcome>> importPluginFiles(
    List<String> paths, {
    Future<bool> Function(OnlineSourceMeta existing, OnlineSourceMeta incoming)?
    confirmReplace,
    void Function(int index, int total, String fileName)? onProgress,
  }) async {
    final outcomes = <PluginImportOutcome>[];
    for (var i = 0; i < paths.length; i++) {
      final path = paths[i];
      final fileName = path.split('/').last;
      onProgress?.call(i, paths.length, fileName);
      try {
        final result = await importPluginFile(
          path,
          confirmReplace: confirmReplace,
        );
        outcomes.add(
          PluginImportOutcome(
            fileName: fileName,
            importedName: result.saved.platform,
            replacedFromVersion: result.replaced?.version,
            importedVersion: result.saved.version,
          ),
        );
      } on PluginReplaceCancelled catch (e) {
        outcomes.add(
          PluginImportOutcome(
            fileName: fileName,
            importedName: e.platform,
            skipped: true,
          ),
        );
      } catch (e) {
        outcomes.add(
          PluginImportOutcome(
            fileName: fileName,
            error: e is OnlineException ? e.message : '导入失败',
          ),
        );
      }
    }
    AppLog.event(
      'online',
      'import_batch',
      fields: {
        'total': outcomes.length,
        'ok': outcomes.where((e) => e.ok).length,
        'failed': outcomes.where((e) => !e.ok).length,
      },
    );
    return outcomes;
  }

  /// 返回是否保存成功，界面据此提示；失败已回滚，
  /// 运行时不跟着假状态走。
  static Future<bool> setEnabled(String id, bool enabled) async {
    final ok = await _store.setEnabled(id, enabled);
    if (ok && !enabled) {
      _pool.invalidate(id);
      _lxPool.invalidate(id);
    }
    return ok;
  }

  /// 用户拖动调整手动顺序后的短期优先窗口：窗口内手动
  /// 顺序压过小幅健康差立刻生效，窗口后排序回到健康分
  /// 主导、手动只兜底。窗口只记内存不落盘，重启即回
  /// 健康主导；手动顺序本身落盘保持不变。
  static const manualPriorityWindow = Duration(minutes: 30);
  static DateTime? _manualPriorityUntil;

  /// 当前手动名次步长：短期窗口内大步长，其余兜底小步长。
  static double get _manualStep {
    final until = _manualPriorityUntil;
    if (until != null && DateTime.now().isBefore(until)) {
      return ResolveHealthBook.manualStepBoosted;
    }
    return ResolveHealthBook.manualStepFallback;
  }

  /// 拖动调整音源手动顺序：落盘保持，下次解析即时按
  /// 新顺序，并开启短期优先窗口。
  static Future<bool> reorderSource(int oldIndex, int newIndex) async {
    final ok = await _store.reorder(oldIndex, newIndex);
    if (ok) {
      _manualPriorityUntil = DateTime.now().add(manualPriorityWindow);
    }
    return ok;
  }

  static Future<bool> deleteSource(String id) async {
    final ok = await _store.delete(id);
    if (!ok) return false;
    _pool.invalidate(id);
    _lxPool.invalidate(id);
    // 健康记录与更新提示一并清，不留孤儿键。
    _recordHealth(() => _health.removeSource(id));
    if (updateAlerts.value.containsKey(id)) {
      updateAlerts.value = {...updateAlerts.value}..remove(id);
    }
    return true;
  }

  static Future<bool> setUserVariableValues(
    String id,
    Map<String, String> values,
  ) async {
    final ok = await _store.setUserVariableValues(id, values);
    if (ok) {
      _pool.invalidate(id);
      _lxPool.invalidate(id);
    }
    return ok;
  }

  static OnlineSourceMeta _metaOf(String sourceId) {
    final meta = _store.byId(sourceId);
    if (meta == null) throw const OnlineException('音源已被移除');
    if (!meta.enabled) throw OnlineException('音源「${meta.platform}」已停用');
    return meta;
  }

  static Future<Object?> _call(
    String sourceId,
    String method,
    List<Object?> args,
  ) async {
    final meta = _metaOf(sourceId);
    if (meta.isLx) {
      throw OnlineException('落雪源「${meta.platform}」只负责播放解析，没有曲库功能');
    }
    // 曲库调用统一记健康（加载失败/调用失败都算），
    // 与落雪竞速记录同一本簿，管理页状态才完整。
    final watch = Stopwatch()..start();
    try {
      final runtime = await _pool.obtain(meta, () => _store.readCode(meta.id));
      final result = await runtime.call(method, args);
      _recordHealth(() => _health.recordOk(meta.id, 'library', watch.elapsed));
      return result;
    } catch (e) {
      _recordHealth(
        () => _health.recordFail(
          meta.id,
          'library',
          cleanPluginErrorForDisplay(e is OnlineException ? e.message : '$e'),
        ),
      );
      rethrow;
    }
  }

  static List<Map<String, dynamic>> _mapList(Object? raw) => [
    if (raw is List)
      for (final e in raw.take(2000))
        if (e is Map) Map<String, dynamic>.from(e),
  ];

  static List<OnlineSong> _songs(Object? raw, OnlineSourceMeta meta) => [
    for (final m in _mapList(raw))
      ?OnlineSong.fromRaw(m, sourceId: meta.id, sourceName: meta.platform),
  ];

  static List<OnlinePlaylist> _playlists(
    Object? raw,
    OnlineSourceMeta meta,
  ) => [
    for (final m in _mapList(raw))
      ?OnlinePlaylist.fromRaw(m, sourceId: meta.id, sourceName: meta.platform),
  ];

  /// 搜索歌曲（type 固定 music；歌单搜索走 [searchSheets]）。
  static Future<OnlinePage<OnlineSong>> searchSongs(
    String sourceId,
    String query, {
    int page = 1,
  }) async {
    final meta = _metaOf(sourceId);
    final raw = await _call(sourceId, 'search', [query, page, 'music']);
    if (raw is! Map) return const OnlinePage(items: [], isEnd: true);
    return OnlinePage(
      items: _songs(raw['data'], meta),
      isEnd: raw['isEnd'] == true,
    );
  }

  static Future<OnlinePage<OnlinePlaylist>> searchSheets(
    String sourceId,
    String query, {
    int page = 1,
  }) async {
    final meta = _metaOf(sourceId);
    final raw = await _call(sourceId, 'search', [query, page, 'sheet']);
    if (raw is! Map) return const OnlinePage(items: [], isEnd: true);
    return OnlinePage(
      items: _playlists(raw['data'], meta),
      isEnd: raw['isEnd'] == true,
    );
  }

  /// 内置平台歌曲搜索（wy/tx/kw/kg/mg 公开接口）。
  /// 只找歌不解析：点播仍走落雪源/MusicFree 解析。
  static Future<OnlinePage<OnlineSong>> searchPlatform(
    String platform,
    String query, {
    int page = 1,
  }) => searchPlatformSongs(platform, query, page: page);

  /// 浏览平台选择保持：落盘记住上次平台，
  /// 切标签、退出、重启都恢复；非法值回退默认。
  static String validBrowsePlatform(String? v) =>
      builtinPlatformKeys.contains(v) ? v! : 'kw';

  static Future<String> loadBrowsePlatform() async {
    final prefs = await SharedPreferences.getInstance();
    return validBrowsePlatform(prefs.getString('online_browse_platform'));
  }

  static Future<bool> saveBrowsePlatform(String platform) async {
    final prev = restoreBrowsePlatform;
    restoreBrowsePlatform = validBrowsePlatform(platform);
    final prefs = await SharedPreferences.getInstance();
    final ok = await prefs.setString(
      'online_browse_platform',
      restoreBrowsePlatform,
    );
    if (!ok) {
      restoreBrowsePlatform = prev;
      AppLog.warn('online prefs write failed online_browse_platform');
    }
    return ok;
  }

  /// 默认音质（落盘保持）：128k/320k/flac，解析失败降档。
  static String validQuality(String? v) =>
      const ['128k', '320k', 'flac'].contains(v) ? v! : '320k';

  static Future<String> loadQuality() async {
    final prefs = await SharedPreferences.getInstance();
    return validQuality(prefs.getString('online_quality'));
  }

  static Future<bool> saveQuality(String quality) async {
    final prev = _quality;
    _quality = validQuality(quality);
    final prefs = await SharedPreferences.getInstance();
    final ok = await prefs.setString('online_quality', _quality);
    if (!ok) {
      _quality = prev;
      AppLog.warn('online prefs write failed online_quality');
    }
    return ok;
  }

  static String _quality = '320k';

  /// 下载音质（与播放默认音质分开，落盘保持）：
  /// 下载解析按此档，失败自动降档。
  static Future<String> loadDownloadQuality() async {
    final prefs = await SharedPreferences.getInstance();
    return validQuality(prefs.getString('online_download_quality'));
  }

  static Future<bool> saveDownloadQuality(String quality) async {
    final prev = _downloadQuality;
    _downloadQuality = validQuality(quality);
    final prefs = await SharedPreferences.getInstance();
    final ok = await prefs.setString(
      'online_download_quality',
      _downloadQuality,
    );
    if (!ok) {
      _downloadQuality = prev;
      AppLog.warn('online prefs write failed online_download_quality');
    }
    return ok;
  }

  static String _downloadQuality = '320k';

  /// 曲库插件音质档位顺序：按偏好从高到低降档尝试。
  static List<String> pluginQualityOrder(String preferred) =>
      switch (validQuality(preferred)) {
        'flac' => const ['super', 'high', 'standard', 'low'],
        '128k' => const ['low', 'standard'],
        _ => const ['high', 'standard', 'low'],
      };

  /// 聚合搜索：五平台并行查、交错合并、去重，
  /// 单平台失败不拖垮整次搜索；至少一平台成功返回
  /// 空才算没有结果，五平台全失败才报错。
  static Future<List<AggregatedSong>> searchAggregated(String query) async =>
      (await searchAggregatedResult(query)).items;

  /// 聚合搜索带部分失败信息（#13）：部分平台失败时
  /// failedPlatforms 非空，界面明示，不把部分失败吞成
  /// 「没有找到」；全失败仍抛错。
  static Future<({List<AggregatedSong> items, List<String> failedPlatforms})>
  searchAggregatedResult(String query) async {
    var succeeded = 0;
    final failed = <String>[];
    final results = await Future.wait([
      for (final platform in builtinPlatformKeys)
        searchPlatform(platform, query)
            .then((page) {
              succeeded++;
              return page.items;
            })
            .catchError((_) {
              failed.add(builtinPlatformLabel(platform));
              return <OnlineSong>[];
            }),
    ]);
    throwIfAggregateAllFailed(succeeded, '歌曲搜索没完成，请稍后再试');
    return (
      items: aggregateSongs(interleaveSongs(results)),
      failedPlatforms: failed,
    );
  }

  /// 浏览（分平台）：热门/推荐/歌手/排行走内置平台接口；
  /// 曲库插件的推荐/排行榜仍走 recommendSheets/topLists。
  static Future<List<OnlineSong>> browseHotSongs(String platform) =>
      browseHotSongsOf(platform);
  static Future<List<OnlineSong>> browseRankSongs(
    String platform, {
    required bool hot,
  }) => browseRankSongsOf(platform, hot: hot);

  /// 热榜+新歌榜成对取，单榜失败只降级该榜。
  static Future<(List<OnlineSong>, List<OnlineSong>)> browseRankPair(
    String platform,
  ) => rankPairOrDegrade(platform);
  static Future<List<OnlinePlaylist>> browseRecommendPlaylists(
    String platform,
  ) => browseRecommendPlaylistsOf(platform);
  static Future<List<OnlineArtist>> browseHotArtists(String platform) =>
      browseHotArtistsOf(platform);
  static Future<List<OnlineSong>> browseArtistSongs(OnlineArtist artist) =>
      browseArtistSongsOf(artist);

  /// 聚合歌单/歌手搜索：只有网易/酷狗有公开接口，
  /// 两平台并行，单平台失败跳过；至少一平台成功
  /// 返回空才算没有结果，两平台全失败抛错，不把
  /// 失败吞成空列表冒充无结果。
  static Future<List<OnlinePlaylist>> searchAggregatedPlaylists(
    String query,
  ) async => (await searchAggregatedPlaylistsResult(query)).items;

  static Future<({List<OnlinePlaylist> items, List<String> failedPlatforms})>
  searchAggregatedPlaylistsResult(String query) async {
    var succeeded = 0;
    final failed = <String>[];
    final results = await Future.wait([
      for (final platform in const ['wy', 'kg'])
        searchPlatformPlaylists(platform, query)
            .then((items) {
              succeeded++;
              return items;
            })
            .catchError((_) {
              failed.add(builtinPlatformLabel(platform));
              return <OnlinePlaylist>[];
            }),
    ]);
    throwIfAggregateAllFailed(succeeded, '歌单搜索没完成，请稍后再试');
    return (items: [for (final r in results) ...r], failedPlatforms: failed);
  }

  static Future<List<OnlineArtist>> searchAggregatedArtists(
    String query,
  ) async => (await searchAggregatedArtistsResult(query)).items;

  static Future<({List<OnlineArtist> items, List<String> failedPlatforms})>
  searchAggregatedArtistsResult(String query) async {
    var succeeded = 0;
    final failed = <String>[];
    final results = await Future.wait([
      for (final platform in const ['wy', 'kg'])
        searchPlatformArtists(platform, query)
            .then((items) {
              succeeded++;
              return items;
            })
            .catchError((_) {
              failed.add(builtinPlatformLabel(platform));
              return <OnlineArtist>[];
            }),
    ]);
    throwIfAggregateAllFailed(succeeded, '歌手搜索没完成，请稍后再试');
    final seen = <String>{};
    return (
      items: [
        for (final r in results)
          for (final a in r)
            if (seen.add(a.name)) a,
      ],
      failedPlatforms: failed,
    );
  }

  /// 某平台当前有没有可用的播放解析源（已启用落雪源
  /// 声明了该平台）。没有时界面明示能搜不能播。
  static bool hasResolverForPlatform(String platform) =>
      enabledLxSources.any((s) => s.lxSources.containsKey(platform));

  /// 无可用解析源时分清原因：支持该平台的源已停用 /
  /// 已启用源都不支持该平台 / 还没导入落雪源。
  static String noResolverMessage(String platform) {
    final label = builtinPlatformLabel(platform);
    final lxAll = sources.where((s) => s.isLx).toList();
    if (lxAll.any((s) => !s.enabled && s.lxSources.containsKey(platform))) {
      return '支持$label的解析源已停用，去音源页启用后才能播放，当前只能搜索';
    }
    if (lxAll.any((s) => s.enabled)) {
      return '已启用的解析源都不支持$label，$label歌曲当前只能搜索；'
          '导入支持$label的落雪源后才能播放';
    }
    if (lxAll.isNotEmpty) {
      return '落雪源都已停用，去音源页启用支持$label的源后才能播放，当前只能搜索';
    }
    return '没有可用的播放解析源：$label歌曲需要导入支持$label的'
        '落雪源才能播放，当前只能搜索';
  }

  /// 推荐歌单（无标签取默认推荐；插件没实现返回空页）。
  static Future<OnlinePage<OnlinePlaylist>> recommendSheets(
    String sourceId, {
    int page = 1,
  }) async {
    final meta = _metaOf(sourceId);
    if (!meta.has(SourceCapability.recommendSheets)) {
      return const OnlinePage(items: [], isEnd: true);
    }
    Object? tag;
    try {
      final tags = await _call(sourceId, 'getRecommendSheetTags', []);
      if (tags is Map) {
        final pinned = tags['pinned'];
        final data = tags['data'];
        if (pinned is List && pinned.isNotEmpty) {
          tag = pinned.first;
        } else if (data is List && data.isNotEmpty) {
          final first = data.first;
          // 标签可能是分组 {title, data:[tag...]} 或直接 tag。
          if (first is Map &&
              first['data'] is List &&
              (first['data'] as List).isNotEmpty) {
            tag = (first['data'] as List).first;
          } else {
            tag = first;
          }
        }
      }
    } catch (_) {
      tag = null;
    }
    final raw = await _call(sourceId, 'getRecommendSheetsByTag', [tag, page]);
    if (raw is! Map) return const OnlinePage(items: [], isEnd: true);
    return OnlinePage(
      items: _playlists(raw['data'], meta),
      isEnd: raw['isEnd'] == true,
    );
  }

  /// 排行榜分组列表；插件没实现返回空。
  static Future<List<OnlineTopListGroup>> topLists(String sourceId) async {
    final meta = _metaOf(sourceId);
    if (!meta.has(SourceCapability.topLists)) return const [];
    final raw = await _call(sourceId, 'getTopLists', []);
    final groups = <OnlineTopListGroup>[];
    for (final group in _mapList(raw)) {
      final lists = _playlists(group['data'], meta);
      if (lists.isEmpty) continue;
      groups.add(
        OnlineTopListGroup(
          title: group['title'] is String ? group['title'] as String : '',
          lists: lists,
        ),
      );
    }
    return groups;
  }

  /// 歌单详情歌曲（推荐/搜索歌单下钻）。
  static Future<OnlinePage<OnlineSong>> sheetSongs(
    OnlinePlaylist sheet, {
    int page = 1,
  }) async {
    final builtin = builtinPlatformOf(sheet.sourceId);
    if (builtin != null) {
      final result = await platformPlaylistSongs(builtin, sheet.onlineId);
      return OnlinePage(
        items: result.items,
        isEnd: true,
        complete: result.complete,
      );
    }
    final meta = _metaOf(sheet.sourceId);
    final raw = await _call(sheet.sourceId, 'getMusicSheetInfo', [
      sheet.raw,
      page,
    ]);
    if (raw is! Map) {
      return const OnlinePage(items: [], isEnd: true, complete: false);
    }
    return OnlinePage(
      items: _songs(raw['musicList'], meta),
      isEnd: raw['isEnd'] == true,
      complete: raw['isEnd'] == true,
    );
  }

  /// 加入/同步用：循环拉完所有页，不只取第一页就
  /// 报完成。后页失败保留已拉部分并标不完整。
  static Future<({List<OnlineSong> items, bool complete})> sheetSongsAll(
    OnlinePlaylist sheet,
  ) => collectPagedSongs((page) => sheetSongs(sheet, page: page));

  /// 排行榜详情歌曲。
  static Future<OnlinePage<OnlineSong>> topListSongs(
    OnlinePlaylist topList, {
    int page = 1,
  }) async {
    final builtin = builtinPlatformOf(topList.sourceId);
    if (builtin != null) {
      final result = await platformPlaylistSongs(builtin, topList.onlineId);
      return OnlinePage(
        items: result.items,
        isEnd: true,
        complete: result.complete,
      );
    }
    final meta = _metaOf(topList.sourceId);
    final raw = await _call(topList.sourceId, 'getTopListDetail', [
      topList.raw,
      page,
    ]);
    if (raw is! Map) {
      return const OnlinePage(items: [], isEnd: true, complete: false);
    }
    return OnlinePage(
      items: _songs(raw['musicList'], meta),
      isEnd: raw['isEnd'] == true,
      complete: raw['isEnd'] == true,
    );
  }

  /// 解析播放直链：命中未过期缓存直接用，否则调插件
  /// getMediaSource 并回写缓存到歌曲对象（落盘随播放状态）。
  /// 音源被删/停用/解析失败抛 [OnlineException]，
  /// 播放层据此跳过该曲不崩。
  /// 解析入口：主来源失败时换聚合的其它平台来源兜底。
  /// [excludeUrls] 是播放失败已判死的直链集合：竞速候选
  /// 再返回同一链接视为该路失败，自动换下一个来源。
  static Future<({String url, Map<String, String>? headers, bool upgraded})>
  resolveMedia(
    SongFile song, {
    bool force = false,
    Set<String> excludeUrls = const {},
    String? quality,
  }) async {
    final online = OnlineSong.fromSongFile(song);
    final alternatives = online == null
        ? const <OnlineSong>[]
        : alternativesOf(online);
    if (alternatives.isEmpty) {
      return _resolveMediaOne(
        song,
        force: force,
        excludeUrls: excludeUrls,
        quality: quality,
      );
    }
    // 聚合多平台来源竞速：主来源先发，2 秒未返回并行发
    // 下一个平台来源，谁先成功用谁；主来源明确失败立刻
    // 发下一个。胜出结果才写回歌曲缓存，落败路不写。
    final files = [song, for (final alt in alternatives) alt.toSongFile()];
    final labels = [
      song.sourceName ?? '主来源',
      for (final alt in alternatives) alt.sourceName,
    ];
    try {
      final win = await hedgedRace(
        [
          for (final file in files)
            () => _resolveMediaOne(
              file,
              force: force,
              writeCache: false,
              excludeUrls: excludeUrls,
              quality: quality,
            ),
        ],
        onEvent: (e) => AppLog.event(
          'online',
          'resolve_race_platform',
          fields: {
            'kind': e.kind,
            'source': labels[e.index],
            'elapsedMs': e.elapsed.inMilliseconds,
            'candidates': files.length,
          },
          warn: e.kind == 'fail' || e.kind == 'soft_timeout',
        ),
      );
      song.onlineUrl = win.value.url;
      song.onlineHeaders = win.value.headers;
      song.onlineUrlAtMs = DateTime.now().millisecondsSinceEpoch;
      song.onlineUrlUpgraded = win.value.upgraded;
      return win.value;
    } on RaceAllFailed catch (e) {
      final last = e.lastError;
      if (last is OnlineException) throw last;
      // 插件原话不上屏（#34）：只给中性短句，原话进日志脱敏。
      if (last != null) AppLog.warn('online resolve race failed', last);
      throw const OnlineException('没能解析播放地址，请稍后再试');
    }
  }

  static Future<({String url, Map<String, String>? headers, bool upgraded})>
  _resolveMediaOne(
    SongFile song, {
    bool force = false,
    bool writeCache = true,
    Set<String> excludeUrls = const {},
    String? quality,
  }) async {
    if (!song.isOnline) throw const OnlineException('不是在线歌曲');
    final cachedAt = song.onlineUrlAtMs;
    if (!force &&
        PluginHost.validateDirectUrl(song.onlineUrl) != null &&
        !excludeUrls.contains(song.onlineUrl) &&
        DateTime.now().millisecondsSinceEpoch - cachedAt <
            mediaUrlTtl.inMilliseconds) {
      // 旧缓存可能是升级前的 http 直链，命中时也升 https，
      // 不让明文链接再进播放器（失败回退靠 upgraded 标记）。
      final up = upgradeMediaUrl(song.onlineUrl!);
      if (up.upgraded) {
        song.onlineUrl = up.url;
        song.onlineUrlUpgraded = true;
      }
      await PluginHost.precheckDirectHost(Uri.parse(song.onlineUrl!));
      PluginHost.logDirectUrl('media-cache', song.onlineUrl!);
      return (
        url: song.onlineUrl!,
        headers: song.onlineHeaders,
        upgraded: song.onlineUrlUpgraded,
      );
    }
    final online = OnlineSong.fromSongFile(song);
    if (online == null) throw const OnlineException('在线歌曲数据不完整');
    // 落雪源优先解析：按歌曲来源平台推断 lx 平台 key，
    // 逐个试已启用且声明了该平台的落雪源；全失败再回退
    // 曲库插件自身 getMediaSource。日志记解析走了哪条路，
    // 不记 URL 本身。
    final lx = await _resolveViaLx(
      song,
      online,
      excludeUrls: excludeUrls,
      quality: quality,
      // 内置平台歌的平台是确定的，不靠名字推断，
      // 推断落空会让同平台源竞速整段跳过还报误导文案。
      platformOverride: builtinPlatformOf(song.sourceId),
    );
    final lxUrl = lx.url;
    if (lxUrl != null) {
      await PluginHost.precheckDirectHost(Uri.parse(lxUrl));
      if (writeCache) {
        song.onlineUrl = lxUrl;
        song.onlineHeaders = null;
        song.onlineUrlAtMs = DateTime.now().millisecondsSinceEpoch;
        song.onlineUrlUpgraded = lx.upgraded;
      }
      return (url: lxUrl, headers: null, upgraded: lx.upgraded);
    }
    // 内置平台搜来的歌没有曲库插件可回退：播放只走
    // 落雪解析，没解析源/解析失败都明确提示，不假装能播。
    final builtinPlatform = builtinPlatformOf(song.sourceId);
    if (builtinPlatform != null) {
      final label = builtinPlatformLabel(builtinPlatform);
      if (!hasResolverForPlatform(builtinPlatform)) {
        throw OnlineException(noResolverMessage(builtinPlatform));
      }
      final detail = lx.error;
      final kind = classifyResolveError(detail);
      // 报错只留短句：原始原因进日志与健康记录，
      // 不拼进提示里刷屏。
      final tried = lx.candidates > 0 ? '已试 ${lx.candidates} 个音源，' : '';
      throw OnlineException(switch (kind) {
        ResolveFailKind.restricted => '$tried该歌曲受平台限制，暂无法播放',
        ResolveFailKind.timeout => '$tried解析超时，请稍后再试',
        ResolveFailKind.backend => '$tried音源暂时不可用，请稍后再试',
        ResolveFailKind.unknown => '$tried没能解析这首$label歌曲，请稍后再试',
      });
    }
    Map? raw;
    Object? lastError;
    var sawInvalidUrl = false;
    for (final q in pluginQualityOrder(quality ?? _quality)) {
      try {
        final r = await _call(song.sourceId!, 'getMediaSource', [
          online.raw,
          q,
        ]);
        if (r is Map &&
            PluginHost.validateDirectUrl(
                  r['url'] is String ? r['url'] as String : null,
                ) !=
                null) {
          raw = r;
          break;
        }
        // 返回了但地址不可用（空/私网/格式不对）也算
        // 本档失败，记下来与抛错区分，全档失败时如实报。
        sawInvalidUrl = true;
      } catch (e) {
        // 本档失败降下一档，全档失败才报错；保留最后
        // 错误，不吞成一句「没有返回播放地址」。
        lastError = e;
      }
    }
    if (raw == null) {
      final name = song.sourceName ?? '';
      if (lastError == null) {
        throw OnlineException(
          sawInvalidUrl ? '音源「$name」返回的播放地址不可用' : '音源「$name」没有返回播放地址',
        );
      }
      final detail = lastError is OnlineException
          ? lastError.message
          : '$lastError';
      AppLog.warn(
        'online resolve library failed source=$name '
        'kind=${classifyResolveError(detail).name}',
      );
      // 与落雪解析同一分类口径：限制/超时/后端分开提示；
      // 插件原话不上屏（#34），只记日志（写入层脱敏）。
      AppLog.warn('online resolve raw error source=$name', detail);
      throw OnlineException(switch (classifyResolveError(detail)) {
        ResolveFailKind.restricted => '该歌曲受平台限制，暂无法播放',
        ResolveFailKind.timeout => '解析超时，网络或音源后端较慢，请稍后再试',
        ResolveFailKind.backend => '音源后端暂时不可用，请稍后再试',
        ResolveFailKind.unknown => '音源「$name」解析失败，请稍后再试',
      });
    }
    final rawUrl = raw['url'] as String;
    final up = upgradeMediaUrl(rawUrl);
    final url = up.url;
    if (excludeUrls.contains(url) || excludeUrls.contains(rawUrl)) {
      throw const OnlineException('播放地址不可用');
    }
    Map<String, String>? headers;
    if (raw['headers'] is Map) {
      headers = {
        for (final e in (raw['headers'] as Map).entries)
          if (e.value != null) '${e.key}': '${e.value}',
      };
      if (headers.isEmpty) headers = null;
    }
    await PluginHost.precheckDirectHost(Uri.parse(url));
    AppLog.info('online resolve via musicfree source=${song.sourceName ?? ''}');
    PluginHost.logDirectUrl('media', url);
    if (writeCache) {
      song.onlineUrl = url;
      song.onlineHeaders = headers;
      song.onlineUrlAtMs = DateTime.now().millisecondsSinceEpoch;
      song.onlineUrlUpgraded = up.upgraded;
    }
    return (url: url, headers: headers, upgraded: up.upgraded);
  }

  /// 落雪解析：成功返回校验过的 http(s) URL；推断不出平台/
  /// 无匹配落雪源/全部失败返回 url 为 null 并带最后一个
  /// 失败原因（调用方回退曲库插件或把原因透传给用户，
  /// 不吞成一句笼统提示）。
  static Future<({String? url, String? error, bool upgraded, int candidates})>
  _resolveViaLx(
    SongFile song,
    OnlineSong online, {
    Set<String> excludeUrls = const {},
    String? quality,
    String? platformOverride,
  }) async {
    final lxPlatform =
        platformOverride ??
        inferLxPlatform(
          sourceName: song.sourceName ?? online.sourceName,
          raw: online.raw,
        );
    if (lxPlatform == null) {
      return (url: null, error: null, upgraded: false, candidates: 0);
    }
    final unsorted = enabledLxSources
        .where((s) => s.lxSources.containsKey(lxPlatform))
        .toList();
    if (unsorted.isEmpty) {
      return (url: null, error: null, upgraded: false, candidates: 0);
    }
    // 健康分主导排序：unsorted 是用户手动顺序（落盘
    // 保持），常态只作健康接近/无数据时兜底；用户刚
    // 拖动调整后的短期窗口内手动顺序优先。慢/常失败
    // 的源健康分低自动靠后，能播的优先先发。
    final candidates = _health.sortedWithPriority(
      unsorted,
      (m) => m.id,
      lxPlatform,
      manualStep: _manualStep,
    );
    final musicInfo = buildLxMusicInfo(
      lxPlatform: lxPlatform,
      onlineId: online.onlineId,
      title: online.title,
      artist: online.artist,
      album: online.album,
      artworkUrl: online.artworkUrl,
      durationMs: online.durationMs,
      raw: online.raw,
    );

    Future<({String url, bool upgraded})> attempt(OnlineSourceMeta meta) async {
      final supported = meta.lxSources[lxPlatform] ?? const <String>[];
      final qualities = lxAttemptQualities(
        preferredOrder: lxQualityOrder(quality ?? _quality),
        sourceSupported: supported,
        songTypes: lxSongTypesOf(online.raw),
      );
      Object? lastError;
      for (final quality in qualities) {
        try {
          final runtime = await _lxPool.obtain(
            meta,
            () => _store.readCode(meta.id),
          );
          final result = await runtime.callMusicUrl(
            source: lxPlatform,
            quality: quality,
            musicInfo: musicInfo,
          );
          // 协议返回 URL 字符串；少数脚本包一层 {url}，一并认，
          // 但最终都过同一道 http(s)/长度校验。
          final url = validateLxMusicUrl(
            result is Map ? result['url'] : result,
          );
          if (url == null) {
            lastError = OnlineException('音源返回的播放地址不正确');
            AppLog.warn(
              'online resolve lx invalid url source=${meta.platform} '
              'lxPlatform=$lxPlatform',
            );
            continue;
          }
          final up = upgradeMediaUrl(url);
          if (excludeUrls.contains(up.url) || excludeUrls.contains(url)) {
            // 这条直链刚在播放器里失败过：本路认输，
            // 竞速换下一个来源，不把死链接再喂回去。
            lastError = const OnlineException('播放地址不可用');
            continue;
          }
          AppLog.info(
            'online resolve via lx source=${meta.platform} '
            'lxPlatform=$lxPlatform quality=$quality',
          );
          PluginHost.logDirectUrl('media', up.url);
          return (url: up.url, upgraded: up.upgraded);
        } catch (e) {
          lastError = e;
          final message = e is OnlineException ? e.message : '$e';
          AppLog.warn(
            'online resolve lx failed source=${meta.platform} '
            'lxPlatform=$lxPlatform',
            e,
          );
          // 超时是后端慢，换低音质还是同一后端，
          // 直接认输本路让竞速其它路接手。平台限制
          // 常是单档受限（如 320k 付费、128k 可播），
          // 不能认输，要继续降档试。
          final kind = classifyResolveError(message);
          if (kind == ResolveFailKind.timeout) break;
        }
      }
      throw lastError ?? const OnlineException('解析失败');
    }

    // 竞速：健康分第一先发，2 秒未返回并行发下一个，
    // 明确失败立刻发下一个，单路 12 秒软超时落败，
    // 45 秒总上限内迟到成功仍胜出（单源冷启动兜底）。
    final launchElapsed = <int, Duration>{};
    try {
      final win = await hedgedRace(
        [for (final meta in candidates) () => attempt(meta)],
        onEvent: (e) {
          final meta = candidates[e.index];
          if (e.kind == 'launch') launchElapsed[e.index] = e.elapsed;
          if (e.kind == 'win') {
            _recordHealth(
              () => _health.recordOk(
                meta.id,
                lxPlatform,
                e.elapsed - (launchElapsed[e.index] ?? Duration.zero),
              ),
            );
          } else if (e.kind == 'fail' || e.kind == 'soft_timeout') {
            _recordHealth(
              () => _health.recordFail(
                meta.id,
                lxPlatform,
                e.error == null
                    ? null
                    : cleanPluginErrorForDisplay(
                        e.error is OnlineException
                            ? (e.error! as OnlineException).message
                            : '${e.error}',
                      ),
              ),
            );
          }
          AppLog.event(
            'online',
            'resolve_race',
            fields: {
              'kind': e.kind,
              'source': meta.platform,
              'platform': lxPlatform,
              'elapsedMs': e.elapsed.inMilliseconds,
              'candidates': candidates.length,
            },
            warn: e.kind == 'fail' || e.kind == 'soft_timeout',
          );
        },
      );
      return (
        url: win.value.url,
        error: null,
        upgraded: win.value.upgraded,
        candidates: candidates.length,
      );
    } on RaceAllFailed catch (e) {
      // 插件原话不上屏（#34）：非 OnlineException 只给中性句。
      final message = e.lastError is OnlineException
          ? cleanPluginErrorForDisplay(
              (e.lastError! as OnlineException).message,
            )
          : (e.lastError == null ? '' : '解析失败，请稍后再试');
      return (
        url: null,
        error: message.isEmpty ? null : message,
        upgraded: false,
        candidates: candidates.length,
      );
    }
  }

  /// 在线缓存目录（与下载隔离）：应用私有目录，上限 500MB，
  /// 超限删最旧；可在音源页清理。
  static const cacheLimitBytes = 500 * 1024 * 1024;

  static Future<Directory> _cacheDir() async {
    final base = await PluginStore.instance.baseDir();
    final dir = Directory('${base.path}/online_cache');
    await dir.create(recursive: true);
    return dir;
  }

  static Future<int> cacheSizeBytes() async {
    try {
      final dir = await _cacheDir();
      var total = 0;
      await for (final e in dir.list()) {
        if (e is File) total += await e.length();
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// 清在线缓存（#35）：任一删除失败都抛错，不吞成假成功；
  /// 调用方据此提示清理失败。内存封面无论成败都同步清。
  static Future<void> clearCache() async {
    Object? failure;
    try {
      final dir = await _cacheDir();
      await for (final e in dir.list()) {
        await e.delete(recursive: true);
      }
    } catch (e) {
      failure = e;
    }
    // 封面磁盘目录与内存/失败记录同步清（M24）
    _coverCache.clear();
    _coverCacheBytes = 0;
    _coverFailAt.clear();
    try {
      final dir = await _coverDir();
      if (await dir.exists()) {
        await for (final e in dir.list()) {
          await e.delete(recursive: true);
        }
      }
    } catch (e) {
      AppLog.error('cover cache clear failed', e);
      failure ??= e;
    }
    if (failure != null) throw failure;
  }

  static Future<void> _trimCache() async {
    final dir = await _cacheDir();
    final files = <File>[];
    await for (final e in dir.list()) {
      if (e is File) files.add(e);
    }
    var total = 0;
    for (final f in files) {
      total += await f.length();
    }
    files.sort(
      (a, b) => a.statSync().modified.compareTo(b.statSync().modified),
    );
    for (final f in files) {
      if (total <= cacheLimitBytes) break;
      total -= await f.length();
      await f.delete();
    }
  }

  /// 下载完成通知（曲库页监听后自动重扫，下载的歌
  /// 不用手动下拉刷新就进本地曲库）。
  static final downloadedNotifier = ValueNotifier<int>(0);

  /// 正在下载的歌曲 path 集合：同一首不重复下。
  static final _downloading = <String>{};

  /// 把直链内容下载到 [file]（纯下载段，可测）：
  /// Dart HttpClient 走自己的 socket，不受 Android
  /// 明文策略限制（那只管 Java 网络栈/播放器），
  /// http 直链下载本身不受影响；上层仍优先 https、
  /// 失败回退 http。[onProgress] 报已收/总字节
  /// （总长未知为 -1）。空内容视为失败不落盘。
  /// 直链打开（下载/封面共用）：手动跟随重定向，每一跳
  /// 过直链校验，公网链接 302 跳内网同样拦截；记域名。
  static Future<HttpClientResponse> _openDirect(
    HttpClient client,
    Uri uri,
    Map<String, String>? headers,
    String kind, {
    bool allowLoopbackForTest = false,
    Duration timeout = const Duration(seconds: 60),
  }) async {
    // 直链严管（#21）：每一跳过字面校验 + DNS 预检/固定连接
    // （fake-IP 窄口径保留），跨域重定向剥凭证头，总时限封顶。
    final deadline = DateTime.now().add(timeout);
    var current = uri;
    var currentHeaders = headers;
    for (var hop = 0; ; hop++) {
      final remain = deadline.difference(DateTime.now());
      if (remain <= Duration.zero) {
        throw const OnlineException('直链请求超时');
      }
      final loopbackOk =
          allowLoopbackForTest &&
          (current.scheme == 'http' || current.scheme == 'https') &&
          PluginHost.isLoopbackHost(current.host);
      if (!loopbackOk &&
          PluginHost.validateDirectUrl(current.toString()) == null) {
        AppLog.warn('online direct blocked $kind host=${current.host}');
        throw const OnlineException('链接不正确或指向本地网络，已拦截');
      }
      PluginHost.logDirectUrl(kind, current.toString());
      final hopClient = loopbackOk
          ? client
          : await PluginHost.clientForDirect(current, remain);
      final req = await hopClient.getUrl(current).timeout(remain);
      req.followRedirects = false;
      currentHeaders?.forEach(req.headers.set);
      final resp = await req.close().timeout(
        deadline.difference(DateTime.now()),
      );
      final redirect = PluginHost.nextRedirect(
        method: 'GET',
        uri: current,
        statusCode: resp.statusCode,
        location: resp.headers.value(HttpHeaders.locationHeader),
      );
      if (redirect == null) return resp;
      try {
        await resp.drain<void>().timeout(deadline.difference(DateTime.now()));
      } catch (_) {}
      if (hop >= 5) {
        throw const OnlineException('直链重定向次数过多');
      }
      currentHeaders = PluginHost.headersForRedirect(
        currentHeaders,
        current,
        redirect.uri,
      );
      current = redirect.uri;
    }
  }

  /// 直链下载体积上限（#21）：单曲封顶 512MiB，超限整份拒绝。
  static const maxDirectDownloadBytes = 512 * 1024 * 1024;

  static Future<int> fetchToFile(
    Uri uri,
    Map<String, String>? headers,
    File file, {
    void Function(int received, int total)? onProgress,
    // 仅测试夹具用：本地回环服务器模拟下载，生产调用不传、
    // 直链校验照常拦截私网地址。
    bool allowLoopbackForTest = false,
    int maxBytes = maxDirectDownloadBytes,
    Duration timeout = const Duration(minutes: 10),
  }) async {
    final client = HttpClient();
    try {
      final deadline = DateTime.now().add(timeout);
      final resp = await _openDirect(
        client,
        uri,
        headers,
        'download',
        allowLoopbackForTest: allowLoopbackForTest,
        timeout: timeout,
      );
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw OnlineException('下载失败（HTTP ${resp.statusCode}）');
      }
      final total = resp.contentLength;
      if (total > maxBytes) {
        throw const OnlineException('下载失败（文件过大）');
      }
      var received = 0;
      final sink = file.openWrite();
      try {
        // 空闲超时 60 秒 + 总时限 + 体积上限（#21）：慢滴流
        // 与无限流都拖不住、撑不爆。
        await for (final chunk in resp.timeout(const Duration(seconds: 60))) {
          if (DateTime.now().isAfter(deadline)) {
            throw const OnlineException('下载超时');
          }
          received += chunk.length;
          if (received > maxBytes) {
            throw const OnlineException('下载失败（文件过大）');
          }
          sink.add(chunk);
          onProgress?.call(received, total);
        }
      } finally {
        await sink.close();
      }
      if (received == 0) {
        throw const OnlineException('下载失败（内容为空）');
      }
      return received;
    } finally {
      client.close(force: true);
    }
  }

  /// 下载在线歌曲到数据目录「下载」子目录（命名
  /// 「歌手 - 歌名.扩展名」），与在线缓存隔离存放；
  /// 完成后通知曲库自动重扫收进本地曲库。
  /// 返回落点说明。
  static Future<String> downloadSong(
    SongFile song, {
    void Function(int received, int total)? onProgress,
  }) async {
    if (!_downloading.add(song.path)) {
      throw const OnlineException('这首歌正在下载');
    }
    try {
      return await _downloadSong(song, onProgress: onProgress);
    } finally {
      _downloading.remove(song.path);
    }
  }

  /// 下载落盘（D9）：目标同名已有同内容文件直接复用；
  /// 同名不同内容加序号后缀；拷入后校验大小。
  /// 返回实际落名。先下到临时文件再落盘，崩溃不毁已有文件。
  static Future<String> saveDownloadedFile(
    DataStore store,
    String sub,
    String desiredName,
    File tmp,
  ) async {
    await store.ensureStructure();
    final tmpSize = await tmp.length();
    if (await store.exists(sub, desiredName)) {
      // 同名先比内容：一样就不重复存一份。
      final probe = File(
        '${tmp.path}.probe-${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        if (await store.copyOut(sub, desiredName, probe.path) &&
            await probe.length() == tmpSize &&
            await hashFile(probe) == await hashFile(tmp)) {
          return desiredName;
        }
      } finally {
        try {
          if (await probe.exists()) await probe.delete();
        } catch (_) {}
      }
    }
    final name = await nextAvailableNameAsync(
      desiredName,
      (c) => store.exists(sub, c),
    );
    final ok = await store.copyIn(sub, name, tmp.path);
    if (!ok || await store.sizeOf(sub, name) != tmpSize) {
      await store.delete(sub, name);
      throw const OnlineException('下载保存失败');
    }
    return name;
  }

  static Future<String> _downloadSong(
    SongFile song, {
    void Function(int received, int total)? onProgress,
  }) async {
    final resolved = await resolveMedia(
      song,
      force: true,
      quality: _downloadQuality,
    );
    final uri = Uri.parse(resolved.url);
    final ext = uri.pathSegments.isEmpty
        ? 'mp3'
        : uri.pathSegments.last.split('.').last.toLowerCase();
    final safeExt =
        const ['mp3', 'flac', 'm4a', 'ogg', 'wav', 'aac'].contains(ext)
        ? ext
        : 'mp3';
    String clean(String v) => v.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    final artist = clean(song.artist);
    final title = clean(song.title).isEmpty ? '未命名' : clean(song.title);
    final name = artist.isEmpty
        ? '$title.$safeExt'
        : '$artist - $title.$safeExt';
    final cache = await _cacheDir();
    final tmp = File(
      '${cache.path}/dl_${DateTime.now().millisecondsSinceEpoch}.$safeExt',
    );
    try {
      try {
        await fetchToFile(uri, resolved.headers, tmp, onProgress: onProgress);
      } catch (_) {
        // 升级的 https 下不动时回退原 http 直链再试一次。
        if (!resolved.upgraded) rethrow;
        await fetchToFile(
          Uri.parse(downgradeMediaUrl(resolved.url)),
          resolved.headers,
          tmp,
          onProgress: onProgress,
        );
      }
      await DataDir.load();
      // 落盘段进全局串行队列：同名判定与写入不与搬移/
      // 回收站交错；同名不同内容加后缀，绝不静默覆盖（D9）。
      final savedName = await DataOpQueue.run(
        'download.save',
        () => saveDownloadedFile(DataDir.store, '下载', name, tmp),
      );
      downloadedNotifier.value++;
      // 返回实际落名，界面如实提示（加了后缀也看得见）。
      return '${DataDir.displayPath}/下载/$savedName';
    } finally {
      // 临时文件用完即删，不占在线缓存 500MB 额度；
      // 删不掉再靠 _trimCache 兜底清理最旧。
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      await _trimCache();
    }
  }

  /// 在线歌词：内置平台歌走平台歌词接口，插件歌走
  /// getLyric 的 rawLrc + translation，
  /// 交现有歌词解析渲染（逐字/译文成组同本地）。
  /// 没实现或无歌词返回空串，不抛错打断播放页。
  static Future<({String rawLrc, String translation})> lyricOf(
    SongFile song,
  ) async {
    const empty = (rawLrc: '', translation: '');
    if (!song.isOnline) return empty;
    // 内置平台歌走平台歌词接口（酷我/酷狗逐字，
    // 其余整行+译文），不依赖插件 getLyric。
    if (isBuiltinSourceId(song.sourceId)) {
      final online = OnlineSong.fromSongFile(song);
      if (online == null) return empty;
      return platformLyric(online);
    }
    final meta = _store.byId(song.sourceId!);
    if (meta == null || !meta.enabled || !meta.has(SourceCapability.lyric)) {
      return empty;
    }
    final online = OnlineSong.fromSongFile(song);
    if (online == null) return empty;
    try {
      final raw = await _call(song.sourceId!, 'getLyric', [online.raw]);
      if (raw is! Map) return empty;
      return (
        rawLrc: raw['rawLrc'] is String ? raw['rawLrc'] as String : '',
        translation: raw['translation'] is String
            ? raw['translation'] as String
            : '',
      );
    } catch (e) {
      AppLog.warn('online lyric failed', e);
      return empty;
    }
  }

  /// 链接导入歌单：识别链接平台后，匹配的曲库插件与
  /// 内置平台歌单接口并存——有匹配插件先走插件，
  /// 插件失败/无匹配插件时走内置平台接口；
  /// 纯落雪源也能导入（播放再走落雪解析）。
  static Future<
    ({LinkPlatform platform, List<OnlineSong> songs, bool complete})
  >
  importSheetByLink(String text) async {
    final detected = detectLinkPlatform(text);
    if (detected == null) {
      throw const OnlineException('没识别出歌单链接，请粘贴完整的歌单分享链接');
    }
    final platformKey = switch (detected.platform) {
      LinkPlatform.netease => 'wy',
      LinkPlatform.qq => 'tx',
      LinkPlatform.kuwo => 'kw',
      LinkPlatform.kugou => 'kg',
      LinkPlatform.migu => 'mg',
    };
    final playlistId = extractPlatformPlaylistId(platformKey, detected.url);
    Future<({List<OnlineSong> items, bool complete})> viaBuiltin() async {
      if (playlistId == null) {
        throw OnlineException(
          '没从链接里识别出${detected.platform.label}歌单，'
          '请粘贴完整的歌单分享链接',
        );
      }
      return platformPlaylistSongs(platformKey, playlistId);
    }

    final candidates = enabledLibrarySources
        .where((s) => s.has(SourceCapability.importSheet))
        .toList();
    final matched = candidates
        .where((s) => detected.platform.matchesPluginName(s.platform))
        .toList();
    // 无匹配插件：直接走内置平台接口。
    if (matched.isEmpty) {
      try {
        final result = await viaBuiltin();
        return (
          platform: detected.platform,
          songs: result.items,
          complete: result.complete,
        );
      } on OnlineException {
        if (candidates.isEmpty) rethrow;
        // 内置失败再逐个试支持导入的插件兜底。
        for (final meta in candidates) {
          try {
            final raw = await _call(meta.id, 'importMusicSheet', [
              detected.url,
            ]);
            final songs = _songs(raw, meta);
            if (songs.isNotEmpty) {
              return (
                platform: detected.platform,
                songs: songs,
                complete: true,
              );
            }
          } on OnlineException {
            continue;
          }
        }
        rethrow;
      }
    }
    // 有匹配插件：先插件，失败回退内置平台接口。
    OnlineException? lastError;
    for (final meta in matched) {
      try {
        final raw = await _call(meta.id, 'importMusicSheet', [detected.url]);
        final songs = _songs(raw, meta);
        if (songs.isNotEmpty) {
          return (platform: detected.platform, songs: songs, complete: true);
        }
        lastError = OnlineException('音源「${meta.platform}」没有解析出歌曲');
      } on OnlineException catch (e) {
        lastError = e;
      }
    }
    try {
      final result = await viaBuiltin();
      return (
        platform: detected.platform,
        songs: result.items,
        complete: result.complete,
      );
    } on OnlineException {
      throw lastError ?? const OnlineException('歌单链接解析失败');
    }
  }

  /// 链接导入预览的本地对齐：歌名+歌手（规范化后）对上曲库
  /// 就标本地已有并换成本地文件，其余保持在线歌。
  /// 返回与 [songs] 等长的列表，元素为对上的本地歌或 null。
  static List<SongFile?> matchLocal(
    List<OnlineSong> songs,
    List<SongFile> library,
  ) {
    String keyOf(String title, String artist) =>
        '${_normalize(title)}|${_normalize(artist)}';
    final byKey = <String, SongFile>{};
    for (final s in library) {
      if (s.isOnline) continue;
      byKey.putIfAbsent(
        keyOf(s.title.isEmpty ? s.displayName : s.title, s.artist),
        () => s,
      );
    }
    return [for (final song in songs) byKey[keyOf(song.title, song.artist)]];
  }

  static String _normalize(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r'[\s\-_·・,，。:：;；!！?？\(\)（）\[\]]'), '')
      .trim();

  // ---- 在线封面下载缓存（列表/播放页/通知栏共用） ----
  static final _coverCache = <String, Uint8List>{};
  static int _coverCacheBytes = 0;
  static final _coverInflight = <String, Future<Uint8List?>>{};
  static final _coverFailAt = <String, DateTime>{};

  /// 封面单图/磁盘总量/内存总量上限（M24）。
  static const maxCoverBytes = 4 * 1024 * 1024;
  static const maxCoverDiskBytes = 50 * 1024 * 1024;
  static const maxCoverMemoryBytes = 24 * 1024 * 1024;

  /// 测试注入封面目录（null 走缓存目录）。
  static Directory? debugCoverDir;

  static int get coverCacheBytesForTest => _coverCacheBytes;

  static void debugResetCoverCache() {
    _coverCache.clear();
    _coverCacheBytes = 0;
    _coverFailAt.clear();
  }

  /// 图片魔数校验：截断/坏图/HTML 错误页不进缓存（M24）。
  static bool isValidCoverImage(Uint8List b) {
    if (b.length < 12 || b.length > maxCoverBytes) return false;
    bool starts(List<int> magic, [int offset = 0]) {
      for (var i = 0; i < magic.length; i++) {
        if (b[offset + i] != magic[i]) return false;
      }
      return true;
    }

    if (starts([0xFF, 0xD8, 0xFF])) return true;
    if (starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) {
      return true;
    }
    if (starts('GIF8'.codeUnits)) return true;
    if (starts('RIFF'.codeUnits) && starts('WEBP'.codeUnits, 8)) {
      return true;
    }
    if (starts('BM'.codeUnits)) return true;
    if (starts('ftyp'.codeUnits, 4)) {
      final brand = String.fromCharCodes(b.sublist(8, 12));
      if (brand.startsWith('avif') ||
          brand.startsWith('avis') ||
          brand.startsWith('heic') ||
          brand.startsWith('heix') ||
          brand.startsWith('mif1')) {
        return true;
      }
    }
    return false;
  }

  static Future<Directory> _coverDir() async {
    if (debugCoverDir != null) {
      if (!await debugCoverDir!.exists()) {
        await debugCoverDir!.create(recursive: true);
      }
      return debugCoverDir!;
    }
    final dir = await CacheService.cacheDir();
    final coverDir = Directory('${dir.path}/online_cover');
    if (!await coverDir.exists()) await coverDir.create(recursive: true);
    return coverDir;
  }

  /// 磁盘封面总量淘汰：超上限按修改时间最旧删到 90%。
  static Future<int> pruneCoverDisk(Directory dir) async {
    final files = <File>[];
    var total = 0;
    await for (final e in dir.list()) {
      if (e is File) {
        files.add(e);
        total += await e.length().catchError((_) => 0);
      }
    }
    if (total <= maxCoverDiskBytes) return 0;
    final stats = <(File, DateTime, int)>[];
    for (final f in files) {
      try {
        final st = await f.stat();
        stats.add((f, st.modified, st.size));
      } catch (_) {}
    }
    stats.sort((a, b) => a.$2.compareTo(b.$2));
    final target = (maxCoverDiskBytes * 0.9).round();
    var deleted = 0;
    for (final (f, _, size) in stats) {
      if (total <= target) break;
      try {
        await f.delete();
        total -= size;
        deleted++;
      } catch (_) {}
    }
    return deleted;
  }

  /// 封面下载失败后的重试间隔：失败不永久缓存成无图，
  /// 过间隔下次显示自动重试；间隔内不反复打网络。
  static const coverRetryDelay = Duration(seconds: 60);

  /// 纯逻辑可测：失败记录是否已过重试间隔。
  static bool shouldRetryCover(DateTime? lastFailAt, DateTime now) =>
      lastFailAt == null || now.difference(lastFailAt) >= coverRetryDelay;

  /// 同步读封面缓存：命中返回 (true, bytes)，确认无图/
  /// 刚失败未到重试间隔返回 (true, null)，未下载或已到
  /// 重试间隔返回 (false, null) 触发下载，首帧不闪占位
  /// 口径同本地封面。
  static (bool, Uint8List?) peekCoverSync(String? artworkUrl) {
    if (artworkUrl == null || artworkUrl.isEmpty) return (true, null);
    final cached = _coverCache.remove(artworkUrl);
    if (cached != null) {
      _coverCache[artworkUrl] = cached;
      return (true, cached);
    }
    if (!shouldRetryCover(_coverFailAt[artworkUrl], DateTime.now())) {
      return (true, null);
    }
    return (false, null);
  }

  static Future<Uint8List?> coverBytes(String? artworkUrl) {
    if (artworkUrl == null || artworkUrl.isEmpty) {
      return Future.value(null);
    }
    final cached = _coverCache.remove(artworkUrl);
    if (cached != null) {
      _coverCache[artworkUrl] = cached;
      return Future.value(cached);
    }
    if (!shouldRetryCover(_coverFailAt[artworkUrl], DateTime.now())) {
      return Future.value(null);
    }
    return _coverInflight.putIfAbsent(artworkUrl, () async {
      Uint8List? bytes;
      try {
        bytes = await _downloadCover(artworkUrl);
      } catch (e) {
        AppLog.warn('online cover failed', e);
      }
      if (bytes != null && isValidCoverImage(bytes)) {
        final old = _coverCache.remove(artworkUrl);
        if (old != null) _coverCacheBytes -= old.length;
        _coverCache[artworkUrl] = bytes;
        _coverCacheBytes += bytes.length;
        while (_coverCache.length > 300 ||
            _coverCacheBytes > maxCoverMemoryBytes) {
          final evicted = _coverCache.remove(_coverCache.keys.first);
          if (evicted == null) break;
          _coverCacheBytes -= evicted.length;
        }
        _coverFailAt.remove(artworkUrl);
      } else {
        // 失败只记时间不缓存无图，过重试间隔自动再试。
        bytes = null;
        _coverFailAt[artworkUrl] = DateTime.now();
      }
      _coverInflight.remove(artworkUrl);
      return bytes;
    });
  }

  static Future<Uint8List?> _downloadCover(String url) async {
    final coverDir = await _coverDir();
    final name = sha1.convert(utf8.encode(url)).toString();
    final file = File('${coverDir.path}/$name.img');
    if (await file.exists()) {
      // 磁盘旧缓存先查大小再读：超上限不整图读进内存，
      // 删掉走重新下载（下载侧同样封顶）。
      if (await file.length() > maxCoverBytes) {
        await file.delete().catchError((_) => file);
      } else {
        final bytes = await file.readAsBytes();
        if (isValidCoverImage(bytes)) return bytes;
      }
      // 坏图/截断图缓存删除后重新下载（M24）
      await file.delete().catchError((_) => file);
    }
    // 封面同理优先 https；该 CDN 不支持 https 时回退原
    // http 链接，不让升级把本来能显示的封面弄没。
    // 部分专辑图只有小尺寸：500 拿不到依次降 300/120。
    for (final candidate in coverUrlFallbacks(url)) {
      final up = upgradeMediaUrl(candidate);
      final bytes = await _fetchCover(up.url, file);
      if (bytes != null) return bytes;
      if (up.upgraded) {
        final raw = await _fetchCover(candidate, file);
        if (raw != null) return raw;
      }
    }
    return null;
  }

  /// 封面地址降级候选（纯逻辑可测）：酷我专辑图
  /// albumcover/500 部分专辑不存在，降 300/120 再试；
  /// 其他地址只回原址，不乱改别人的 URL。
  static List<String> coverUrlFallbacks(String url) {
    final m = RegExp(
      r'^(https?://[^/]*\.kuwo\.cn/star/albumcover/)'
      r'(500|300)(/.*)$',
    ).firstMatch(url);
    if (m == null) return [url];
    final sizes = m.group(2) == '500' ? [500, 300, 120] : [300, 120];
    return [for (final s in sizes) '${m.group(1)}$s${m.group(3)}'];
  }

  static Future<Uint8List?> _fetchCover(String url, File file) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final response = await _openDirect(client, Uri.parse(url), const {
        'User-Agent':
            'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36',
      }, 'cover').timeout(const Duration(seconds: 10));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return null;
      }
      // 超限整图拒绝：不截断落盘、不缓存残图（M24）
      final declared = response.contentLength;
      if (declared > maxCoverBytes) return null;
      final builder = BytesBuilder(copy: false);
      var total = 0;
      await for (final chunk in response) {
        total += chunk.length;
        if (total > maxCoverBytes) return null;
        builder.add(chunk);
      }
      if (declared >= 0 && total != declared) return null;
      final bytes = builder.takeBytes();
      if (!isValidCoverImage(bytes)) return null;
      try {
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsBytes(bytes, flush: true);
        await tmp.rename(file.path);
        await pruneCoverDisk(file.parent);
      } catch (_) {
        // 缓存写失败不丢已下载的封面，本次照常显示。
      }
      return bytes;
    } catch (e) {
      // https 升级后证书/握手失败是抛异常不是返回空，
      // 必须在这里收成 null，上层才会回退原 http 链接；
      // 否则新装无缓存时 http 封面整列加载不出。
      AppLog.warn('online cover fetch failed', e);
      return null;
    } finally {
      client.close(force: true);
    }
  }
}
