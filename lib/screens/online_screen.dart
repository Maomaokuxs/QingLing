import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/song_file.dart';
import '../services/app_log.dart';
import '../services/online/aggregate_search.dart';
import '../services/online/lx_source.dart';
import '../services/online/online_models.dart';
import '../services/online/online_service.dart';
import '../services/online/platform_search.dart';
import '../services/player_service.dart';
import '../services/playlist_service.dart';
import '../services/scan_coordinator.dart';
import '../ui/back_arbiter.dart';
import '../ui/qingling_ui.dart';
import '../widgets/add_to_playlist_sheet.dart';
import 'prism_shell.dart' show QMiniPlayer;

/// 在线页（边栏「在线」，仅导入音源插件后出现）：
/// 五标签（歌曲/歌单/歌手/排行/音源）套曲库顶栏胶囊；
/// 浏览分平台（标题旁下拉，选择落盘保持），搜索聚合
/// 五平台（右下搜索浮钮点开，底部升起搜索框）。
/// 嵌入曲库页同一歌单边栏层下切换（与进入歌单同
/// 动画：内容原地换、边栏 280ms 收回），底部用外壳
/// 完整一体底栏（播放行+选项卡合一，与曲库同款），
/// 本页不自带边栏/播放器。不设返回箭头；切换不丢
/// 本页状态（平台、标签、搜索、浏览缓存静态保活）。
class OnlineHomePage extends StatefulWidget {
  const OnlineHomePage({
    super.key,
    this.isCurrentPage = true,
    this.onExitOnline,
    this.onSearchOpenChanged,
  });

  /// 是否为当前标签页：不是当前页时不拦截返回键，
  /// 免得在整理/我的页按返回被看不见的在线页消费。
  final bool isCurrentPage;

  /// 系统返回（搜索未开）/音源删光时回本地。
  final VoidCallback? onExitOnline;

  /// 搜索开合通知外层：边栏手势开关 + 底栏下沉同步。
  final ValueChanged<bool>? onSearchOpenChanged;

  @override
  State<OnlineHomePage> createState() => OnlineHomePageState();
}

class OnlineHomePageState extends State<OnlineHomePage> {
  static const _tabs = ['歌曲', '歌单', '歌手', '排行', '音源'];

  // 切回本地再进在线不丢状态：标签、平台、浏览缓存、
  // 搜索词与结果静态保活（音源删光时清空）。
  static int _tab = OnlineService.restoreBrowseTab;
  static String _platform = OnlineService.restoreBrowsePlatform;
  static final _hotCache = <String, List<OnlineSong>>{};
  static final _sheetCache = <String, List<OnlinePlaylist>>{};
  static final _artistCache = <String, List<OnlineArtist>>{};
  static final _rankCache = <String, List<OnlineSong>>{};
  static final _browseError = <String, String>{};

  /// 浏览缓存写入时间（#17 TTL）：key 与各缓存同键。
  static final _browseCacheAt = <String, DateTime>{};
  bool _browseLoading = false;
  int _browseSeq = 0;

  /// 全停用时递增：作废在途浏览请求的结果，
  /// 不让停用后回来的数据进缓存冒充可用。
  int _browseGeneration = 0;
  bool _platformTouched = false;
  final _joiningKeys = <String>{};
  final _syncingKeys = <String>{};

  // 聚合搜索
  static bool _searchOpen = false;
  bool _searchClosing = false;
  bool _searchEntering = false;
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  Timer? _searchCloseTimer;
  Timer? _searchDebounce;
  static String _query = '';
  bool _searching = false;

  /// 三类搜索各自的失败文案（0 歌曲/1 歌手/2 歌单）：
  /// 全失败与没有结果分开显示，不互相冒充。
  static List<String?> _searchErrors = [null, null, null];

  /// 三类搜索的部分失败平台（#13）：非空时明示，
  /// 空结果不冒充「没有找到」。
  static List<List<String>> _searchPartials = [[], [], []];
  static List<AggregatedSong> _aggSongs = const [];
  static List<OnlinePlaylist> _aggSheets = const [];
  static List<OnlineArtist> _aggArtists = const [];

  /// 搜索顶部标签（与曲库搜索同逻辑）：0 歌曲 / 1 歌手 /
  /// 2 歌单，独立于浏览标签；一次聚合搜三类，标签带
  /// 命中数，切标签不重搜。打开搜索时按当前浏览标签
  /// 落到对应类型，之后自由切换。
  int _searchTab = 0;
  int _searchTabDirection = 1;

  /// 结果对应的搜索词与搜索代次：输入变化后旧结果不
  /// 冒充新结果，迟到的旧搜索不覆盖新搜索。
  static String _resultQuery = '';
  int _searchSeq = 0;

  /// 最近搜索与曲库共用同一份记录（同键），两边互通。
  List<String> _recentSearches = const [];
  static const _recentKey = 'search_history_v1';

  // 已加入主页的在线歌单：sheetKey -> {playlistId,title,sourceId,onlineId}
  static Map<String, Map<String, String>> _joined = {};

  @override
  void initState() {
    super.initState();
    if (_query.isNotEmpty) _searchController.text = _query;
    SharedPreferences.getInstance().then((prefs) {
      if (mounted) {
        setState(
          () => _recentSearches = prefs.getStringList(_recentKey) ?? const [],
        );
      }
    });
    OnlineService.prewarmLx();
    OnlineService.sourcesNotifier.addListener(_sourcesChanged);
    _init();
  }

  Future<void> _init() async {
    try {
      final platform = await OnlineService.loadBrowsePlatform();
      // 初始化迟到不覆盖用户已手动切换的平台。
      if (!_platformTouched) _platform = platform;
      await _loadJoined();
    } catch (_) {
      // 读不到保存的平台/已加入记录就用默认值继续，不卡死。
    }
    if (!mounted) return;
    setState(() {});
    _loadBrowse();
  }

  @override
  void dispose() {
    OnlineService.sourcesNotifier.removeListener(_sourcesChanged);
    _searchDebounce?.cancel();
    _searchCloseTimer?.cancel();
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _sourcesChanged() {
    if (!mounted) return;
    if (OnlineService.hasAnySource && OnlineService.enabledSources.isEmpty) {
      // 全部停用：关搜索、作废在途浏览，不再发
      // 在线请求；音源标签仍可就地重新启用。
      _browseGeneration++;
      _browseSeq++;
      _browseLoading = false;
      if (_searchOpen) _closeSearch();
      setState(() {});
      return;
    }
    if (!OnlineService.hasAnySource) {
      _hotCache.clear();
      _sheetCache.clear();
      _artistCache.clear();
      _rankCache.clear();
      _browseCacheAt.clear();
      _browseError.clear();
      _searchOpen = false;
      _query = '';
      _aggSongs = const [];
      _aggSheets = const [];
      _aggArtists = const [];
      widget.onExitOnline?.call();
      return;
    }
    setState(() {});
    // 重新启用后补加载当前标签（全停用期间没发过请求）。
    _loadBrowse();
  }

  /// 外壳单一仲裁调用（#16）：搜索开着先退搜索，
  /// 否则退在线。一次返回只走一层。
  bool handleBack() {
    switch (decideOnlineBackLayer(searchOpen: _searchOpen)) {
      case OnlineBackLayer.search:
        _closeSearch();
      case OnlineBackLayer.exitOnline:
        widget.onExitOnline?.call();
    }
    return true;
  }

  String get _cacheKey => '$_platform:$_tab';

  Future<void> _loadBrowse({bool force = false}) async {
    if (_tab == 4) return;
    // 无启用源不发浏览请求，界面出「去启用」空状态。
    if (OnlineService.enabledSources.isEmpty) return;
    final generation = _browseGeneration;
    // 捕获本次平台/标签/键：迟到结果只写自己那份缓存，
    // 切走后不污染新平台，也不清新请求的加载态。
    final platform = _platform;
    final tab = _tab;
    final key = '$platform:$tab';
    bool fresh(String k) => browseCacheFresh(_browseCacheAt[k], DateTime.now());
    if (!force &&
        ((tab == 0 &&
                _hotCache.containsKey(platform) &&
                fresh('$platform:$tab')) ||
            (tab == 1 &&
                _sheetCache.containsKey(platform) &&
                fresh('$platform:$tab')) ||
            (tab == 2 &&
                _artistCache.containsKey(platform) &&
                fresh('$platform:$tab')) ||
            (tab == 3 &&
                _rankCache.containsKey('$platform:hot') &&
                _rankCache.containsKey('$platform:new') &&
                fresh('$platform:hot') &&
                fresh('$platform:new')))) {
      return;
    }
    final seq = ++_browseSeq;
    setState(() {
      _browseLoading = true;
      _browseError.remove(key);
    });
    try {
      // 空结果不进缓存：平台风控/接口异常常返回空
      // 列表冒充成功，缓存了整会话都是死路。空状态
      // 给重试，下次进页也会自动再拉。
      switch (tab) {
        case 0:
          final songs = await OnlineService.browseHotSongs(platform);
          if (generation == _browseGeneration && songs.isNotEmpty) {
            _hotCache[platform] = songs;
            _browseCacheAt['$platform:0'] = DateTime.now();
          } else if (songs.isEmpty) {
            _hotCache.remove(platform);
          }
        case 1:
          final sheets = await OnlineService.browseRecommendPlaylists(platform);
          if (generation == _browseGeneration && sheets.isNotEmpty) {
            _sheetCache[platform] = sheets;
            _browseCacheAt['$platform:1'] = DateTime.now();
          } else if (sheets.isEmpty) {
            _sheetCache.remove(platform);
          }
        case 2:
          final artists = await OnlineService.browseHotArtists(platform);
          if (generation == _browseGeneration && artists.isNotEmpty) {
            _artistCache[platform] = artists;
            _browseCacheAt['$platform:2'] = DateTime.now();
          } else if (artists.isEmpty) {
            _artistCache.remove(platform);
          }
        case 3:
          // 单榜失败只降级该榜（空分区），另一榜照常展示；
          // 降级的空榜不进缓存，下次进排行页自动重试。
          final pair = await OnlineService.browseRankPair(platform);
          if (generation == _browseGeneration) {
            if (pair.$1.isNotEmpty) {
              _rankCache['$platform:hot'] = pair.$1;
              _browseCacheAt['$platform:hot'] = DateTime.now();
            }
            if (pair.$2.isNotEmpty) {
              _rankCache['$platform:new'] = pair.$2;
              _browseCacheAt['$platform:new'] = DateTime.now();
            }
          }
      }
    } catch (e) {
      if (generation == _browseGeneration) {
        _browseError[key] = e is OnlineException ? e.message : '加载失败';
      }
    }
    if (mounted && seq == _browseSeq) {
      setState(() => _browseLoading = false);
    }
  }

  void _setPlatform(String platform) {
    _platformTouched = true;
    setState(() => _platform = platform);
    OnlineService.saveBrowsePlatform(platform);
    _loadBrowse();
  }

  void _setTab(int i) {
    setState(() => _tab = i);
    OnlineService.saveBrowseTab(i);
    if (i >= 3) _closeSearch();
    _loadBrowse();
  }

  // ---------- 聚合搜索 ----------

  /// 搜索在当前标签页内升起（不开新页）：动画与曲库同款——
  /// 面板 260ms 淡入、搜索框贴键盘升起、收回先收键盘下沉
  /// 再卸载，浮钮同步淡出。
  void _openSearch() {
    if (OnlineService.enabledSources.isEmpty) return;
    _searchCloseTimer?.cancel();
    widget.onSearchOpenChanged?.call(true);
    setState(() {
      _searchOpen = true;
      _searchClosing = false;
      _searchEntering = true;
      // 入口在哪个浏览标签就先搜哪类，之后标签独立切换。
      _searchTab = switch (_tab) {
        1 => 2,
        2 => 1,
        _ => 0,
      };
      _searchTabDirection = 1;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _searchEntering = false);
      _searchFocus.requestFocus();
    });
  }

