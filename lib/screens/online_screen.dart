import 'dart:async';
import 'dart:math' as math;
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/song_file.dart';
import '../services/online/aggregate_search.dart';
import '../services/online/lx_source.dart';
import '../services/online/online_models.dart';
import '../services/online/online_service.dart';
import '../services/online/platform_search.dart';
import '../services/player_service.dart';
import '../services/playlist_service.dart';
import '../services/scan_coordinator.dart';
import '../ui/qingling_ui.dart';
import '../widgets/add_to_playlist_sheet.dart';
import 'prism_shell.dart'
    show PlaylistDrawerLayer, PlaylistDrawerLayerState, QMiniPlayer;

/// 在线页边栏点本地歌单后带回曲库的结果：
/// playlistId 为 null 表示全部歌曲。
class OnlineExitResult {
  const OnlineExitResult(this.playlistId);
  final String? playlistId;
}

/// 在线页（边栏「在线」，仅导入音源插件后出现）：
/// 五标签（歌曲/歌单/歌手/排行/音源）套曲库顶栏胶囊；
/// 浏览分平台（标题旁下拉，选择落盘保持），搜索聚合
/// 五平台（右下搜索浮钮点开，底部升起搜索框）；
/// 底部只留简约播放器。音源管理在本页「音源」标签，
/// 设置只保留导入入口。在线与本地切换只走歌单边栏
/// （与曲库同组件同手势），不设返回箭头；切换不丢
/// 本页状态（平台、标签、搜索、浏览缓存静态保活）。
class OnlineHomePage extends StatefulWidget {
  const OnlineHomePage({super.key, this.coordinator});

  /// 边栏歌单封面取本地曲库，曲库页进入时传入。
  final ScanCoordinator? coordinator;

  @override
  State<OnlineHomePage> createState() => _OnlineHomePageState();
}

class _OnlineHomePageState extends State<OnlineHomePage> {
  static const _tabs = ['歌曲', '歌单', '歌手', '排行', '音源'];

  // 切回本地再进在线不丢状态：标签、平台、浏览缓存、
  // 搜索词与结果静态保活（音源删光时清空）。
  static int _tab = 0;
  static String _platform = 'wy';
  static final _hotCache = <String, List<OnlineSong>>{};
  static final _sheetCache = <String, List<OnlinePlaylist>>{};
  static final _artistCache = <String, List<OnlineArtist>>{};
  static final _rankCache = <String, List<OnlineSong>>{};
  static final _browseError = <String, String>{};
  bool _browseLoading = false;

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
  static String? _searchError;
  static List<AggregatedSong> _aggSongs = const [];
  static List<OnlinePlaylist> _aggSheets = const [];
  static List<OnlineArtist> _aggArtists = const [];

  // 已加入主页的在线歌单：sheetKey -> {playlistId,title,sourceId,onlineId}
  static Map<String, Map<String, String>> _joined = {};

  final _drawerKey = GlobalKey<PlaylistDrawerLayerState>();
  bool _drawerVisible = false;

  @override
  void initState() {
    super.initState();
    if (_query.isNotEmpty) _searchController.text = _query;
    OnlineService.prewarmLx();
    OnlineService.sourcesNotifier.addListener(_sourcesChanged);
    _init();
  }

  Future<void> _init() async {
    _platform = await OnlineService.loadBrowsePlatform();
    await _loadJoined();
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
    if (!OnlineService.hasAnySource) {
      _hotCache.clear();
      _sheetCache.clear();
      _artistCache.clear();
      _rankCache.clear();
      _browseError.clear();
      _searchOpen = false;
      _query = '';
      _aggSongs = const [];
      _aggSheets = const [];
      _aggArtists = const [];
      Navigator.pop(context);
      return;
    }
    setState(() {});
  }

  String get _cacheKey => '$_platform:$_tab';

