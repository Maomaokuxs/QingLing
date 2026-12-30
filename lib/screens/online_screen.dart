import 'dart:async';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../models/song_file.dart';
import '../services/online/lx_source.dart';
import '../services/online/online_models.dart';
import '../services/online/online_service.dart';
import '../services/online/platform_search.dart';
import '../services/player_service.dart';
import '../services/playlist_service.dart';
import '../services/scan_coordinator.dart';
import '../ui/qingling_ui.dart';
import '../widgets/add_to_playlist_sheet.dart';
import 'prism_shell.dart' show QMiniPlayer;

/// 在线页（边栏「在线」，仅导入音源插件后出现）：
/// 标题「在线」+来源名、搜索框、来源切换 chips、
/// 推荐歌单卡、排行榜、底部简约播放器（现有底栏播放行）。
/// 搜索来源两种：曲库型插件，或内置平台搜索（各平台
/// 公开接口只找歌，播放仍走用户导入的落雪源解析）；
/// 纯落雪源时默认平台搜索。
class OnlineHomePage extends StatefulWidget {
  const OnlineHomePage({super.key});

  @override
  State<OnlineHomePage> createState() => _OnlineHomePageState();
}

class _OnlineHomePageState extends State<OnlineHomePage> {
  String? _sourceId;

  /// 搜索来源：false=曲库型插件，true=内置平台搜索。
  /// 没有曲库型插件（纯落雪源）时强制平台搜索。
  bool _platformMode = false;
  String _platform = 'wy';

  bool get _usePlatform =>
      _platformMode || OnlineService.enabledLibrarySources.isEmpty;
  final _searchController = TextEditingController();
  Timer? _searchDebounce;
  String _query = '';
  int _loadGen = 0;

  bool _loadingHome = false;
  String? _homeError;
  List<OnlinePlaylist> _recommend = const [];
  List<OnlineTopListGroup> _topGroups = const [];
  OnlinePlaylist? _selectedTop;
  List<OnlineSong> _topSongs = const [];
  bool _loadingTopSongs = false;

  bool _searching = false;
  String? _searchError;
  List<OnlineSong> _searchSongs = const [];
  List<OnlinePlaylist> _searchSheets = const [];
  int _searchPage = 1;
  bool _searchEnd = true;

  /// 当前曲库型插件（推荐/排行榜认这类）。
  OnlineSourceMeta? get _source {
    final enabled = OnlineService.enabledLibrarySources;
    if (enabled.isEmpty) return null;
    for (final s in enabled) {
      if (s.id == _sourceId) return s;
    }
    return enabled.first;
  }

  @override
  void initState() {
    super.initState();
    OnlineService.prewarmLx();
    OnlineService.sourcesNotifier.addListener(_sourcesChanged);
    _loadHome();
  }