  /// 外壳切离曲库标签页时收起搜索（与返回键关闭同路径）。
  void closeSearch() => _closeSearch();

  void _closeSearch() {
    if (!_searchOpen || _searchClosing) return;
    widget.onSearchOpenChanged?.call(false);
    _searchFocus.unfocus();
    // 关闭即作废在途搜索并复位加载态，重开不一直转圈。
    _searchDebounce?.cancel();
    _searchSeq++;
    _searching = false;
    setState(() {
      _searchClosing = true;
      _searchEntering = false;
    });
    _searchCloseTimer?.cancel();
    _searchCloseTimer = Timer(const Duration(milliseconds: 300), () {
      if (!mounted) return;
      setState(() {
        _searchOpen = false;
        _searchClosing = false;
        _query = '';
        _searchController.clear();
        _aggSongs = const [];
        _aggSheets = const [];
        _aggArtists = const [];
        _searchErrors = [null, null, null];
        _searchPartials = [[], [], []];
        _resultQuery = '';
      });
    });
  }

  void _onQueryChanged(String value) {
    // 与曲库一样输入即时反映（高亮/空状态立刻跟随）；
    // 在线是网络搜索，请求防抖 400ms 再发（曲库本地
    // 搜索无请求所以零延迟，这是唯一节奏差异）。
    final q = value.trim();
    setState(() => _query = q);
    _searchDebounce?.cancel();
    if (q.isEmpty) {
      _searchSeq++;
      setState(() {
        _searching = false;
        _aggSongs = const [];
        _aggSheets = const [];
        _aggArtists = const [];
        _searchErrors = [null, null, null];
        _searchPartials = [[], [], []];
        _resultQuery = '';
      });
      return;
    }
    _searchDebounce = Timer(
      const Duration(milliseconds: 400),
      () => _runSearch(q),
    );
  }

  /// 一次聚合搜歌曲/歌手/歌单三类（与曲库一次出全部
  /// 标签命中数同逻辑），切标签不重发请求。单类失败
  /// 不拖垮其余类；每类全失败与没有结果分开报。
  Future<void> _runSearch(String query) async {
    if (OnlineService.enabledSources.isEmpty) return;
    final seq = ++_searchSeq;
    setState(() {
      _searching = true;
      _searchErrors = [null, null, null];
    });
    // 三类各自记成败：全失败显示失败+重试，至少一
    // 平台成功返回空才显示没有结果，不互相冒充。
    final errors = <String?>[null, null, null];
    final partials = <List<String>>[[], [], []];
    String errorText(Object e, String fallback) =>
        e is OnlineException ? e.message : fallback;
    final results = await Future.wait<Object>([
      OnlineService.searchAggregatedResult(query)
          .then((r) {
            partials[0] = r.failedPlatforms;
            return r.items;
          })
          .catchError((Object e) {
            errors[0] = errorText(e, '歌曲搜索没完成，请稍后再试');
            return <AggregatedSong>[];
          }),
      OnlineService.searchAggregatedArtistsResult(query)
          .then((r) {
            partials[1] = r.failedPlatforms;
            return r.items;
          })
          .catchError((Object e) {
            errors[1] = errorText(e, '歌手搜索没完成，请稍后再试');
            return <OnlineArtist>[];
          }),
      OnlineService.searchAggregatedPlaylistsResult(query)
          .then((r) {
            partials[2] = r.failedPlatforms;
            return r.items;
          })
          .catchError((Object e) {
            errors[2] = errorText(e, '歌单搜索没完成，请稍后再试');
            return <OnlinePlaylist>[];
          }),
    ]);
    if (!mounted || seq != _searchSeq || _query != query) return;
    setState(() {
      _aggSongs = results[0] as List<AggregatedSong>;
      _aggArtists = results[1] as List<OnlineArtist>;
      _aggSheets = results[2] as List<OnlinePlaylist>;
      _searchErrors = errors;
      _searchPartials = partials;
      _resultQuery = query;
      _searching = false;
    });
  }