  Future<void> _loadBrowse({bool force = false}) async {
    if (_tab == 4) return;
    final key = _cacheKey;
    if (!force &&
        ((_tab == 0 && _hotCache.containsKey(_platform)) ||
            (_tab == 1 && _sheetCache.containsKey(_platform)) ||
            (_tab == 2 && _artistCache.containsKey(_platform)) ||
            (_tab == 3 && _rankCache.containsKey('$_platform:hot')))) {
      return;
    }
    setState(() {
      _browseLoading = true;
      _browseError.remove(key);
    });
    try {
      switch (_tab) {
        case 0:
          _hotCache[_platform] = await OnlineService.browseHotSongs(_platform);
        case 1:
          _sheetCache[_platform] = await OnlineService.browseRecommendPlaylists(
            _platform,
          );
        case 2:
          _artistCache[_platform] = await OnlineService.browseHotArtists(
            _platform,
          );
        case 3:
          final results = await Future.wait([
            OnlineService.browseRankSongs(_platform, hot: true),
            OnlineService.browseRankSongs(_platform, hot: false),
          ]);
          _rankCache['$_platform:hot'] = results[0];
          _rankCache['$_platform:new'] = results[1];
      }
    } catch (e) {
      _browseError[key] = e is OnlineException ? e.message : '加载失败';
    }
    if (mounted) setState(() => _browseLoading = false);
  }

  void _setPlatform(String platform) {
    setState(() => _platform = platform);
    OnlineService.saveBrowsePlatform(platform);
    _loadBrowse();
  }

  void _setTab(int i) {
    setState(() => _tab = i);
    if (i >= 3) _closeSearch();
    _loadBrowse();
  }

  // ---------- 聚合搜索 ----------