  @override
  void dispose() {
    OnlineService.sourcesNotifier.removeListener(_sourcesChanged);
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _sourcesChanged() {
    if (!mounted) return;
    // 音源删光：在线入口随之消失，本页直接退回。
    if (!OnlineService.hasAnySource) {
      Navigator.pop(context);
      return;
    }
    setState(() {});
    _loadHome();
  }

  Future<void> _loadHome() async {
    final source = _source;
    if (source == null || _usePlatform) return;
    _sourceId = source.id;
    final gen = ++_loadGen;
    setState(() {
      _loadingHome = true;
      _homeError = null;
    });
    try {
      final results = await Future.wait([
        OnlineService.recommendSheets(source.id),
        OnlineService.topLists(source.id),
      ]);
      if (!mounted || gen != _loadGen) return;
      final recommend = (results[0] as OnlinePage<OnlinePlaylist>).items;
      final groups = results[1] as List<OnlineTopListGroup>;
      setState(() {
        _recommend = recommend;
        _topGroups = groups;
        _selectedTop = groups.isEmpty ? null : groups.first.lists.first;
        _loadingHome = false;
      });
      if (_selectedTop != null) await _loadTopSongs(_selectedTop!);
    } catch (e) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _loadingHome = false;
        _homeError = e is OnlineException ? e.message : '音源加载失败';
      });
    }
  }

  Future<void> _loadTopSongs(OnlinePlaylist top) async {
    setState(() {
      _selectedTop = top;
      _loadingTopSongs = true;
    });
    try {
      final page = await OnlineService.topListSongs(top);
      if (!mounted || _selectedTop?.onlineId != top.onlineId) return;
      setState(() {
        _topSongs = page.items;
        _loadingTopSongs = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingTopSongs = false);
      qSnack(context, e is OnlineException ? e.message : '排行榜加载失败');
    }
  }

  void _clearSearch() {
    _query = '';
    _searchController.clear();
    _searchSongs = const [];
    _searchSheets = const [];
    _searchError = null;
  }

  void _onQueryChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 600), () {
      final q = value.trim();
      if (q == _query) return;
      _query = q;
      if (q.isEmpty) {
        setState(() {
          _searchSongs = const [];
          _searchSheets = const [];
          _searchError = null;
        });
      } else {
        _runSearch(q, page: 1);
      }
    });
  }

  Future<void> _runSearch(String query, {required int page}) async {
    final source = _source;
    if (!_usePlatform && source == null) return;
    setState(() {
      _searching = true;
      _searchError = null;
    });
    try {
      final songs = _usePlatform
          ? await OnlineService.searchPlatform(_platform, query, page: page)
          : await OnlineService.searchSongs(source!.id, query, page: page);
      var sheets = const <OnlinePlaylist>[];
      if (!_usePlatform && page == 1) {
        try {
          sheets = (await OnlineService.searchSheets(source!.id, query)).items;
        } catch (_) {
          sheets = const [];
        }
      }
      if (!mounted || _query != query) return;
      setState(() {
        _searchSongs = page == 1
            ? songs.items
            : [..._searchSongs, ...songs.items];
        if (page == 1) _searchSheets = sheets;
        _searchPage = page;
        _searchEnd = songs.isEnd;
        _searching = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _searchError = e is OnlineException ? e.message : '搜索失败';
      });
    }
  }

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

  void _openSheet(OnlinePlaylist sheet, {required bool isTop}) {
    Navigator.push(
      context,
      QSlidePageRoute(
        builder: (_) => OnlineSongListPage(sheet: sheet, isTopList: isTop),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final source = _source;
    final hasEnabled = OnlineService.enabledSources.isNotEmpty;
    final usePlatform = _usePlatform && hasEnabled;
    return Scaffold(
      backgroundColor: t.page,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 20, 12, 12),
              child: SizedBox(
                height: 44,
                child: Row(
                  children: [
                    QBackButton(size: 44, onTap: () => Navigator.pop(context)),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text('在线', style: t.pageTitle),
                          if (hasEnabled)
                            Text(
                              usePlatform
                                  ? '平台搜索 · ${builtinPlatformLabel(_platform)}'
                                  : source?.platform ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: t.caption,
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (hasEnabled)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: QSearch(
                  hint: usePlatform ? '搜索歌曲' : '搜索歌曲、歌单',
                  controller: _searchController,
                  onChanged: _onQueryChanged,
                ),
              ),
            if (hasEnabled)
              SizedBox(
                height: 40,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  children: [
                    for (final s in OnlineService.enabledLibrarySources) ...[
                      QChip(
                        label: s.platform,
                        selected: !usePlatform && source?.id == s.id,
                        onTap: () {
                          setState(() => _platformMode = false);
                          _sourceId = s.id;
                          _clearSearch();
                          _loadHome();
                        },
                      ),
                      const SizedBox(width: 8),
                    ],
                    QChip(
                      label: '平台搜索',
                      selected: usePlatform,
                      onTap: () {
                        setState(() => _platformMode = true);
                        if (_query.isNotEmpty) _runSearch(_query, page: 1);
                      },
                    ),
                  ],
                ),
              ),
            if (usePlatform)
              SizedBox(
                height: 40,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  children: [
                    for (final platform in builtinPlatformKeys) ...[
                      QChip(
                        label: builtinPlatformLabel(platform),
                        selected: _platform == platform,
                        onTap: () {
                          setState(() => _platform = platform);
                          if (_query.isNotEmpty) {
                            _runSearch(_query, page: 1);
                          }
                        },
                      ),
                      const SizedBox(width: 8),
                    ],
                  ],
                ),
              ),
            Expanded(
              child: !hasEnabled
                  ? const QEmpty(
                      '还没有启用的音源插件\n在设置里导入音源插件后，这里会出现在线内容',
                      icon: QIcons.online,
                    )
                  : _query.isNotEmpty
                  ? _searchBody(t)
                  : usePlatform
                  ? _platformHomeBody(t)
                  : _homeBody(t),
            ),
            // 底部简约播放器：现有底栏播放行，点开进播放页。
            Padding(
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
          ],
        ),
      ),
    );
  }

  /// 平台搜索首页（无关键词时）：说明分工与当前
  /// 解析源状态。平台接口只找歌，播放走落雪解析；
  /// 没有对应解析源时明示能搜不能播。
  Widget _platformHomeBody(QTokens t) {
    final lxSources = OnlineService.enabledLxSources;
    final label = builtinPlatformLabel(_platform);
    final hasResolver = OnlineService.hasResolverForPlatform(_platform);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      children: [
        QCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              QSection('$label搜索'),
              Text(
                '在上方输入关键词，从$label公开接口搜索歌曲；'
                '也可以切换其他平台。歌单链接导入在歌单页，'
                '同样走平台接口解析。',
                style: t.rowSub,
              ),
              const SizedBox(height: 8),
              Text(
                hasResolver
                    ? '播放地址由已导入的落雪源解析，首次点播可能要等几秒。'
                    : lxSources.isEmpty
                    ? '当前没有播放解析源：可以搜索，但点播会提示'
                          '导入落雪源后才能播放。'
                    : '已导入的落雪源不支持$label解析：可以搜索，'
                          '但$label歌曲暂时播不了，可切换到它支持的平台。',
                style: t.rowSub,
              ),
              if (lxSources.isNotEmpty) ...[
                const SizedBox(height: 12),
                for (final meta in lxSources)
                  QRow(
                    leading: const QIconTile(QIcons.sourcePlugin),
                    title: meta.platform,
                    subtitle: [
                      '落雪源 · 播放解析',
                      if (meta.lxSources.isNotEmpty)
                        '支持 ${meta.lxSources.keys.map((k) => lxPlatformLabels[k] ?? k).join('、')}',
                    ].join(' · '),
                  ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _homeBody(QTokens t) {
    if (_loadingHome) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_homeError != null) {
      return QEmpty(
        _homeError!,
        icon: QIcons.warning,
        actionLabel: '重试',
        onAction: _loadHome,
      );
    }
    final allTops = [for (final g in _topGroups) ...g.lists];
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      children: [
        if (_recommend.isNotEmpty) ...[
          const QSection('推荐歌单'),
          SizedBox(
            height: 196,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: _recommend.length,
              separatorBuilder: (_, _) => const SizedBox(width: 12),
              itemBuilder: (context, i) =>
                  _sheetCard(t, _recommend[i], width: 132),
            ),
          ),
          const SizedBox(height: 14),
        ],
        if (allTops.isNotEmpty) ...[
          Row(
            children: [
              const Expanded(child: QSection('排行榜')),
              if (_selectedTop != null)
                QButton(
                  label: '查看全部',
                  secondary: true,
                  compact: true,
                  onTap: () => _openSheet(_selectedTop!, isTop: true),
                ),
            ],
          ),
          if (allTops.length > 1)
            SizedBox(
              height: 40,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  for (final top in allTops) ...[
                    QChip(
                      label: top.title,
                      selected: _selectedTop?.onlineId == top.onlineId,
                      onTap: () => _loadTopSongs(top),
                    ),
                    const SizedBox(width: 8),
                  ],
                ],
              ),
            ),
          const SizedBox(height: 6),
          QCard(
            child: _loadingTopSongs
                ? const SizedBox(
                    height: 160,
                    child: Center(child: CircularProgressIndicator()),
                  )
                : _topSongs.isEmpty
                ? const QEmpty('这个榜单暂时没有歌曲', icon: QIcons.music, compact: true)
                : Column(
                    children: [
                      for (var i = 0; i < _topSongs.length && i < 10; i++)
                        OnlineSongRow(
                          song: _topSongs[i],
                          rank: i + 1,
                          onTap: () => _playSongs(_topSongs, i),
                        ),
                    ],
                  ),
          ),
        ],
        if (_recommend.isEmpty && allTops.isEmpty)
          const QEmpty('这个音源没有推荐歌单与排行榜\n可以用上方搜索找歌', icon: QIcons.online),
      ],
    );
  }

  Widget _searchBody(QTokens t) {
    if (_searching && _searchSongs.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_searchError != null) {
      return QEmpty(
        _searchError!,
        icon: QIcons.warning,
        actionLabel: '重试',
        onAction: () => _runSearch(_query, page: 1),
      );
    }
    if (_searchSongs.isEmpty && _searchSheets.isEmpty) {
      return const QEmpty('没有找到相关内容', icon: QIcons.search);
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      children: [
        if (_searchSheets.isNotEmpty) ...[
          const QSection('歌单'),
          SizedBox(
            height: 196,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: _searchSheets.length,
              separatorBuilder: (_, _) => const SizedBox(width: 12),
              itemBuilder: (context, i) =>
                  _sheetCard(t, _searchSheets[i], width: 132),
            ),
          ),
          const SizedBox(height: 14),
        ],
        const QSection('歌曲'),
        QCard(
          child: Column(
            children: [
              for (var i = 0; i < _searchSongs.length; i++)
                OnlineSongRow(
                  song: _searchSongs[i],
                  onTap: () => _playSongs(_searchSongs, i),
                ),
              if (!_searchEnd)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: QButton(
                    label: _searching ? '加载中…' : '加载更多',
                    secondary: true,
                    onTap: _searching
                        ? null
                        : () => _runSearch(_query, page: _searchPage + 1),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _sheetCard(QTokens t, OnlinePlaylist sheet, {required double width}) {
    final meta = [
      if (sheet.playCount != null) '${formatPlayCount(sheet.playCount!)}次播放',
      if (sheet.songCount != null) '${sheet.songCount}首',
    ].join(' · ');
    return QPress(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _openSheet(sheet, isTop: false),
        child: SizedBox(
          width: width,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              OnlineCover(artworkUrl: sheet.artworkUrl, size: width),
              const SizedBox(height: 8),
              Text(
                sheet.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: t.titleSm,
              ),
              if (meta.isNotEmpty) ...[
                const SizedBox(height: 3),
                Text(meta, maxLines: 1, style: t.caption),
              ],
            ],
          ),
        ),
      ),
    );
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
              OnlineCover(artworkUrl: song.artworkUrl, size: 48),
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
                icon: Icon(
                  QIcons.heart,
                  size: 20,
                  color: fav ? const Color(0xFFFF4D6D) : t.muted,
                ),
                tooltip: fav ? '取消收藏' : '收藏到我喜欢',
                onPressed: () async {
                  final added = await PlaylistService.toggleFavorite(songFile);
                  if (context.mounted) {
                    qSnack(context, added ? '已收藏到「我喜欢」' : '已取消收藏');
                  }
                },
              ),
              IconButton(
                icon: Icon(QIcons.more, size: 20, color: t.muted),
                tooltip: '加入歌单',
                onPressed: () => showAddToPlaylistSheet(context, songFile),
              ),
            ],
          ),
          onTap: onTap,
        );
      },
    );
  }
}