  Future<void> _recordSearch(String q) async {
    final query = q.trim();
    if (query.isEmpty) return;
    final next = [
      query,
      ..._recentSearches.where((e) => e != query),
    ].take(10).toList();
    final prev = _recentSearches;
    setState(() => _recentSearches = next);
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setStringList(_recentKey, next)) {
      AppLog.warn('recent searches save failed');
      if (mounted) setState(() => _recentSearches = prev);
    }
  }

  Future<void> _clearRecentSearches() async {
    final prev = _recentSearches;
    setState(() => _recentSearches = const []);
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.remove(_recentKey)) {
      AppLog.warn('recent searches clear failed');
      if (mounted) {
        setState(() => _recentSearches = prev);
        qSnack(context, '清除搜索记录失败');
      }
    }
  }

  /// 搜索点歌（与曲库同逻辑）：留在搜索页，插入当前
  /// 播放之后立即播放，不清空原队列。点播失败停在
  /// 该曲提示，绝不往列表下跳播别的歌。
  Future<void> _playSearchSong(OnlineSong song) async {
    await _recordSearch(_query);
    try {
      await PlayerService.instance.insertAndPlay(song.toSongFile());
    } catch (e) {
      if (mounted) {
        qSnack(context, e is OnlineException ? e.message : '无法播放这首歌');
      }
    }
    if (mounted) setState(() {});
  }

  // ---------- 播放 / 歌单 ----------

  Future<void> _playSongs(List<OnlineSong> songs, int index) async {
    try {
      await PlayerService.instance.playQueue([
        for (final s in songs) s.toSongFile(),
      ], index);
    } catch (e) {
      if (mounted) {
        qSnack(context, e is OnlineException ? e.message : '无法播放');
      }
    }
  }

  void _openSheet(OnlinePlaylist sheet) {
    Navigator.push(
      context,
      QSlidePageRoute(builder: (_) => OnlineSongListPage(sheet: sheet)),
    );
  }

  Future<void> _openArtist(OnlineArtist artist) async {
    final sheet = OnlinePlaylist(
      sourceId: artist.sourceId,
      sourceName: artist.sourceName,
      onlineId: artist.onlineId,
      title: artist.name,
      artworkUrl: artist.artworkUrl,
      raw: {'artist': true},
    );
    Navigator.push(
      context,
      QSlidePageRoute(
        builder: (_) => OnlineSongListPage(sheet: sheet, artist: artist),
      ),
    );
  }

  String _sheetKey(OnlinePlaylist s) => '${s.sourceId}:${s.onlineId}';

  Future<void> _loadJoined() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('online_joined_sheets');
    if (raw == null) return;
    try {
      // 逐条隔离（#8）：一条坏记录不清空全表；有丢弃时
      // 原文隔离到备份键，后续保存覆盖正键也不丢坏数据。
      final parsed = parseJoinedSheets(raw);
      _joined = parsed.joined;
      if (parsed.dropped > 0) {
        AppLog.warn(
          'joined sheets dropped ${parsed.dropped} bad entries, quarantined',
        );
        if (!prefs.containsKey('online_joined_sheets.corrupt')) {
          await prefs.setString('online_joined_sheets.corrupt', raw);
        }
      }
    } catch (_) {
      // 整表解析不了：隔离原文且本会话不覆盖正键
      // （_joined 保持空但保存被 _joinedLoadFailed 拦住）。
      _joinedLoadFailed = true;
      if (!prefs.containsKey('online_joined_sheets.corrupt')) {
        await prefs.setString('online_joined_sheets.corrupt', raw);
      }
    }
  }

  bool _joinedLoadFailed = false;

  Future<void> _saveJoined() async {
    if (_joinedLoadFailed) {
      throw StateError('joined sheets load failed, save blocked');
    }
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString('online_joined_sheets', jsonEncode(_joined))) {
      throw StateError('joined sheets save failed');
    }
  }

  /// 已加入记录对应的主页歌单是否还活着：歌单被删
  /// 后记录还在，但不能再当「已加入」挡住重新加入。
  bool _joinedAlive(String joinKey) {
    final info = _joined[joinKey];
    return info != null &&
        PlaylistService.byId(info['playlistId'] ?? '') != null;
  }

  /// 在线歌单加入主页歌单列表：变普通歌单，点播走音源解析。
  /// 已加入但主页歌单已删的，允许重新加入覆盖旧记录。
  Future<void> _joinSheet(OnlinePlaylist sheet) async {
    final joinKey = _sheetKey(sheet);
    if (_joinedAlive(joinKey)) {
      qSnack(context, '已在主页歌单列表');
      return;
    }
    if (!_joiningKeys.add(joinKey)) return;
    final previous = _joined[joinKey];
    String? createdId;
    try {
      final pulled = await OnlineService.sheetSongsAll(sheet);
      final songs = pulled.items;
      if (songs.isEmpty) throw const OnlineException('歌单没有歌曲');
      // 歌单封面一并落盘：歌单自身封面优先，缺失借首曲封面。
      final coverUrl =
          (sheet.artworkUrl != null && sheet.artworkUrl!.isNotEmpty)
          ? sheet.artworkUrl
          : songs
                .map((s) => s.artworkUrl)
                .firstWhere(
                  (u) => u != null && u.isNotEmpty,
                  orElse: () => null,
                );
      final playlist = await PlaylistService.create(
        sheet.title,
        artworkUrl: coverUrl,
      );
      if (playlist == null) throw const OnlineException('新建歌单失败，未保存，请重试');
      createdId = playlist.id;
      final addedCount = await PlaylistService.addSongs(playlist.id, [
        for (final s in songs) s.toSongFile(),
      ]);
      // 歌曲非空却一首没加进去：落盘失败，走下方回滚，
      // 不登记已加入、不报加入成功。
      if (addedCount == 0) {
        throw const OnlineException('加入失败，未保存，请重试');
      }
      _joined[_sheetKey(sheet)] = {
        'playlistId': playlist.id,
        'title': sheet.title,
        'sourceId': sheet.sourceId,
        'onlineId': sheet.onlineId,
        if (coverUrl != null && coverUrl.isNotEmpty) 'artworkUrl': coverUrl,
      };
      await _saveJoined();
      if (mounted) {
        setState(() {});
        qSnack(
          context,
          pulled.complete
              ? '已加入主页歌单「${sheet.title}」，共 $addedCount 首'
              : '已加入主页歌单「${sheet.title}」，只拉到前 ${songs.length} 首，后面的没拉完，已加入 $addedCount 首',
        );
      }
    } catch (e) {
      // 中途失败回滚刚建的歌单；旧的已删记录恢复，
      // 还能重试重新加入，不被一次失败抹掉。
      if (previous != null) {
        _joined[joinKey] = previous;
      } else {
        _joined.remove(joinKey);
      }
      if (createdId != null) {
        try {
          await PlaylistService.delete(createdId);
        } catch (_) {}
      }
      if (mounted) {
        qSnack(context, e is OnlineException ? e.message : '加入失败');
      }
    } finally {
      _joiningKeys.remove(joinKey);
    }
  }

  /// 同步已加入歌单：拉最新歌曲，缺的补进主页歌单。
  Future<void> _syncJoined(Map<String, String> info) async {
    final syncKey = info['playlistId'] ?? '';
    if (!_syncingKeys.add(syncKey)) return;
    try {
      if (PlaylistService.byId(syncKey) == null) {
        if (mounted) qSnack(context, '主页歌单已删除，可重新加入');
        return;
      }
      final sheet = OnlinePlaylist(
        sourceId: info['sourceId']!,
        sourceName: '',
        onlineId: info['onlineId']!,
        title: info['title'] ?? '',
        artworkUrl: info['artworkUrl'],
      );
      final pulled = await OnlineService.sheetSongsAll(sheet);
      final songs = pulled.items;
      if (songs.isEmpty) {
        throw const OnlineException('同步没拉到歌曲，请稍后再试');
      }
      final files = [for (final s in songs) s.toSongFile()];
      final existing = {
        for (final e
            in PlaylistService.byId(info['playlistId']!)?.entries ??
                const <PlaylistEntry>[])
          e.path,
      };
      final freshCount = files
          .map((f) => f.path)
          .toSet()
          .difference(existing)
          .length;
      final added = await PlaylistService.addSongs(info['playlistId']!, files);
      if (freshCount > 0 && added <= 0) {
        throw const OnlineException('同步保存失败，请稍后再试');
      }
      // 同步时自愈补封面：已记录封面优先，缺失借首曲封面。
      final coverUrl =
          (info['artworkUrl'] != null && info['artworkUrl']!.isNotEmpty)
          ? info['artworkUrl']
          : songs
                .map((s) => s.artworkUrl)
                .firstWhere(
                  (u) => u != null && u.isNotEmpty,
                  orElse: () => null,
                );
      if (coverUrl != null && coverUrl.isNotEmpty) {
        await PlaylistService.setArtworkUrl(info['playlistId']!, coverUrl);
        if (info['artworkUrl'] != coverUrl) {
          info['artworkUrl'] = coverUrl;
          try {
            await _saveJoined();
          } catch (_) {
            // 封面记录没存上不影响已同步的歌曲，
            // 下次同步会再补，不把成功报成失败。
          }
        }
      } else {
        await PlaylistService.healArtworkUrl(info['playlistId']!);
      }
      if (mounted) {
        qSnack(
          context,
          !pulled.complete
              ? '只拉到前 ${songs.length} 首，后面的没拉完'
                    '${added > 0 ? '，已同步新增 $added 首' : ''}'
              : added > 0
              ? '同步新增 $added 首'
              : '已是最新',
        );
      }
    } catch (e) {
      if (mounted) {
        qSnack(context, e is OnlineException ? e.message : '同步失败');
      }
    } finally {
      _syncingKeys.remove(syncKey);
    }
  }

  Future<void> _removeJoined(String key) async {
    final previous = _joined[key];
    setState(() => _joined.remove(key));
    try {
      await _saveJoined();
    } catch (_) {
      if (previous != null && mounted) {
        setState(() => _joined[key] = previous);
      }
      if (mounted) qSnack(context, '移除记录保存失败，记录仍保留');
    }
  }

  /// 完整一体底栏占位（与曲库同公式）：列表底部留白
  /// 与搜索浮钮位置都按它算，不写死像素。
  double get _dockInset =>
      MediaQuery.paddingOf(context).bottom +
      QTokens.dockCardHeightPlaying +
      QTokens.dockBottomMargin +
      14;

  // ---------- 界面 ----------

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final hasEnabled = OnlineService.enabledSources.isNotEmpty;
    // 系统返回：搜索开着先退搜索，否则回本地（与边栏
    // 点本地歌单同一去向），不设返回入口。整页不被
    // 键盘顶起由外壳 Scaffold 保证（与曲库一致），
    // 搜索框自己贴键盘升起。
    // 返回键单一仲裁在外壳（#16）：本页不再挂 PopScope，
    // 免得与曲库 PopScope 同一次返回双触发。
    return ColoredBox(
      color: t.page,
      child: Stack(
        children: [
          SafeArea(
            bottom: false,
            child: Stack(
              children: [
                Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 20, 12, 8),
                      child: SizedBox(
                        height: 44,
                        child: Row(
                          children: [
                            Text('在线', style: t.pageTitle),
                            const SizedBox(width: 12),
                            if (_tab < 4)
                              QDropdown<String>(
                                value: _platform,
                                options: {
                                  for (final p in builtinPlatformKeys)
                                    p: builtinPlatformLabel(p),
                                },
                                onChanged: _setPlatform,
                              ),
                          ],
                        ),
                      ),
                    ),
                    // 标签栏背景框与曲库完全同款：外边距
                    // 12/0/12/10、内衬 4、accentSofter 底、
                    // 全圆角，胶囊 card 色高 38 同一组件。
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                      child: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          color: t.accentSofter,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: QElasticTabs(
                          labels: _tabs,
                          index: _tab,
                          capsuleColor: t.card,
                          height: 38,
                          onChanged: _setTab,
                        ),
                      ),
                    ),
                    Expanded(
                      // 结果就在当前标签页列表里出现，动画套曲库同款：
                      // 内容滑入过渡 + 搜索面板 260ms 淡入淡出。
                      child: QTabContentTransition(
                        switchKey: '$_tab',
                        direction: 1,
                        child: !hasEnabled && _tab != 4
                            ? QEmpty(
                                '还没有启用的音源插件\n到「音源」标签启用或导入后，这里会出现内容',
                                icon: QIcons.online,
                                actionLabel: '去启用',
                                onAction: () => _setTab(4),
                              )
                            : _tabBody(t),
                      ),
                    ),
                  ],
                ),
                if (_tab < 3 && hasEnabled)
                  Positioned(
                    right: 48,
                    bottom: _dockInset + 12,
                    child: AnimatedOpacity(
                      opacity: _searchOpen ? 0 : 1,
                      duration: const Duration(milliseconds: 260),
                      curve: Curves.easeOutCubic,
                      child: IgnorePointer(
                        ignoring: _searchOpen,
                        child: Semantics(
                          button: true,
                          label: '搜索',
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: _openSearch,
                            child: Container(
                              width: 52,
                              height: 52,
                              decoration: BoxDecoration(
                                color: t.card,
                                shape: BoxShape.circle,
                                border: Border.all(color: t.divider),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.12),
                                    blurRadius: 18,
                                    offset: const Offset(0, 6),
                                  ),
                                ],
                              ),
                              child: Icon(
                                QIcons.search,
                                size: 26,
                                color: t.muted,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          // 搜索面板与曲库同款：整页覆盖含状态栏区域，
          // 顶部悬浮玻璃标签（歌曲/歌手/歌单），列表只在
          // 标签下方滚动裁切，底部搜索框同组件同公式，
          // 外壳底栏同步下沉只露播放行。
          if (_searchOpen && hasEnabled) _searchPanel(t),
        ],
      ),
    );
  }

  Widget _tabBody(QTokens t) {
    if (_tab == 4) return const SourceManageBody();
    if (_browseLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    final error = _browseError[_cacheKey];
    if (error != null) {
      return QEmpty(
        error,
        icon: QIcons.online,
        actionLabel: '重试',
        onAction: () => _loadBrowse(force: true),
      );
    }
    switch (_tab) {
      case 0:
        final songs = _hotCache[_platform] ?? const <OnlineSong>[];
        return _songList(t, '热门歌曲', songs);
      case 1:
        return _sheetList(
          t,
          _sheetCache[_platform] ?? const [],
          // mg 无推荐歌单接口，榜单聚合如实标注。
          title: _platform == 'mg' ? '榜单聚合' : '推荐歌单',
        );
      case 2:
        return _artistList(
          t,
          _artistCache[_platform] ?? const [],
          // kw/mg 无热门歌手接口，榜单聚合如实标注。
          title: (_platform == 'kw' || _platform == 'mg') ? '榜单聚合歌手' : '热门歌手',
        );
      default:
        final hot = _rankCache['$_platform:hot'] ?? const <OnlineSong>[];
        final fresh = _rankCache['$_platform:new'] ?? const <OnlineSong>[];
        return CustomScrollView(
          slivers: [
            const SliverToBoxAdapter(child: SizedBox(height: 4)),
            ..._rankSectionSlivers(t, '热歌榜', hot),
            const SliverToBoxAdapter(child: SizedBox(height: 14)),
            ..._rankSectionSlivers(t, '新歌榜', fresh),
            SliverToBoxAdapter(child: SizedBox(height: _dockInset)),
          ],
        );
    }
  }

  /// 分组标题 sliver：左右 16 与卡片对齐（原 ListView
  /// 横向内边距），标题自身内边距不变。
  Widget _sectionSliver(String title) => SliverPadding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    sliver: SliverToBoxAdapter(child: QSection(title)),
  );

  /// 单榜分区（#1）：空榜不画空白卡，给失败说明与重试，
  /// 点重试强制重拉两榜；非空走懒加载 sliver 保掉帧修复。
  List<Widget> _rankSectionSlivers(QTokens t, String title, List<OnlineSong> songs) {
    return [
      _sectionSliver(title),
      if (songs.isEmpty)
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          sliver: SliverToBoxAdapter(
            child: QCard(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 18,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '$title加载失败',
                        style: TextStyle(color: t.muted, fontSize: 14),
                      ),
                    ),
                    QButton(
                      label: '重试',
                      secondary: true,
                      compact: true,
                      onTap: () => _loadBrowse(force: true),
                    ),
                  ],
                ),
              ),
            ),
          ),
        )
      else
        OnlineLazyCardSliver(
          itemCount: songs.length,
          itemBuilder: (context, i) => OnlineSongRow(
            song: songs[i],
            rank: i + 1,
            onTap: () => _playSongs(songs, i),
          ),
        ),
    ];
  }

  Widget _songList(QTokens t, String title, List<OnlineSong> songs) {
    if (songs.isEmpty) {
      return QEmpty(
        '暂时没有歌曲',
        icon: QIcons.music,
        actionLabel: '重试',
        onAction: () => _loadBrowse(force: true),
      );
    }
    return CustomScrollView(
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: 4)),
        _sectionSliver(title),
        OnlineLazyCardSliver(
          itemCount: songs.length,
          itemBuilder: (context, i) =>
              OnlineSongRow(song: songs[i], onTap: () => _playSongs(songs, i)),
        ),
        SliverToBoxAdapter(child: SizedBox(height: _dockInset)),
      ],
    );
  }

  Widget _sheetRow(QTokens t, OnlinePlaylist sheet, {String highlight = ''}) {
    // 菜单锚定这一行（Builder 的 context），不能用整页
    // context，否则菜单会按整屏算位置跑到右上压状态栏。
    return Builder(
      builder: (rowContext) => QRow(
        leading: OnlineCover(artworkUrl: sheet.artworkUrl, size: 44),
        title: sheet.title,
        subtitle: [
          sheet.sourceName,
          if (sheet.songCount != null && sheet.songCount! > 0)
            '${sheet.songCount}首',
          if (sheet.playCount != null)
            '${formatPlayCount(sheet.playCount!)}次播放',
        ].join(' · '),
        trailing: IconButton(
          icon: Icon(QIcons.moreVertical, size: 20, color: t.muted),
          tooltip: '歌单操作',
          onPressed: () => _sheetMenu(rowContext, sheet),
        ),
        highlightQuery: highlight,
        onTap: () {
          if (highlight.isNotEmpty) _recordSearch(_query);
          _openSheet(sheet);
        },
        onLongPress: () => _sheetMenu(rowContext, sheet),
      ),
    );
  }

  Future<void> _sheetMenu(
    BuildContext anchorContext,
    OnlinePlaylist sheet,
  ) async {
    final joinKey = _sheetKey(sheet);
    final joined = _joinedAlive(joinKey);
    final deadRecord = !joined && _joined.containsKey(joinKey);
    final action = await qShowMenu<String>(
      anchorContext,
      items: [
        const QMenuItem('open', '打开歌单'),
        QMenuItem(
          'join',
          joined
              ? '已加入主页歌单'
              : deadRecord
              ? '重新加入主页歌单'
              : '加入主页歌单',
        ),
      ],
    );
    if (!mounted) return;
    if (action == 'open') _openSheet(sheet);
    if (action == 'join') _joinSheet(sheet);
  }

  Widget _sheetList(
    QTokens t,
    List<OnlinePlaylist> sheets, {
    String title = '推荐歌单',
  }) {
    final joined = _joined.entries.toList();
    return CustomScrollView(
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: 4)),
        _sectionSliver(title),
        if (sheets.isEmpty)
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            sliver: SliverToBoxAdapter(
              child: QEmpty(
                '暂时没有推荐歌单',
                icon: QIcons.playlist,
                compact: true,
                actionLabel: '重试',
                onAction: () => _loadBrowse(force: true),
              ),
            ),
          )
        else
          OnlineLazyCardSliver(
            itemCount: sheets.length,
            itemBuilder: (context, i) => _sheetRow(t, sheets[i]),
          ),
        if (joined.isNotEmpty) ...[
          const SliverToBoxAdapter(child: SizedBox(height: 14)),
          _sectionSliver('已加入主页'),
          OnlineLazyCardSliver(
            itemCount: joined.length,
            itemBuilder: (context, i) => _joinedRow(joined[i]),
          ),
        ],
        SliverToBoxAdapter(child: SizedBox(height: _dockInset)),
      ],
    );
  }

  Widget _joinedRow(MapEntry<String, Map<String, String>> entry) {
    final info = entry.value;
    final playlist = PlaylistService.byId(info['playlistId'] ?? '');
    final alive = playlist != null;
    return QRow(
      leading: QArtworkCover(
        artworkUrl: playlist?.effectiveArtworkUrl ?? info['artworkUrl'],
        size: 44,
      ),
      title: info['title'] ?? '',
      subtitle: alive ? '主页歌单 · 可同步更新' : '主页歌单已删除',
      trailing: alive
          ? QButton(
              label: '同步',
              secondary: true,
              compact: true,
              onTap: () => _syncJoined(info),
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                QButton(
                  label: '重新加入',
                  secondary: true,
                  compact: true,
                  onTap: () => _joinSheet(
                    OnlinePlaylist(
                      sourceId: info['sourceId'] ?? '',
                      sourceName: '',
                      onlineId: info['onlineId'] ?? '',
                      title: info['title'] ?? '',
                      artworkUrl: info['artworkUrl'],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                QButton(
                  label: '移除',
                  secondary: true,
                  compact: true,
                  onTap: () => _removeJoined(entry.key),
                ),
              ],
            ),
    );
  }

  Widget _artistList(
    QTokens t,
    List<OnlineArtist> artists, {
    String title = '热门歌手',
    String highlight = '',
  }) {
    if (artists.isEmpty) {
      return QEmpty(
        '暂时没有歌手',
        icon: QIcons.artist,
        actionLabel: '重试',
        onAction: () => _loadBrowse(force: true),
      );
    }
    return CustomScrollView(
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: 4)),
        _sectionSliver(title),
        OnlineLazyCardSliver(
          itemCount: artists.length,
          itemBuilder: (context, i) {
            final a = artists[i];
            return QRow(
              leading: ClipOval(
                child: OnlineCover(artworkUrl: a.artworkUrl, size: 44),
              ),
              title: a.name,
              subtitle: [
                a.sourceName,
                if (a.songCount != null && a.songCount! > 0) '${a.songCount}首',
              ].join(' · '),
              trailing: const QChevron(),
              highlightQuery: highlight,
              onTap: () {
                if (highlight.isNotEmpty) _recordSearch(_query);
                _openArtist(a);
              },
            );
          },
        ),
        SliverToBoxAdapter(child: SizedBox(height: _dockInset)),
      ],
    );
  }

  /// 搜索顶部悬浮玻璃层（与曲库同款）：半透明高斯
  /// 模糊，列表视口裁切在标签栏下方。
  Widget _searchGlass(QTokens t, {required Widget child}) {
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(26),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: t.dark ? 0.28 : 0.10),
            blurRadius: 24,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(26),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: ColoredBox(
            color: t.card.withValues(alpha: t.dark ? 0.72 : 0.78),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 6, 6, 6),
              child: child,
            ),
          ),
        ),
      ),
    );
  }

  /// 搜索面板（全面套曲库搜索逻辑）：顶部标签歌曲/
  /// 歌手/歌单带命中数，空输入最近搜索+我喜欢，
  /// 命中高亮，点歌留在搜索页，返回先退搜索，
  /// 底部搜索框同组件同位置公式、底栏下沉。
  /// 在线特有：聚合五平台、平台小标记、网络防抖。
  Widget _searchPanel(QTokens t) {
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final restBottom = QTokens.dockBottomMargin + QTokens.dockPlayHeight + 10;
    final barBottom = _searchClosing
        ? restBottom
        : (keyboard + 10 > restBottom ? keyboard + 10 : restBottom);
    final query = _query.trim();
    final hasResults = query.isNotEmpty && _resultQuery == query;
    final counts = <int?>[
      if (!hasResults) ...[
        null,
        null,
        null,
      ] else ...[
        _aggSongs.length,
        _aggArtists.length,
        _aggSheets.length,
      ],
    ];
    const labels = ['歌曲', '歌手', '歌单'];

    List<Widget> tabChildren() {
      if (query.isEmpty) {
        // 空输入（与曲库同）：歌曲标签显示最近搜索 +
        // 我喜欢快捷；歌手/歌单在线无全量列表可列，
        // 给输入提示（曲库能列全部分组，在线做不到）。
        if (_searchTab != 0) {
          return [
            SizedBox(
              height: MediaQuery.sizeOf(context).height * 0.35,
              child: QEmpty(
                _searchTab == 1 ? '输入歌手名搜索' : '输入歌单名搜索',
                icon: QIcons.search,
              ),
            ),
          ];
        }
        final favorites = PlaylistService.favorites.entries;
        return [
          if (_recentSearches.isNotEmpty) ...[
            Row(
              children: [
                const Expanded(child: QSection('最近搜索')),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _clearRecentSearches,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(8, 18, 12, 6),
                    child: Text(
                      '清空',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: t.muted,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final r in _recentSearches)
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        _searchController.text = r;
                        _searchController.selection = TextSelection.collapsed(
                          offset: r.length,
                        );
                        _onQueryChanged(r);
                        _searchDebounce?.cancel();
                        _runSearch(r);
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: t.accentSofter,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          r,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: t.text,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
          if (favorites.isNotEmpty) ...[
            const QSection('我喜欢'),
            QCard(
              child: Column(
                children: [
                  for (final e in favorites.take(20))
                    QRow(
                      leading: e.artworkUrl != null && e.artworkUrl!.isNotEmpty
                          ? OnlineCover(artworkUrl: e.artworkUrl, size: 44)
                          : const QIconTile(QIcons.music),
                      title: e.displayTitle,
                      subtitle: e.subtitle,
                      onTap: () async {
                        try {
                          await PlayerService.instance.insertAndPlay(
                            e.toSongFile(),
                          );
                        } catch (_) {
                          if (mounted) qSnack(context, '无法播放这首歌');
                        }
                        if (mounted) setState(() {});
                      },
                    ),
                ],
              ),
            ),
          ],
          if (_recentSearches.isEmpty && favorites.isEmpty)
            SizedBox(
              height: MediaQuery.sizeOf(context).height * 0.35,
              child: const QEmpty('输入歌名、歌手或歌单', icon: QIcons.search),
            ),
        ];
      }
      if (_searching || !hasResults) {
        return [
          SizedBox(
            height: MediaQuery.sizeOf(context).height * 0.35,
            child: const Center(child: CircularProgressIndicator()),
          ),
        ];
      }
      final tabError = _searchErrors[_searchTab];
      final tabEmpty = switch (_searchTab) {
        1 => _aggArtists.isEmpty,
        2 => _aggSheets.isEmpty,
        _ => _aggSongs.isEmpty,
      };
      if (tabError != null && tabEmpty) {
        return [
          SizedBox(
            height: MediaQuery.sizeOf(context).height * 0.35,
            child: QEmpty(
              tabError,
              icon: QIcons.warning,
              actionLabel: '重试',
              onAction: () => _runSearch(query),
            ),
          ),
        ];
      }
      switch (_searchTab) {
        case 1:
          if (_aggArtists.isEmpty) {
            return [
              SizedBox(
                height: MediaQuery.sizeOf(context).height * 0.35,
                child: QEmpty(
                  _searchPartials[_searchTab].isEmpty
                      ? '没有找到相关歌手'
                      : '部分平台搜索失败，暂时没有找到相关歌手',
                  icon: QIcons.search,
                  actionLabel: _searchPartials[_searchTab].isEmpty
                      ? null
                      : '重试',
                  onAction: _searchPartials[_searchTab].isEmpty
                      ? null
                      : () => _runSearch(query),
                ),
              ),
            ];
          }
          return [
            QCard(
              child: Column(
                children: [
                  for (final a in _aggArtists)
                    QRow(
                      leading: ClipOval(
                        child: OnlineCover(artworkUrl: a.artworkUrl, size: 44),
                      ),
                      title: a.name,
                      subtitle: [
                        a.sourceName,
                        if (a.songCount != null && a.songCount! > 0)
                          '${a.songCount}首',
                      ].join(' · '),
                      trailing: const QChevron(),
                      highlightQuery: query,
                      onTap: () {
                        _recordSearch(query);
                        _openArtist(a);
                      },
                    ),
                ],
              ),
            ),
          ];
        case 2:
          if (_aggSheets.isEmpty) {
            return [
              SizedBox(
                height: MediaQuery.sizeOf(context).height * 0.35,
                child: QEmpty(
                  _searchPartials[_searchTab].isEmpty
                      ? '没有找到相关歌单'
                      : '部分平台搜索失败，暂时没有找到相关歌单',
                  icon: QIcons.search,
                  actionLabel: _searchPartials[_searchTab].isEmpty
                      ? null
                      : '重试',
                  onAction: _searchPartials[_searchTab].isEmpty
                      ? null
                      : () => _runSearch(query),
                ),
              ),
            ];
          }
          return [
            QCard(
              child: Column(
                children: [
                  for (final sh in _aggSheets)
                    _sheetRow(t, sh, highlight: query),
                ],
              ),
            ),
          ];
        default:
          if (_aggSongs.isEmpty) {
            return [
              SizedBox(
                height: MediaQuery.sizeOf(context).height * 0.35,
                child: QEmpty(
                  _searchPartials[_searchTab].isEmpty
                      ? '没有找到相关歌曲'
                      : '部分平台搜索失败，暂时没有找到相关歌曲',
                  icon: QIcons.search,
                  actionLabel: _searchPartials[_searchTab].isEmpty
                      ? null
                      : '重试',
                  onAction: _searchPartials[_searchTab].isEmpty
                      ? null
                      : () => _runSearch(query),
                ),
              ),
            ];
          }
          final songs = [for (final a in _aggSongs) withAlternatives(a)];
          return [
            QCard(
              child: Column(
                children: [
                  for (var i = 0; i < songs.length; i++)
                    OnlineSongRow(
                      song: songs[i],
                      highlightQuery: query,
                      onTap: () => _playSearchSong(songs[i]),
                    ),
                ],
              ),
            ),
          ];
      }
    }

    return Positioned.fill(
      child: AnimatedOpacity(
        opacity: (_searchClosing || _searchEntering) ? 0 : 1,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
        child: Stack(
          children: [
            Positioned.fill(
              child: Container(
                color: t.card,
                // 列表视口从标签栏下方开始并在此裁切，
                // 面板背景铺满状态栏区域，内容避开状态栏。
                child: Padding(
                  padding: EdgeInsets.only(
                    top: MediaQuery.paddingOf(context).top + 12 + 52,
                  ),
                  child: QTabContentTransition(
                    switchKey: _searchTab,
                    direction: _searchTabDirection,
                    child: ListView(
                      padding: EdgeInsets.fromLTRB(8, 8, 8, barBottom + 84),
                      children: tabChildren(),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: MediaQuery.paddingOf(context).top + 12,
              left: 12,
              right: 12,
              child: _searchGlass(
                t,
                child: QElasticTabs(
                  labels: [
                    for (var i = 0; i < labels.length; i++)
                      counts[i] == null
                          ? labels[i]
                          : '${labels[i]} ${counts[i]}',
                  ],
                  index: _searchTab,
                  capsuleColor: t.accentSofter,
                  height: 40,
                  fontSize: 15,
                  onChanged: (i) => setState(() {
                    _searchTabDirection = i >= _searchTab ? 1 : -1;
                    _searchTab = i;
                  }),
                ),
              ),
            ),
            QBottomSearchBar(
              hint: '搜索歌曲、歌手、歌单',
              controller: _searchController,
              focusNode: _searchFocus,
              closing: _searchClosing,
              restBottom: restBottom,
              onChanged: _onQueryChanged,
              onSubmitted: (v) {
                _recordSearch(v);
                final q = v.trim();
                if (q.isNotEmpty) {
                  _searchDebounce?.cancel();
                  _runSearch(q);
                }
              },
              onCancel: _closeSearch,
            ),
          ],
        ),
      ),
    );
  }
}

/// 懒加载分组卡片（sliver）：外观与 QCard 一致（30 圆角、
/// 卡面色、同款阴影、11 内边距、左右 16 页边距），但行走
/// SliverList.builder 只构建可见与预取范围内的行。原先
/// ListView+QCard+Column 同帧全量构建所有行与封面，切标签
/// 时整表构建加封面解码挤在一帧掉帧。DecoratedSliver 的
/// 装饰按整段滚动范围绘制，圆角与阴影只出现在卡片真首尾，
/// 滚动中途不冒假圆角。
class OnlineLazyCardSliver extends StatelessWidget {
  const OnlineLazyCardSliver({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
    this.footer,
  });
  final int itemCount;
  final Widget Function(BuildContext context, int index) itemBuilder;

  /// 卡片内尾部（如加载更多按钮）：作为最后一行懒构建，
  /// 滚到底才出现，不随整表提前构建。
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      sliver: DecoratedSliver(
        decoration: BoxDecoration(
          color: t.card,
          borderRadius: BorderRadius.circular(QTokens.cardRadius),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: t.dark ? 0.25 : 0.045),
              blurRadius: 28,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        sliver: SliverPadding(
          padding: const EdgeInsets.all(11),
          sliver: SliverList.builder(
            itemCount: itemCount + (footer == null ? 0 : 1),
            itemBuilder: (context, i) =>
                i < itemCount ? itemBuilder(context, i) : footer!,
          ),
        ),
      ),
    );
  }
}

/// 在线封面图：共用 QArtworkCover（下载缓存/失败重试）。
class OnlineCover extends StatelessWidget {
  const OnlineCover({super.key, required this.artworkUrl, this.size = 54});
  final String? artworkUrl;
  final double size;

  @override
  Widget build(BuildContext context) =>
      QArtworkCover(artworkUrl: artworkUrl, size: size);
}

/// 在线歌曲行：封面/歌名/歌手，排行榜带名次；
/// 行尾收藏心与加入歌单，在线歌与本地歌同口径进收藏/歌单。
class OnlineSongRow extends StatelessWidget {
  const OnlineSongRow({
    super.key,
    required this.song,
    required this.onTap,
    this.rank,
    this.badge,
    this.highlightQuery = '',
  });
  final OnlineSong song;
  final VoidCallback onTap;
  final int? rank;

  /// 额外标注（如链接导入预览的「本地已有」）。
  final String? badge;

  /// 搜索命中高亮词（搜索结果行传，浏览行不传）。
  final String highlightQuery;

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final songFile = song.toSongFile();
    return ValueListenableBuilder<List<Playlist>>(
      valueListenable: PlaylistService.playlists,
      builder: (context, _, _) {
        final fav = PlaylistService.isFavorite(songFile.path);
        // 菜单锚点用条目自身的 Builder context，与
        // 在线歌单行同口径（传整页 context 位置全错）。
        return Builder(
          builder: (rowContext) => QRow(
            leading: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (rank != null)
                  SizedBox(
                    width: 28,
                    child: Text(
                      '$rank',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: rank! <= 3 ? 17 : 15,
                        fontWeight: FontWeight.w900,
                        color: rank! <= 3 ? t.primary : t.muted,
                      ),
                    ),
                  ),
                OnlineCover(artworkUrl: song.artworkUrl, size: 44),
              ],
            ),
            title: song.title,
            subtitle: [
              if (song.artist.isNotEmpty) song.artist,
              if (song.album.isNotEmpty) song.album,
            ].join(' · '),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (badge != null) ...[
                  QBadge(badge!),
                  const SizedBox(width: 4),
                ],
                IconButton(
                  icon: Icon(QIcons.moreVertical, size: 20, color: t.muted),
                  tooltip: '歌曲操作',
                  onPressed: () => _menu(rowContext, fav),
                ),
              ],
            ),
            highlightQuery: highlightQuery,
            onTap: onTap,
            onLongPress: () => _menu(rowContext, fav),
          ),
        );
      },
    );
  }

  Future<void> _menu(BuildContext context, bool fav) async {
    final songFile = song.toSongFile();
    final action = await qShowMenu<String>(
      context,
      items: [
        const QMenuItem('play', '播放'),
        const QMenuItem('playlist', '加入主页歌单'),
        QMenuItem('fav', fav ? '取消收藏' : '收藏'),
        const QMenuItem('download', '下载到本地'),
        const QMenuItem('source', '查看来源'),
      ],
    );
    if (!context.mounted || action == null) return;
    switch (action) {
      case 'play':
        onTap();
      case 'playlist':
        showAddToPlaylistSheet(context, songFile);
      case 'fav':
        final result = await PlaylistService.toggleFavorite(songFile);
        if (context.mounted) {
          qSnack(context, switch (result) {
            PlaylistToggleResult.added => '已收藏到「我喜欢」',
            PlaylistToggleResult.removed => '已取消收藏',
            PlaylistToggleResult.failed => '收藏操作失败，未保存，请重试',
          });
        }
      case 'download':
        qSnack(context, '开始下载「${song.title}」');
        var lastPercent = -1;
        try {
          final where = await OnlineService.downloadSong(
            songFile,
            onProgress: (received, total) {
              if (!context.mounted) return;
              if (total <= 0) {
                // 总长未知：每满 1MB 报一次已下载量。
                final mb = received ~/ (1024 * 1024);
                if (mb <= lastPercent) return;
                lastPercent = mb;
                qSnack(context, '正在下载「${song.title}」已下载 $mb MB');
                return;
              }
              final percent = received * 100 ~/ total;
              // 每 10% 更新一次提示，不刷屏。
              if (percent < lastPercent + 10 && percent < 100) return;
              lastPercent = percent;
              qSnack(context, '正在下载「${song.title}」$percent%');
            },
          );
          if (context.mounted) qSnack(context, '已下载到 $where');
        } catch (e) {
          if (context.mounted) {
            qSnack(context, e is OnlineException ? e.message : '下载失败');
          }
        }
      case 'source':
        qSnack(context, '来源：${song.sourceName}');
    }
  }
}