  /// 搜索在当前标签页内升起（不开新页）：动画与曲库同款——
  /// 面板 260ms 淡入、搜索框贴键盘升起、收回先收键盘下沉
  /// 再卸载，浮钮同步淡出。
  void _openSearch() {
    _searchCloseTimer?.cancel();
    setState(() {
      _searchOpen = true;
      _searchClosing = false;
      _searchEntering = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _searchEntering = false);
      _searchFocus.requestFocus();
    });
  }

  void _closeSearch() {
    if (!_searchOpen || _searchClosing) return;
    _searchFocus.unfocus();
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
        _searchError = null;
      });
    });
  }

  void _onQueryChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 600), () {
      final q = value.trim();
      if (q == _query) return;
      _query = q;
      if (q.isEmpty) {
        setState(() {
          _aggSongs = const [];
          _aggSheets = const [];
          _aggArtists = const [];
          _searchError = null;
        });
      } else {
        _runSearch(q);
      }
    });
  }

  Future<void> _runSearch(String query) async {
    setState(() {
      _searching = true;
      _searchError = null;
    });
    try {
      switch (_tab) {
        case 0:
          _aggSongs = await OnlineService.searchAggregated(query);
        case 1:
          _aggSheets = await OnlineService.searchAggregatedPlaylists(query);
        case 2:
          _aggArtists = await OnlineService.searchAggregatedArtists(query);
      }
    } catch (e) {
      _searchError = e is OnlineException ? e.message : '搜索失败';
    }
    if (mounted && _query == query) setState(() => _searching = false);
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
      final decoded = jsonDecode(raw) as Map;
      _joined = {
        for (final e in decoded.entries)
          '${e.key}': {
            for (final kv in (e.value as Map).entries)
              '${kv.key}': '${kv.value}',
          },
      };
    } catch (_) {
      _joined = {};
    }
  }

  Future<void> _saveJoined() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('online_joined_sheets', jsonEncode(_joined));
  }

  /// 在线歌单加入主页歌单列表：变普通歌单，点播走音源解析。
  Future<void> _joinSheet(OnlinePlaylist sheet) async {
    if (_joined.containsKey(_sheetKey(sheet))) {
      qSnack(context, '已在主页歌单列表');
      return;
    }
    try {
      final songs = (await OnlineService.sheetSongs(sheet)).items;
      if (songs.isEmpty) throw const OnlineException('歌单没有歌曲');
      final playlist = await PlaylistService.create(sheet.title);
      if (playlist == null) throw const OnlineException('歌单名不能为空');
      await PlaylistService.addSongs(playlist.id, [
        for (final s in songs) s.toSongFile(),
      ]);
      _joined[_sheetKey(sheet)] = {
        'playlistId': playlist.id,
        'title': sheet.title,
        'sourceId': sheet.sourceId,
        'onlineId': sheet.onlineId,
      };
      await _saveJoined();
      if (mounted) {
        setState(() {});
        qSnack(context, '已加入主页歌单「${sheet.title}」');
      }
    } catch (e) {
      if (mounted) {
        qSnack(context, e is OnlineException ? e.message : '加入失败');
      }
    }
  }

  /// 同步已加入歌单：拉最新歌曲，缺的补进主页歌单。
  Future<void> _syncJoined(Map<String, String> info) async {
    try {
      final sheet = OnlinePlaylist(
        sourceId: info['sourceId']!,
        sourceName: '',
        onlineId: info['onlineId']!,
        title: info['title'] ?? '',
      );
      final songs = (await OnlineService.sheetSongs(sheet)).items;
      final added = await PlaylistService.addSongs(info['playlistId']!, [
        for (final s in songs) s.toSongFile(),
      ]);
      if (mounted) qSnack(context, added > 0 ? '同步新增 $added 首' : '已是最新');
    } catch (e) {
      if (mounted) {
        qSnack(context, e is OnlineException ? e.message : '同步失败');
      }
    }
  }

  // ---------- 边栏切换 ----------

  /// 边栏点本地歌单：带歌单 id 回曲库浏览（不停播）。
  void _exitToPlaylist(String? playlistId) {
    Navigator.pop(context, OnlineExitResult(playlistId));
  }

  /// 边栏新建歌单：建好直接切回本地看该歌单。
  Future<void> _createPlaylistFromDrawer() async {
    final name = await showPlaylistNameDialog(
      context,
      title: '新建歌单',
      confirm: '新建',
    );
    if (name == null || !mounted) return;
    final created = await PlaylistService.create(name);
    if (created != null && mounted) _exitToPlaylist(created.id);
  }

  // ---------- 界面 ----------

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final hasEnabled = OnlineService.enabledSources.isNotEmpty;
    // 系统返回与曲库一致：搜索开着先退搜索，边栏开着
    // 先收边栏，其余走系统默认（回曲库），不设返回入口。
    return Scaffold(
      backgroundColor: t.page,
      body: PopScope(
        canPop: !_searchOpen && !_drawerVisible,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          if (_searchOpen) {
            _closeSearch();
          } else if (_drawerVisible) {
            _drawerKey.currentState?.close();
          }
        },
        child: PlaylistDrawerLayer(
          key: _drawerKey,
          allSongs: widget.coordinator?.allSongs ?? const [],
          selectedPlaylistId: null,
          onlineSelected: true,
          gestureEnabled: !_searchOpen,
          bottomInset:
              MediaQuery.paddingOf(context).bottom +
              QTokens.dockBottomMargin +
              QTokens.dockPlayHeight +
              14,
          onSelectPlaylist: _exitToPlaylist,
          onSelectOnline: () {},
          onCreatePlaylist: _createPlaylistFromDrawer,
          onOpenChanged: (visible) {
            if (mounted && visible != _drawerVisible) {
              setState(() => _drawerVisible = visible);
            }
          },
          child: ColoredBox(
            color: t.page,
            child: SafeArea(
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
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                        child: QElasticTabs(
                          labels: _tabs,
                          index: _tab,
                          capsuleColor: t.card,
                          height: 38,
                          onChanged: _setTab,
                        ),
                      ),
                      Expanded(
                        // 结果就在当前标签页列表里出现，动画套曲库同款：
                        // 内容滑入过渡 + 搜索面板 260ms 淡入淡出。
                        child: AnimatedOpacity(
                          opacity: (_searchClosing || _searchEntering)
                              ? 0.35
                              : 1,
                          duration: const Duration(milliseconds: 260),
                          curve: Curves.easeOutCubic,
                          child: QTabContentTransition(
                            switchKey:
                                '$_tab:${_searchOpen && _query.isNotEmpty}',
                            direction: 1,
                            child: !hasEnabled && _tab != 4
                                ? const QEmpty(
                                    '还没有启用的音源插件\n在「音源」标签导入后，这里会出现在线内容',
                                    icon: QIcons.online,
                                  )
                                : _searchOpen && _query.isNotEmpty
                                ? _searchBody(t)
                                : _tabBody(t),
                          ),
                        ),
                      ),
                      Padding(
                        padding: EdgeInsets.fromLTRB(
                          QTokens.dockHorizontalMargin,
                          8,
                          QTokens.dockHorizontalMargin,
                          MediaQuery.paddingOf(context).bottom +
                              QTokens.dockBottomMargin,
                        ),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: t.card,
                            borderRadius: BorderRadius.circular(
                              QTokens.dockRadius,
                            ),
                            border: Border.all(color: t.divider),
                          ),
                          child: const QMiniPlayer(),
                        ),
                      ),
                    ],
                  ),
                  if (_tab < 3)
                    Positioned(
                      right: 20,
                      bottom: MediaQuery.paddingOf(context).bottom + 110,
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
                                      color: Colors.black.withValues(
                                        alpha: 0.12,
                                      ),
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
                  // 搜索框升起/收回与曲库同款：贴键盘上方 10，
                  // 静止位在简约播放器上方，260ms easeOutCubic。
                  if (_searchOpen)
                    AnimatedPositioned(
                      duration: const Duration(milliseconds: 260),
                      curve: Curves.easeOutCubic,
                      left: 12,
                      right: 12,
                      bottom: _searchClosing
                          ? MediaQuery.paddingOf(context).bottom +
                                QTokens.dockBottomMargin +
                                QTokens.dockPlayHeight +
                                10
                          : math.max(
                              MediaQuery.paddingOf(context).bottom +
                                  QTokens.dockBottomMargin +
                                  QTokens.dockPlayHeight +
                                  10,
                              MediaQuery.viewInsetsOf(context).bottom + 10,
                            ),
                      child: Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: t.card,
                          borderRadius: BorderRadius.circular(28),
                          border: Border.all(color: t.divider),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.16),
                              blurRadius: 24,
                              offset: const Offset(0, 8),
                            ),
                          ],
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: QSearch(
                                hint: '聚合搜索${_tabs[_tab]}',
                                controller: _searchController,
                                focusNode: _searchFocus,
                                onChanged: _onQueryChanged,
                              ),
                            ),
                            QButton(
                              label: '取消',
                              secondary: true,
                              compact: true,
                              onTap: _closeSearch,
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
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
        return ListView(
          padding: EdgeInsets.fromLTRB(16, 4, 16, _dockInset),
          children: [
            const QSection('热歌榜'),
            QCard(
              child: Column(
                children: [
                  for (var i = 0; i < hot.length; i++)
                    OnlineSongRow(
                      song: hot[i],
                      rank: i + 1,
                      onTap: () => _playSongs(hot, i),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            const QSection('新歌榜'),
            QCard(
              child: Column(
                children: [
                  for (var i = 0; i < fresh.length; i++)
                    OnlineSongRow(
                      song: fresh[i],
                      rank: i + 1,
                      onTap: () => _playSongs(fresh, i),
                    ),
                ],
              ),
            ),
          ],
        );
    }
  }

  Widget _songList(QTokens t, String title, List<OnlineSong> songs) {
    if (songs.isEmpty) {
      return const QEmpty('暂时没有歌曲', icon: QIcons.music);
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      children: [
        QSection(title),
        QCard(
          child: Column(
            children: [
              for (var i = 0; i < songs.length; i++)
                OnlineSongRow(
                  song: songs[i],
                  onTap: () => _playSongs(songs, i),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _sheetRow(QTokens t, OnlinePlaylist sheet) {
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
          icon: Icon(QIcons.more, size: 20, color: t.muted),
          tooltip: '歌单操作',
          onPressed: () => _sheetMenu(rowContext, sheet),
        ),
        onTap: () => _openSheet(sheet),
        onLongPress: () => _sheetMenu(rowContext, sheet),
      ),
    );
  }

  Future<void> _sheetMenu(
    BuildContext anchorContext,
    OnlinePlaylist sheet,
  ) async {
    final joined = _joined.containsKey(_sheetKey(sheet));
    final action = await qShowMenu<String>(
      anchorContext,
      items: [
        const QMenuItem('open', '打开歌单'),
        QMenuItem('join', joined ? '已加入主页歌单' : '加入主页歌单'),
      ],
    );
    if (!mounted) return;
    if (action == 'open') _openSheet(sheet);
    if (action == 'join' && !joined) _joinSheet(sheet);
  }

  Widget _sheetList(
    QTokens t,
    List<OnlinePlaylist> sheets, {
    String title = '推荐歌单',
  }) {
    return ListView(
      padding: EdgeInsets.fromLTRB(16, 4, 16, _dockInset),
      children: [
        QSection(title),
        if (sheets.isEmpty)
          const QEmpty('暂时没有推荐歌单', icon: QIcons.playlist, compact: true)
        else
          QCard(
            child: Column(children: [for (final s in sheets) _sheetRow(t, s)]),
          ),
        if (_joined.isNotEmpty) ...[
          const SizedBox(height: 14),
          const QSection('已加入主页'),
          QCard(
            child: Column(
              children: [
                for (final info in _joined.values)
                  QRow(
                    leading: const QIconTile(QIcons.playlist),
                    title: info['title'] ?? '',
                    subtitle: '主页歌单 · 可同步更新',
                    trailing: QButton(
                      label: '同步',
                      secondary: true,
                      compact: true,
                      onTap: () => _syncJoined(info),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _artistList(
    QTokens t,
    List<OnlineArtist> artists, {
    String title = '热门歌手',
  }) {
    if (artists.isEmpty) {
      return const QEmpty('暂时没有歌手', icon: QIcons.artist);
    }
    return ListView(
      padding: EdgeInsets.fromLTRB(16, 4, 16, _dockInset),
      children: [
        QSection(title),
        QCard(
          child: Column(
            children: [
              for (final a in artists)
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
                  trailing: Icon(QIcons.more, size: 20, color: t.muted),
                  onTap: () => _openArtist(a),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _searchBody(QTokens t) {
    if (_searching) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_searchError != null) {
      return QEmpty(
        _searchError!,
        icon: QIcons.warning,
        actionLabel: '重试',
        onAction: () => _runSearch(_query),
      );
    }
    switch (_tab) {
      case 0:
        if (_aggSongs.isEmpty) {
          return const QEmpty('没有找到相关歌曲', icon: QIcons.search);
        }
        final songs = [for (final a in _aggSongs) withAlternatives(a)];
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          children: [
            const QSection('聚合搜索结果'),
            QCard(
              child: Column(
                children: [
                  for (var i = 0; i < songs.length; i++)
                    OnlineSongRow(
                      song: songs[i],
                      badge: _aggSongs[i].sourceLabels.join('/'),
                      onTap: () => _playSongs(songs, i),
                    ),
                ],
              ),
            ),
          ],
        );
      case 1:
        if (_aggSheets.isEmpty) {
          return const QEmpty('没有找到相关歌单', icon: QIcons.search);
        }
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          children: [
            const QSection('聚合搜索结果'),
            QCard(
              child: Column(
                children: [for (final s in _aggSheets) _sheetRow(t, s)],
              ),
            ),
          ],
        );
      default:
        if (_aggArtists.isEmpty) {
          return const QEmpty('没有找到相关歌手', icon: QIcons.search);
        }
        return _artistList(t, _aggArtists);
    }
  }
}

/// 在线封面图：artworkUrl 下载缓存，未下载先占位不闪。
class OnlineCover extends StatefulWidget {
  const OnlineCover({super.key, required this.artworkUrl, this.size = 54});
  final String? artworkUrl;
  final double size;

  @override
  State<OnlineCover> createState() => _OnlineCoverState();
}

class _OnlineCoverState extends State<OnlineCover> {
  Uint8List? _bytes;
  bool _resolved = false;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(OnlineCover old) {
    super.didUpdateWidget(old);
    if (old.artworkUrl != widget.artworkUrl) _resolve();
  }

  void _resolve() {
    final (hit, bytes) = OnlineService.peekCoverSync(widget.artworkUrl);
    if (hit) {
      _bytes = bytes;
      _resolved = true;
      return;
    }
    _bytes = null;
    _resolved = false;
    final url = widget.artworkUrl;
    OnlineService.coverBytes(url).then((bytes) {
      if (!mounted || widget.artworkUrl != url) return;
      setState(() {
        _bytes = bytes;
        _resolved = true;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_resolved) return SizedBox(width: widget.size, height: widget.size);
    return QCover(size: widget.size, bytes: _bytes);
  }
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
  });
  final OnlineSong song;
  final VoidCallback onTap;
  final int? rank;

  /// 额外标注（如链接导入预览的「本地已有」）。
  final String? badge;

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final songFile = song.toSongFile();
    return ValueListenableBuilder<List<Playlist>>(
      valueListenable: PlaylistService.playlists,
      builder: (context, _, _) {
        final fav = PlaylistService.isFavorite(songFile.path);
        return QRow(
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
              if (badge != null) ...[QBadge(badge!), const SizedBox(width: 4)],
              IconButton(
                icon: Icon(QIcons.more, size: 20, color: t.muted),
                tooltip: '歌曲操作',
                onPressed: () => _menu(context, fav),
              ),
            ],
          ),
          onTap: onTap,
          onLongPress: () => _menu(context, fav),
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
        final added = await PlaylistService.toggleFavorite(songFile);
        if (context.mounted) {
          qSnack(context, added ? '已收藏到「我喜欢」' : '已取消收藏');
        }
      case 'download':
        qSnack(context, '开始下载「${song.title}」');
        try {
          final where = await OnlineService.downloadSong(songFile);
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

  @override
  void initState() {
    super.initState();
    _load(page: 1);
  }

  Future<void> _load({required int page}) async {
    setState(() {
      if (page == 1) {
        _loading = true;
      } else {
        _loadingMore = true;
      }
      _error = null;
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
      if (!mounted) return;
      setState(() {
        _songs = page == 1 ? result.items : [..._songs, ...result.items];
        _isEnd = result.isEnd;
        _page = page;
        _loading = false;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadingMore = false;
        _error = e is OnlineException ? e.message : '加载失败';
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
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              children: [
                Row(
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
                const SizedBox(height: 14),
                if (_songs.isEmpty)
                  const QEmpty('这个歌单暂时没有歌曲', icon: QIcons.music)
                else
                  QCard(
                    child: Column(
                      children: [
                        for (var i = 0; i < _songs.length; i++)
                          OnlineSongRow(
                            song: _songs[i],
                            rank: widget.isTopList ? i + 1 : null,
                            onTap: () => _play(i),
                          ),
                        if (!_isEnd)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: QButton(
                              label: _loadingMore ? '加载中…' : '加载更多',
                              secondary: true,
                              onTap: _loadingMore
                                  ? null
                                  : () => _load(page: _page + 1),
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
  String? _error;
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
    setState(() {
      _parsing = true;
      _error = null;
    });
    try {
      final result = await OnlineService.importSheetByLink(text);
      if (!mounted) return;
      final matches = OnlineService.matchLocal(
        result.songs,
        widget.coordinator.allSongs,
      );
      setState(() {
        _songs = result.songs;
        _localMatches = matches;
        _parsing = false;
        if (_nameController.text.trim().isEmpty) {
          _nameController.text = '导入歌单';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _parsing = false;
        _error = e is OnlineException ? e.message : '链接解析失败';
      });
    }
  }

  Future<void> _save() async {
    if (_songs.isEmpty || _saving) return;
    setState(() => _saving = true);
    try {
      final name = _nameController.text.trim().isEmpty
          ? '导入歌单'
          : _nameController.text.trim();
      final playlist = await PlaylistService.create(name);
      if (playlist == null) throw const OnlineException('歌单名不能为空');
      final files = <SongFile>[
        for (var i = 0; i < _songs.length; i++)
          _localMatches[i] ?? _songs[i].toSongFile(),
      ];
      final added = await PlaylistService.addSongs(playlist.id, files);
      if (!mounted) return;
      qSnack(context, '已保存到歌单「${playlist.name}」，共 $added 首');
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
                    '${localCount > 0 ? ' · 本地已有 $localCount 首' : ''}',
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
                QRow(
                  leading: const QIconTile(QIcons.download),
                  title: '导入音源插件',
                  subtitle: '选择插件文件（.js），导入后边栏出现「在线」，管理在在线页「音源」标签',
                  trailing: const QChevron(),
                  onTap: () => importSourcePlugin(context),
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

  Future<void> _import(BuildContext context) => importSourcePlugin(context);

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
    final ok = await showDialog<bool>(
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
      await OnlineService.setUserVariableValues(meta.id, {
        for (final e in controllers.entries) e.key: e.value.text.trim(),
      });
      if (context.mounted) qSnack(context, '已保存');
    }
    for (final c in controllers.values) {
      c.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<OnlineSourceMeta>>(
      valueListenable: OnlineService.sourcesNotifier,
      builder: (context, sources, _) {
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            QCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const QSection('已导入的音源插件'),
                  if (sources.isEmpty)
                    const QEmpty(
                      '还没有导入音源插件\n导入后曲库边栏会出现「在线」入口',
                      icon: QIcons.sourcePlugin,
                      compact: true,
                    )
                  else
                    for (final meta in sources)
                      QRow(
                        leading: const QIconTile(QIcons.sourcePlugin),
                        title: meta.platform,
                        subtitle: [
                          meta.kind.label,
                          if (meta.version.isNotEmpty) 'v${meta.version}',
                          if (meta.author.isNotEmpty) meta.author,
                          if (meta.isLx && meta.lxSources.isNotEmpty)
                            '支持 ${meta.lxSources.keys.map((k) => lxPlatformLabels[k] ?? k).join('、')}',
                          if (!meta.enabled) '已停用',
                        ].join(' · '),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (meta.userVariables.isNotEmpty)
                              IconButton(
                                icon: const Icon(QIcons.settings, size: 20),
                                tooltip: '插件设置',
                                onPressed: () => _editVariables(context, meta),
                              ),
                            QSwitch(
                              value: meta.enabled,
                              onChanged: (v) =>
                                  OnlineService.setEnabled(meta.id, v),
                            ),
                            IconButton(
                              icon: const Icon(QIcons.delete, size: 20),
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
                                  await OnlineService.deleteSource(meta.id);
                                }
                              },
                            ),
                          ],
                        ),
                      ),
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
                  QRow(
                    leading: const QIconTile(QIcons.download),
                    title: '导入音源插件',
                    subtitle: '可多选插件文件（.js）批量导入，导入后可在边栏进入「在线」',
                    trailing: const QChevron(),
                    onTap: () => _import(context),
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

/// 导入音源插件（设置与在线页共用同一入口逻辑）。
Future<void> importSourcePlugin(BuildContext context) async {
  final result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: ['js'],
    allowMultiple: true,
  );
  final paths = [
    for (final f in result?.files ?? const <PlatformFile>[])
      if (f.path != null) f.path!,
  ];
  if (paths.isEmpty || !context.mounted) return;
  final ok = await qConfirm(
    context,
    title: '导入音源插件',
    content:
        '音源插件是 JavaScript 代码，运行时可以联网请求数据。'
        '清聆会把它放在受限环境里运行（不能访问你的文件与曲库），'
        '但仍请只导入你信任来源的插件。',
    confirm: '导入',
  );
  if (!ok || !context.mounted) return;
  final outcomes = await OnlineService.importPluginFiles(paths);
  if (!context.mounted) return;
  final summary = summarizePluginImports(outcomes);
  if (outcomes.length == 1 && outcomes.single.ok) {
    qSnack(context, '已导入音源插件「${outcomes.single.importedName}」');
  } else {
    await qConfirm(context, title: '导入结果', content: summary, confirm: '知道了');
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
  int _cacheBytes = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    _quality = await OnlineService.loadQuality();
    _cacheBytes = await OnlineService.cacheSizeBytes();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return QCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const QSection('播放'),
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
            title: '在线缓存',
            subtitle:
                '${(_cacheBytes / 1024 / 1024).toStringAsFixed(1)} MB / 500 MB，与下载隔离存放',
            trailing: QButton(
              label: '清理',
              secondary: true,
              compact: true,
              onTap: () async {
                await OnlineService.clearCache();
                await _load();
                if (context.mounted) qSnack(context, '在线缓存已清理');
              },
            ),
          ),
        ],
      ),
    );
  }
}