/// 在线歌单/排行榜详情：歌曲列表下钻，点歌整单进队列。
class OnlineSongListPage extends StatefulWidget {
  const OnlineSongListPage({
    super.key,
    required this.sheet,
    this.isTopList = false,
  });
  final OnlinePlaylist sheet;
  final bool isTopList;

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
      final result = widget.isTopList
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

/// 音源管理（设置 → 音源）：只有导入接口与已导入列表。
/// 不内置、不推荐、不托管任何具体音源插件。
class SourceSettingsPage extends StatelessWidget {
  const SourceSettingsPage({super.key});

  Future<void> _import(BuildContext context) async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['js'],
    );
    final path = result?.files.single.path;
    if (path == null || !context.mounted) return;
    // 导入前可信提示：插件是代码、可联网，只导入可信来源。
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
    try {
      final meta = await OnlineService.importPluginFile(path);
      if (context.mounted) {
        qSnack(context, '已导入音源插件「${meta.platform}」');
      }
    } catch (e) {
      if (context.mounted) {
        qSnack(context, e is OnlineException ? e.message : '导入失败');
      }
    }
  }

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
    return QPage(
      title: '音源',
      child: ValueListenableBuilder<List<OnlineSourceMeta>>(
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
                                  onPressed: () =>
                                      _editVariables(context, meta),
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
              QCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const QSection('导入'),
                    QRow(
                      leading: const QIconTile(QIcons.download),
                      title: '导入音源插件',
                      subtitle: '选择插件文件（.js），支持 MusicFree 与落雪源，导入后可在边栏进入「在线」',
                      trailing: const QChevron(),
                      onTap: () => _import(context),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