/// 在线歌单/排行榜详情：歌曲列表下钻，点歌整单进队列。
class OnlineSongListPage extends StatefulWidget {
  const OnlineSongListPage({
    super.key,
    required this.sheet,
    this.isTopList = false,
    this.artist,
  });
  final OnlinePlaylist sheet;
  final bool isTopList;
  final OnlineArtist? artist;

  @override
  State<OnlineSongListPage> createState() => _OnlineSongListPageState();
}

class _OnlineSongListPageState extends State<OnlineSongListPage> {
  List<OnlineSong> _songs = const [];
  bool _loading = true;
  bool _loadingMore = false;
  bool _isEnd = true;
  int _page = 1;
  String? _error;
  String? _loadMoreError;
  bool _complete = true;
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    _load(page: 1);
  }

  Future<void> _load({required int page}) async {
    if (page > 1 && _loadingMore) return;
    final seq = ++_loadSeq;
    setState(() {
      if (page == 1) {
        _loading = true;
      } else {
        _loadingMore = true;
      }
      _error = null;
      _loadMoreError = null;
    });
    try {
      final result = widget.artist != null
          ? OnlinePage(
              items: await OnlineService.browseArtistSongs(widget.artist!),
              isEnd: true,
            )
          : widget.isTopList
          ? await OnlineService.topListSongs(widget.sheet, page: page)
          : await OnlineService.sheetSongs(widget.sheet, page: page);
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _songs = page == 1 ? result.items : [..._songs, ...result.items];
        _isEnd = result.isEnd;
        _complete = result.complete;
        _page = page;
        _loading = false;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _loading = false;
        _loadingMore = false;
        // 分页失败保留已加载列表，只在底部报错重试；
        // 首屏失败才整表错误页。
        if (page > 1 && _songs.isNotEmpty) {
          _loadMoreError = e is OnlineException ? e.message : '加载更多失败';
        } else {
          _error = e is OnlineException ? e.message : '加载失败';
        }
      });
    }
  }

  Future<void> _play(int index) async {
    try {
      await PlayerService.instance.playQueue([
        for (final s in _songs) s.toSongFile(),
      ], index);
    } catch (e) {
      if (mounted) {
        qSnack(context, e is OnlineException ? e.message : '无法播放');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final sheet = widget.sheet;
    return QPage(
      title: sheet.title,
      bottom: Padding(
        padding: EdgeInsets.fromLTRB(
          QTokens.dockHorizontalMargin,
          8,
          QTokens.dockHorizontalMargin,
          MediaQuery.paddingOf(context).bottom + QTokens.dockBottomMargin,
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: t.card,
            borderRadius: BorderRadius.circular(QTokens.dockRadius),
            border: Border.all(color: t.divider),
          ),
          child: const QMiniPlayer(),
        ),
      ),
      child: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? QEmpty(
              _error!,
              icon: QIcons.warning,
              actionLabel: '重试',
              onAction: () => _load(page: 1),
            )
          : CustomScrollView(
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                  sliver: SliverToBoxAdapter(
                    child: Row(
                      children: [
                        OnlineCover(artworkUrl: sheet.artworkUrl, size: 84),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                [
                                  sheet.sourceName,
                                  if (sheet.playCount != null)
                                    '${formatPlayCount(sheet.playCount!)}次播放',
                                  '${_songs.length}首',
                                ].join(' · '),
                                style: t.caption,
                              ),
                              if (sheet.description.isNotEmpty) ...[
                                const SizedBox(height: 6),
                                Text(
                                  sheet.description,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: t.rowSub,
                                ),
                              ],
                              const SizedBox(height: 10),
                              QButton(
                                label: '播放全部',
                                icon: QIcons.play,
                                compact: true,
                                onTap: _songs.isEmpty ? null : () => _play(0),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SliverToBoxAdapter(child: SizedBox(height: 14)),
                if (_songs.isEmpty)
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    sliver: SliverToBoxAdapter(
                      child: QEmpty(
                        '这个歌单暂时没有歌曲',
                        icon: QIcons.music,
                        actionLabel: '重试',
                        onAction: () => _load(page: 1),
                      ),
                    ),
                  )
                else
                  OnlineLazyCardSliver(
                    itemCount: _songs.length,
                    itemBuilder: (context, i) => OnlineSongRow(
                      song: _songs[i],
                      rank: widget.isTopList ? i + 1 : null,
                      onTap: () => _play(i),
                    ),
                    footer: (!_complete && _isEnd)
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: QButton(
                              label: '只拉到前 ${_songs.length} 首，后面的没拉完，点此重试',
                              secondary: true,
                              onTap: () => _load(page: 1),
                            ),
                          )
                        : _loadMoreError != null
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: QButton(
                              label: '$_loadMoreError，点此重试',
                              secondary: true,
                              onTap: _loadingMore
                                  ? null
                                  : () => _load(page: _page + 1),
                            ),
                          )
                        : !_isEnd
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: QButton(
                              label: _loadingMore ? '加载中…' : '加载更多',
                              secondary: true,
                              onTap: _loadingMore
                                  ? null
                                  : () => _load(page: _page + 1),
                            ),
                          )
                        : null,
                  ),
                const SliverToBoxAdapter(child: SizedBox(height: 16)),
              ],
            ),
    );
  }
}

/// 歌单链接导入：粘贴链接 → 已导入插件解析 → 预览
/// （本地已有标注并对上本地文件）→ 保存为歌单。
class LinkImportPage extends StatefulWidget {
  const LinkImportPage({super.key, required this.coordinator});
  final ScanCoordinator coordinator;

  @override
  State<LinkImportPage> createState() => _LinkImportPageState();
}

class _LinkImportPageState extends State<LinkImportPage> {
  final _controller = TextEditingController();
  final _nameController = TextEditingController();
  bool _parsing = false;
  bool _saving = false;

  /// 解析代次（#24）：解析期间改链接，迟到结果不串入预览。
  int _parseSeq = 0;
  String? _error;
  bool _complete = true;
  List<OnlineSong> _songs = const [];
  List<SongFile?> _localMatches = const [];

  @override
  void dispose() {
    _controller.dispose();
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _parse() async {
    final text = _controller.text.trim();
    if (text.isEmpty) {
      qSnack(context, '先粘贴歌单链接');
      return;
    }
    final seq = ++_parseSeq;
    setState(() {
      _parsing = true;
      _error = null;
    });
    try {
      final result = await OnlineService.importSheetByLink(text);
      if (!mounted || seq != _parseSeq) return;
      if (_controller.text.trim() != text) {
        setState(() {
          _parsing = false;
          _error = '链接已变化，请重新解析';
          _songs = const [];
          _localMatches = const [];
        });
        return;
      }
      final matches = OnlineService.matchLocal(
        result.songs,
        widget.coordinator.allSongs,
      );
      setState(() {
        _songs = result.songs;
        _complete = result.complete;
        _localMatches = matches;
        _parsing = false;
        if (_nameController.text.trim().isEmpty) {
          _nameController.text = '导入歌单';
        }
      });
    } catch (e) {
      if (!mounted || seq != _parseSeq) return;
      setState(() {
        _parsing = false;
        _error = e is OnlineException ? e.message : '链接解析失败';
      });
    }
  }

  Future<void> _save() async {
    if (_songs.isEmpty || _saving || _parsing) return;
    // 快照本轮预览（#24）：保存期间再解析不串歌单。
    final songsSnapshot = _songs;
    final matchesSnapshot = _localMatches;
    final completeSnapshot = _complete;
    setState(() => _saving = true);
    try {
      final name = _nameController.text.trim().isEmpty
          ? '导入歌单'
          : _nameController.text.trim();
      final playlist = await PlaylistService.create(name);
      if (playlist == null) throw const OnlineException('新建歌单失败，未保存，请重试');
      final files = <SongFile>[
        for (var i = 0; i < songsSnapshot.length; i++)
          matchesSnapshot[i] ?? songsSnapshot[i].toSongFile(),
      ];
      final added = await PlaylistService.addSongs(playlist.id, files);
      if (added <= 0) {
        await PlaylistService.delete(playlist.id);
        throw const OnlineException('保存失败，请稍后再试');
      }
      if (!mounted) return;
      qSnack(
        context,
        completeSnapshot
            ? '已保存到歌单「${playlist.name}」，共 $added 首'
            : '已保存到歌单「${playlist.name}」，共 $added 首，只拉到一部分，后面的没拉完',
      );
      Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        qSnack(context, e is OnlineException ? e.message : '保存失败');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final localCount = _localMatches.where((e) => e != null).length;
    return QPage(
      title: '链接导入歌单',
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          QCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const QSection('歌单链接'),
                TextField(
                  controller: _controller,
                  maxLines: 3,
                  style: TextStyle(fontSize: 14, color: t.text),
                  decoration: const InputDecoration(
                    hintText: '粘贴歌单分享链接或整段分享文字',
                  ),
                ),
                const SizedBox(height: 12),
                QButton(
                  label: _parsing ? '解析中…' : '解析链接',
                  icon: QIcons.search,
                  expand: true,
                  onTap: _parsing ? null : _parse,
                ),
                const SizedBox(height: 8),
                Text(
                  OnlineService.hasResolverForPlatform('wy') ||
                          OnlineService.enabledLxSources.isNotEmpty
                      ? '歌单由平台公开接口或已导入插件解析，'
                            '播放地址仍走落雪源解析。'
                      : '歌单由平台公开接口或已导入插件解析；'
                            '没有播放解析源时导入后只能看不能播，'
                            '导入落雪源后可播放。',
                  style: t.caption,
                ),
              ],
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 14),
            QCard(child: QEmpty(_error!, icon: QIcons.warning, compact: true)),
          ],
          if (_songs.isNotEmpty) ...[
            const SizedBox(height: 14),
            QCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  QSection(
                    '预览 · ${_songs.length} 首'
                    '${localCount > 0 ? ' · 本地已有 $localCount 首' : ''}'
                    '${_complete ? '' : ' · 只拉到一部分，后面的没拉完'}',
                  ),
                  TextField(
                    controller: _nameController,
                    style: TextStyle(fontSize: 14, color: t.text),
                    decoration: const InputDecoration(hintText: '歌单名称'),
                  ),
                  const SizedBox(height: 12),
                  QButton(
                    label: _saving ? '保存中…' : '保存为歌单',
                    icon: QIcons.check,
                    expand: true,
                    onTap: _saving ? null : _save,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            QCard(
              child: Column(
                children: [
                  for (var i = 0; i < _songs.length; i++)
                    OnlineSongRow(
                      song: _songs[i],
                      badge: _localMatches[i] != null ? '本地已有' : null,
                      onTap: () async {
                        try {
                          await PlayerService.instance.playQueue([
                            for (var j = 0; j < _songs.length; j++)
                              _localMatches[j] ?? _songs[j].toSongFile(),
                          ], i);
                        } catch (e) {
                          if (context.mounted) {
                            qSnack(
                              context,
                              e is OnlineException ? e.message : '无法播放',
                            );
                          }
                        }
                      },
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 设置 → 音源：只保留导入入口，管理在在线页「音源」标签。
class SourceSettingsPage extends StatelessWidget {
  const SourceSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return QPage(
      title: '音源',
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          QCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const QSection('导入'),
                ValueListenableBuilder<List<OnlineSourceMeta>>(
                  valueListenable: OnlineService.sourcesNotifier,
                  builder: (context, sources, _) => _ImportPluginRow(
                    subtitle: sources.isEmpty
                        ? '选择插件文件（.js），导入后边栏出现「在线」，管理在在线页「音源」标签'
                        : '已导入 ${sources.length} 个（启用 '
                              '${sources.where((m) => m.enabled).length} 个），'
                              '管理在在线页「音源」标签',
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 音源管理主体（在线页「音源」标签）：已导入列表、
/// 启用/停用/删除、支持平台、导入入口。
/// 不内置、不推荐、不托管任何具体音源插件。
class SourceManageBody extends StatelessWidget {
  const SourceManageBody({super.key});

  Future<void> _editVariables(
    BuildContext context,
    OnlineSourceMeta meta,
  ) async {
    final controllers = {
      for (final v in meta.userVariables)
        v.key: TextEditingController(
          text: meta.userVariableValues[v.key] ?? '',
        ),
    };
    bool? ok;
    try {
      ok = await showDialog<bool>(
        context: context,
        builder: (c) => QDialog(
          title: Text('${meta.platform} 设置'),
          content: SizedBox(
            width: double.maxFinite,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final v in meta.userVariables) ...[
                  TextField(
                    controller: controllers[v.key],
                    decoration: InputDecoration(
                      labelText: v.name.isEmpty ? v.key : v.name,
                      hintText: v.hint,
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
              ],
            ),
          ),
          actions: [
            QButton(
              label: '取消',
              secondary: true,
              onTap: () => Navigator.pop(c, false),
            ),
            QButton(label: '保存', onTap: () => Navigator.pop(c, true)),
          ],
        ),
      );
      if (ok == true) {
        final saved = await OnlineService.setUserVariableValues(meta.id, {
          for (final e in controllers.entries) e.key: e.value.text.trim(),
        });
        if (context.mounted) {
          qSnack(context, saved ? '已保存' : '插件设置保存失败，刚才的修改未保存');
        }
      }
    } catch (_) {
      if (context.mounted) qSnack(context, '插件设置保存失败');
    } finally {
      // 退出动画结束后再释放，异常路径也不泄漏。
      Future<void>.delayed(const Duration(milliseconds: 350), () {
        for (final c in controllers.values) {
          c.dispose();
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<OnlineSourceMeta>>(
      valueListenable: OnlineService.sourcesNotifier,
      builder: (context, sources, _) {
        // 底部留一体底栏高度（与在线列表同公式），
        // 插件多时最后的导入行不被底栏压住点不到。
        final dockInset =
            MediaQuery.paddingOf(context).bottom +
            QTokens.dockCardHeightPlaying +
            QTokens.dockBottomMargin +
            14;
        return ListView(
          padding: EdgeInsets.fromLTRB(16, 8, 16, dockInset),
          children: [
            QCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const QSection('已导入的音源插件'),
                  // 存储问题（索引损坏/文件丢失/保存失败）就地
                  // 提示，与「还没导入」的空状态分开，不静默。
                  for (final issueNotifier in [
                    OnlineService.storeLoadIssue,
                    OnlineService.storeSaveIssue,
                  ])
                    ValueListenableBuilder<String?>(
                      valueListenable: issueNotifier,
                      builder: (context, issue, _) => issue == null
                          ? const SizedBox.shrink()
                          : Padding(
                              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                              child: Text(
                                issue,
                                style: QTokens.of(context).caption,
                              ),
                            ),
                    ),
                  if (sources.length > 1)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                      child: Text(
                        '排序主要由软件按成功率与速度自动完成；'
                        '长按任意一行拖动可手动调整，手动顺序作兜底，'
                        '调整后短期优先。',
                        style: QTokens.of(context).caption,
                      ),
                    ),
                  if (sources.isEmpty) ...[
                    const QEmpty(
                      '还没有导入音源插件\n导入后曲库边栏会出现「在线」入口',
                      icon: QIcons.sourcePlugin,
                      compact: true,
                    ),
                    const _ImportPluginRow(subtitle: '选择插件文件（.js），可多选批量导入'),
                  ] else ...[
                    // 全停用仍渲染列表：提示条在上，行尾开关
                    // 就地重新启用，不留死路。
                    if (sources.every((m) => !m.enabled))
                      Padding(
                        padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                        child: Text(
                          '已导入 ${sources.length} 个音源插件，但全部停用，'
                          '搜索与播放解析都不会走它们。打开行尾开关即可启用。',
                          style: QTokens.of(context).caption,
                        ),
                      ),
                    ValueListenableBuilder<int>(
                      valueListenable: OnlineService.healthRevision,
                      builder: (context, _, _) =>
                          ValueListenableBuilder<Map<String, String>>(
                            valueListenable: OnlineService.updateAlerts,
                            builder: (context, _, _) => ReorderableListView.builder(
                              shrinkWrap: true,
                              physics: const NeverScrollableScrollPhysics(),
                              buildDefaultDragHandles: false,
                              itemCount: sources.length,
                              proxyDecorator: (child, index, animation) =>
                                  qReorderProxyDecorator(
                                    context,
                                    child,
                                    index,
                                    animation,
                                  ),
                              onReorderItem: (oldIndex, newIndex) async {
                                final messenger = ScaffoldMessenger.of(context);
                                final ok = await OnlineService.reorderSource(
                                  oldIndex,
                                  newIndex,
                                );
                                if (!ok) {
                                  qSnackMessenger(messenger, '顺序调整保存失败，已恢复原顺序');
                                }
                              },
                              itemBuilder: (context, si) {
                                final meta = sources[si];
                                // 无手柄：长按行任意位置拖动排序。
                                // key 必须在列表直接子项上，否则构建异常整块灰盒。
                                final health = OnlineService.healthSummaryOf(
                                  meta.id,
                                );
                                final hasUpdate =
                                    OnlineService.updateAlertOf(meta.id) !=
                                    null;
                                return ReorderableDelayedDragStartListener(
                                  key: ValueKey('source-${meta.id}'),
                                  index: si,
                                  child: QRow(
                                    leading: const QIconTile(
                                      QIcons.sourcePlugin,
                                    ),
                                    title: meta.platform,
                                    onTap: () => Navigator.push(
                                      context,
                                      MaterialPageRoute<void>(
                                        builder: (_) => _SourceDetailPage(
                                          meta: meta,
                                          onEditVariables: (m) =>
                                              _editVariables(context, m),
                                        ),
                                      ),
                                    ),
                                    subtitle: [
                                      '手动顺序 ${si + 1}',
                                      meta.kind.label,
                                      if (meta.version.isNotEmpty)
                                        'v${meta.version}',
                                      if (meta.author.isNotEmpty) meta.author,
                                      if (meta.isLx &&
                                          meta.lxSources.isNotEmpty)
                                        '支持 ${meta.lxSources.keys.map((k) => lxPlatformLabels[k] ?? k).join('、')}',
                                      health.label,
                                      if (hasUpdate) '有更新',
                                      if (!meta.enabled) '已停用',
                                    ].join(' · '),
                                    trailing: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (meta.userVariables.isNotEmpty)
                                          IconButton(
                                            icon: const Icon(
                                              QIcons.settings,
                                              size: 20,
                                            ),
                                            tooltip: '插件设置',
                                            onPressed: () =>
                                                _editVariables(context, meta),
                                          ),
                                        QSwitch(
                                          value: meta.enabled,
                                          onChanged: (v) async {
                                            final messenger =
                                                ScaffoldMessenger.of(context);
                                            final ok =
                                                await OnlineService.setEnabled(
                                                  meta.id,
                                                  v,
                                                );
                                            if (!ok) {
                                              qSnackMessenger(
                                                messenger,
                                                '启用状态保存失败，已恢复原状态',
                                              );
                                            }
                                          },
                                        ),
                                        IconButton(
                                          icon: const Icon(
                                            QIcons.delete,
                                            size: 20,
                                          ),
                                          tooltip: '删除音源插件',
                                          onPressed: () async {
                                            final ok = await qConfirm(
                                              context,
                                              title: '删除音源插件',
                                              content:
                                                  '删除「${meta.platform}」？歌单与收藏里的'
                                                  '在线歌曲会保留，但没有音源时无法播放。',
                                              confirm: '删除',
                                              danger: true,
                                            );
                                            if (ok) {
                                              final messenger =
                                                  ScaffoldMessenger.of(context);
                                              final deleted =
                                                  await OnlineService.deleteSource(
                                                    meta.id,
                                                  );
                                              if (!deleted) {
                                                qSnackMessenger(
                                                  messenger,
                                                  '删除失败，插件仍保留',
                                                );
                                              }
                                            }
                                          },
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 14),
            const _QualityCacheCard(),
            const SizedBox(height: 14),
            QCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const QSection('导入'),
                  const _ImportPluginRow(
                    subtitle: '可多选插件文件（.js）批量导入，导入后可在边栏进入「在线」',
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 插件详情：健康状态、最近失败原因、更新提示文本、
/// 元数据（描述/主页只展示文本，不自动打开链接）、
/// 变量设置入口（与列表行齿轮同一逻辑）。
class _SourceDetailPage extends StatelessWidget {
  const _SourceDetailPage({required this.meta, required this.onEditVariables});

  final OnlineSourceMeta meta;
  final ValueChanged<OnlineSourceMeta> onEditVariables;

  static String _timeText(int ms) {
    if (ms <= 0) return '无记录';
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.month}月${t.day}日 ${two(t.hour)}:${two(t.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    // 按 id 取最新元数据：启用状态/版本/变量在别处改了
    // 详情不拿旧快照，插件被删则如实提示。
    return ValueListenableBuilder<List<OnlineSourceMeta>>(
      valueListenable: OnlineService.sourcesNotifier,
      builder: (context, sources, _) {
        OnlineSourceMeta? latest;
        for (final m in sources) {
          if (m.id == meta.id) latest = m;
        }
        if (latest == null) {
          return const QPage(
            title: '插件详情',
            child: QEmpty('该插件已删除', icon: QIcons.sourcePlugin),
          );
        }
        final current = latest;
        return QPage(
          title: current.platform,
          child: ValueListenableBuilder<int>(
            valueListenable: OnlineService.healthRevision,
            builder: (context, _, _) => ValueListenableBuilder<Map<String, String>>(
              valueListenable: OnlineService.updateAlerts,
              builder: (context, _, _) {
                final health = OnlineService.healthSummaryOf(current.id);
                final updateLog = OnlineService.updateAlertOf(current.id);
                return ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                  children: [
                    QCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const QSection('状态'),
                          QRow(
                            title: health.label,
                            subtitle: health.hasData
                                ? '成功 ${health.ok} 次 · 失败 ${health.fail} 次'
                                      '${health.emaMs == null ? '' : ' · 平均耗时 ${(health.emaMs! / 1000).toStringAsFixed(1)} 秒'}'
                                : '调用过后这里会显示成功率与速度',
                          ),
                          QRow(
                            title: '最近成功',
                            subtitle: _timeText(health.lastOkAtMs),
                          ),
                          QRow(
                            title: '最近失败',
                            subtitle: health.lastFailAtMs <= 0
                                ? '无记录'
                                : '${_timeText(health.lastFailAtMs)}'
                                      '${health.lastError.isEmpty ? '' : '\n${cleanPluginErrorForDisplay(health.lastError)}'}',
                          ),
                          if (updateLog != null)
                            QRow(title: '有更新', subtitle: updateLog),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    QCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const QSection('插件信息'),
                          QRow(
                            title: '类型',
                            subtitle: [
                              current.kind.label,
                              if (current.version.isNotEmpty)
                                'v${current.version}',
                              if (current.author.isNotEmpty) current.author,
                              if (!current.enabled) '已停用',
                            ].join(' · '),
                          ),
                          if (current.description.isNotEmpty)
                            QRow(title: '描述', subtitle: current.description),
                          if (current.srcUrl.isNotEmpty)
                            QRow(title: '主页', subtitle: current.srcUrl),
                          if (current.isLx && current.lxSources.isNotEmpty)
                            QRow(
                              title: '支持平台',
                              subtitle: current.lxSources.entries
                                  .map(
                                    (e) =>
                                        '${lxPlatformLabels[e.key] ?? e.key}'
                                        '${e.value.isEmpty ? '' : '（${e.value.join('/')}）'}',
                                  )
                                  .join('、'),
                            ),
                          if (current.userVariables.isNotEmpty)
                            QRow(
                              leading: const QIconTile(QIcons.settings),
                              title: '插件设置',
                              subtitle: '填写插件声明的变量',
                              trailing: const QChevron(),
                              onTap: () => onEditVariables(current),
                            ),
                        ],
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        );
      },
    );
  }
}

/// 插件导入进度（跨页面共享）：导入中各入口行显示
/// 进度并禁用，防重入；离页后结果走根 Navigator /
/// ScaffoldMessenger，不依赖当前页 context。
final _pluginImportProgress = ValueNotifier<String?>(null);
bool _pluginImporting = false;

/// 导入入口行：忙碌时显示进度文案并禁用点按。
class _ImportPluginRow extends StatelessWidget {
  const _ImportPluginRow({required this.subtitle});
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String?>(
      valueListenable: _pluginImportProgress,
      builder: (context, progress, _) => QRow(
        leading: const QIconTile(QIcons.download),
        title: '导入音源插件',
        subtitle: progress ?? subtitle,
        trailing: progress == null
            ? const QChevron()
            : const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
        onTap: progress == null ? () => importSourcePlugin(context) : null,
      ),
    );
  }
}

/// 导入音源插件（设置与在线页共用同一入口逻辑）。
/// 全程防重入；探针/批量导入期间入口行显示进度；
/// 用户中途离页，替换确认与结果汇总仍经根
/// Navigator / ScaffoldMessenger 送达，不丢结果、
/// 不把替换确认误当取消。
Future<void> importSourcePlugin(BuildContext context) async {
  if (_pluginImporting) {
    qSnack(context, '正在导入音源插件，请等这次完成');
    return;
  }
  _pluginImporting = true;
  final messenger = ScaffoldMessenger.of(context);
  final rootContext = Navigator.of(context, rootNavigator: true).context;
  try {
    _pluginImportProgress.value = '正在选择插件文件…';
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['js'],
      allowMultiple: true,
    );
    final paths = [
      for (final f in result?.files ?? const <PlatformFile>[])
        if (f.path != null) f.path!,
    ];
    if (paths.isEmpty) {
      // 选了文件但拿不到本地路径（云盘/内容 URI 等）：
      // 明示反馈不静默（#24）；用户主动取消才静默。
      if (result != null && result.files.isNotEmpty) {
        qSnackMessenger(messenger, '所选文件无法直接读取，请先保存到本地文件再导入');
      }
      return;
    }
    if (!rootContext.mounted) return;
    final ok = await qConfirm(
      rootContext,
      title: '导入音源插件',
      content:
          '音源插件是 JavaScript 代码，运行时可以联网请求数据。'
          '清聆会把它放在受限环境里运行（不能访问你的文件与曲库），'
          '但仍请只导入你信任来源的插件。',
      confirm: '导入',
    );
    if (!ok) return;
    _pluginImportProgress.value = '正在导入 ${paths.length} 个插件…';
    final outcomes = await OnlineService.importPluginFiles(
      paths,
      onProgress: (index, total, fileName) {
        _pluginImportProgress.value = '正在导入第 ${index + 1}/$total 个：$fileName';
      },
      // 同名插件替换前逐个确认（走根 Navigator，
      // 离开当前页也能确认，不被当成取消）。
      confirmReplace: (existing, incoming) async {
        if (!rootContext.mounted) return false;
        final replace = await showDialog<bool>(
          context: rootContext,
          builder: (c) => QDialog(
            title: const Text('替换现有插件'),
            content: Text(
              '已导入同名插件「${existing.platform}」'
              '${existing.version.isEmpty ? '' : ' v${existing.version}'}，'
              '新文件为${incoming.version.isEmpty ? '未标注版本' : ' v${incoming.version}'}。'
              '\n替换后保留现有启用状态与插件设置，旧文件会被删除。',
            ),
            actions: [
              QButton(
                label: '不替换',
                secondary: true,
                onTap: () => Navigator.pop(c, false),
              ),
              QButton(label: '替换', onTap: () => Navigator.pop(c, true)),
            ],
          ),
        );
        return replace ?? false;
      },
    );
    final summary = summarizePluginImports(outcomes);
    if (outcomes.length == 1 && outcomes.single.skipped) {
      qSnackMessenger(messenger, '已取消替换，现有插件保持不变');
    } else if (outcomes.length == 1 && outcomes.single.ok) {
      final o = outcomes.single;
      qSnackMessenger(
        messenger,
        o.replaced
            ? '音源插件「${o.importedName}」${o.replacedText}'
            : '已导入音源插件「${o.importedName}」',
      );
    } else if (rootContext.mounted) {
      await qConfirm(
        rootContext,
        title: '导入结果',
        content: summary,
        confirm: '知道了',
      );
    } else {
      qSnackMessenger(messenger, summary);
    }
  } catch (_) {
    qSnackMessenger(messenger, '导入没完成，请稍后再试');
  } finally {
    _pluginImportProgress.value = null;
    _pluginImporting = false;
  }
}

/// 默认音质与在线缓存（音源页）：音质落盘保持，
/// 缓存与下载隔离存放，可清理、设上限。
class _QualityCacheCard extends StatefulWidget {
  const _QualityCacheCard();

  @override
  State<_QualityCacheCard> createState() => _QualityCacheCardState();
}

class _QualityCacheCardState extends State<_QualityCacheCard> {
  String _quality = '320k';
  String _downloadQuality = '320k';
  int _cacheBytes = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      _quality = await OnlineService.loadQuality();
      _downloadQuality = await OnlineService.loadDownloadQuality();
      _cacheBytes = await OnlineService.cacheSizeBytes();
    } catch (_) {
      // 读不到就保留默认值，不让卡片卡在异常里。
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return QCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const QSection('音质与缓存'),
          QRow(
            leading: const QIconTile(QIcons.music),
            title: '默认音质',
            subtitle: '按插件支持解析，失败自动降档',
            trailing: QDropdown<String>(
              value: _quality,
              options: const {
                '128k': '标准 128k',
                '320k': '高品质 320k',
                'flac': '无损',
              },
              onChanged: (v) async {
                await OnlineService.saveQuality(v);
                if (mounted) setState(() => _quality = v);
              },
            ),
          ),
          QRow(
            leading: const QIconTile(QIcons.download),
            title: '下载音质',
            subtitle: '下载到本地时按此档解析，与播放音质分开，失败自动降档',
            trailing: QDropdown<String>(
              value: _downloadQuality,
              options: const {
                '128k': '标准 128k',
                '320k': '高品质 320k',
                'flac': '无损',
              },
              onChanged: (v) async {
                await OnlineService.saveDownloadQuality(v);
                if (mounted) setState(() => _downloadQuality = v);
              },
            ),
          ),
          QRow(
            leading: const QIconTile(QIcons.download),
            title: '在线缓存',
            subtitle:
                '${(_cacheBytes / 1024 / 1024).toStringAsFixed(1)} MB / 500 MB，与下载隔离存放',
            trailing: QButton(
              label: '清理',
              secondary: true,
              compact: true,
              onTap: () async {
                final before = _cacheBytes;
                try {
                  await OnlineService.clearCache();
                  await _load();
                  if (!context.mounted) return;
                  qSnack(
                    context,
                    before > _cacheBytes ? '在线缓存已清理' : '没有释放空间，占用未变化',
                  );
                } catch (_) {
                  if (context.mounted) qSnack(context, '清理失败，请重试');
                }
              },
            ),
          ),
        ],
      ),
    );
  }
}
