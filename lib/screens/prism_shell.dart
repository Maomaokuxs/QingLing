import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../models/song_file.dart';
import '../services/app_version.dart';
import '../services/ignore_service.dart';
import '../services/pinyin_initial.dart';
import '../services/player_service.dart';
import '../services/scan_coordinator.dart';
import '../services/settings_service.dart';
import '../services/update_service.dart';
import '../ui/qingling_ui.dart';
import '../widgets/song_details_sheet.dart';
import '../widgets/update_prompt.dart';
import 'about_screen.dart';
import 'dir_stats_screen.dart';
import 'export_lists_screen.dart';
import 'home_screen.dart';
import 'lrc_dedup_screen.dart';
import 'settings_screen.dart';
import 'trash_screen.dart';

/// 新三页：曲库 / 整理 / 我的，严格对照当前 mock
/// flclash-motion-optimized.html。旧页面只作功能入口。
class PrismShell extends StatefulWidget {
  const PrismShell({super.key});
  @override
  State<PrismShell> createState() => _PrismShellState();
}

class _PrismShellState extends State<PrismShell> {
  final coordinator = ScanCoordinator();
  final _pageController = PageController();
  int _tab = 0;
  bool _hasMini = PlayerService.instance.current != null;

  void _playerChanged() {
    final has = PlayerService.instance.current != null;
    if (has != _hasMini && mounted) setState(() => _hasMini = has);
  }

  @override
  void initState() {
    super.initState();
    coordinator.addListener(_changed);
    PlayerService.instance.addListener(_playerChanged);
    coordinator.onScanError = (e) {
      if (mounted) qSnack(context, '扫描失败，详情见诊断导出');
    };
    coordinator.loadCachedSongs();
    coordinator.maybeAutoScan();
    _maybeCheckUpdate();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _maybeCheckUpdate() async {
    if (!SettingsService.updateCheckOnStartupNotifier.value) return;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final result = await UpdateService.checkForUpdate();
      if (!mounted) return;
      if (result.status == UpdateStatus.available && result.info != null) {
        showUpdatePrompt(context, result.info!);
      }
    });
  }

  @override
  void dispose() {
    coordinator.removeListener(_changed);
    PlayerService.instance.removeListener(_playerChanged);
    _pageController.dispose();
    coordinator.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: t.dark ? Brightness.light : Brightness.dark,
        statusBarBrightness: t.dark ? Brightness.dark : Brightness.light,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarIconBrightness: t.dark
            ? Brightness.light
            : Brightness.dark,
      ),
      child: Scaffold(
        backgroundColor: t.page,
        // 内容延伸到悬浮播放条与底栏下方，滚动时从玻璃下穿过。
        extendBody: true,
        body: SafeArea(
          top: false,
          bottom: false,
          // 整页横向平移（mock .screen translateX），不淡入淡出。
          child: PageView(
            controller: _pageController,
            physics: const PageScrollPhysics(parent: ClampingScrollPhysics()),
            onPageChanged: (i) {
              if (i != _tab) setState(() => _tab = i);
            },
            children: [
              _KeepAlivePage(child: _LibraryPage(coordinator: coordinator)),
              _KeepAlivePage(child: _OrganizePage(coordinator: coordinator)),
              _KeepAlivePage(child: _MinePage(coordinator: coordinator)),
            ],
          ),
        ),
        bottomNavigationBar: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const QMiniPlayer(),
                QFloatingNav(
                  index: _tab,
                  onChanged: (i) {
                    if (i == _tab) return;
                    setState(() => _tab = i);
                    // 不用过冲弹性曲线：过冲段会被 PageView 钳制，
                    // 表现为某些方向没有平移动画；统一 easeOutCubic，
                    // 三页任意方向同款整页横向平移。
                    _pageController.animateToPage(
                      i,
                      duration: const Duration(milliseconds: 420),
                      curve: Curves.easeOutCubic,
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 三页保活：切页动画中不重建页面，避免掉帧看起来像没动画。
class _KeepAlivePage extends StatefulWidget {
  const _KeepAlivePage({required this.child});
  final Widget child;
  @override
  State<_KeepAlivePage> createState() => _KeepAlivePageState();
}

class _KeepAlivePageState extends State<_KeepAlivePage>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  @override
  Widget build(BuildContext context) {
    super.build(context);
    return RepaintBoundary(child: widget.child);
  }
}

/// 三页列表底部留白：悬浮底栏高 68 + 边距，迷你播放条出现时
/// 再加其高度（约 78），确保最后一项能滚到悬浮层上方完整露出。
double _pageBottomInset() => PlayerService.instance.current == null ? 104 : 182;

void _push(BuildContext context, Widget page) =>
    Navigator.push(context, MaterialPageRoute(builder: (_) => page));

/// 进重复决策页；页内重扫一律退回整理页原地扫描，
/// 不再在旧页面显示扫描进度。
void _pushDecision(BuildContext context, ScanCoordinator coordinator) {
  Navigator.push(
    context,
    MaterialPageRoute(
      builder: (_) => HomeScreen(
        coordinator: coordinator,
        onRescanInOrganize: () {
          Navigator.pop(context);
          coordinator.scan();
        },
      ),
    ),
  );
}

// ---------------- 曲库（home-mock 定版） ----------------

class _LibraryPage extends StatefulWidget {
  const _LibraryPage({required this.coordinator});
  final ScanCoordinator coordinator;
  @override
  State<_LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<_LibraryPage>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  String _query = '';
  bool _searchOpen = false;
  final _scroll = ScrollController();
  String _currentLetter = '';
  DateTime? _letterLockUntil;

  static const _rowHeight = 74.0;
  static const _letters = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ#';

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  String _nameOf(SongFile s) => s.title.isEmpty ? s.displayName : s.title;

  /// 曲库自己的排序：名称首字母拼音序，同字母内名称序，路径定序。
  /// 播放队列与右侧索引共用同一顺序。
  List<SongFile> _filtered() {
    final q = _query.trim().toLowerCase();
    final list = q.isEmpty
        ? widget.coordinator.allSongs.toList()
        : widget.coordinator.allSongs
              .where(
                (s) =>
                    s.title.toLowerCase().contains(q) ||
                    s.artist.toLowerCase().contains(q) ||
                    s.album.toLowerCase().contains(q),
              )
              .toList();
    list.sort((a, b) {
      final byName = compareByNameInitial(_nameOf(a), _nameOf(b));
      return byName != 0 ? byName : a.path.compareTo(b.path);
    });
    return list;
  }

  /// 格式并入副信息：歌手 · 专辑 · 格式（无损写格式名，有损带码率）。
  String _subtitle(SongFile s) {
    final ext = s.extension.toLowerCase();
    final fmt = (ext == 'flac' || ext == 'wav' || ext == 'aiff')
        ? ext.toUpperCase()
        : s.bitrateKbps > 0
        ? '${ext.toUpperCase()} ${s.bitrateKbps}k'
        : ext.toUpperCase();
    return [
      if (s.artist.isNotEmpty) s.artist,
      if (s.album.isNotEmpty) s.album,
      if (fmt.isNotEmpty) fmt,
      if (s.isFakeLossless) '疑似假无损',
    ].join(' · ');
  }

  void _jumpToLetter(String letter, List<SongFile> songs) {
    // 短列表滚不到目标位置时高亮也立即切到所点字母；
    // 无歌字母跳到其后最近有歌处（没有则列表末尾）。
    setState(() => _currentLetter = letter);
    _letterLockUntil = DateTime.now().add(const Duration(milliseconds: 800));
    if (songs.isEmpty || !_scroll.hasClients) return;
    var i = songs.indexWhere(
      (s) =>
          _letters.indexOf(nameInitial(_nameOf(s))) >= _letters.indexOf(letter),
    );
    if (i < 0) i = songs.length - 1;
    final target = (i * _rowHeight).clamp(
      0.0,
      _scroll.position.maxScrollExtent,
    );
    _scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeOutCubic,
    );
  }

  void _onScroll(List<SongFile> songs) {
    if (_letterLockUntil != null &&
        DateTime.now().isBefore(_letterLockUntil!)) {
      return;
    }
    if (songs.isEmpty || !_scroll.hasClients) return;
    final i = (_scroll.offset / _rowHeight).floor().clamp(0, songs.length - 1);
    final letter = nameInitial(_nameOf(songs[i]));
    if (letter != _currentLetter) setState(() => _currentLetter = letter);
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final songs = _filtered();
    final player = PlayerService.instance;
    final present = {for (final s in songs) nameInitial(_nameOf(s))};
    if (_currentLetter.isEmpty && songs.isNotEmpty) {
      _currentLetter = nameInitial(_nameOf(songs.first));
    }
    return Container(
      color: t.card,
      child: Column(
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              20,
              MediaQuery.paddingOf(context).top + 20,
              12,
              12,
            ),
            child: Row(
              children: [
                Text(
                  '曲库',
                  style: TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w900,
                    color: t.text,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '${songs.length} 首',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: t.muted,
                  ),
                ),
                const Spacer(),
                GestureDetector(
                  onTap: () => setState(() {
                    _searchOpen = !_searchOpen;
                    if (!_searchOpen) _query = '';
                  }),
                  child: Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: t.page,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      _searchOpen ? QIcons.check : QIcons.search,
                      size: 20,
                      color: t.muted,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_searchOpen)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
              child: QSearch(
                hint: '搜索歌曲、歌手、专辑',
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
          Expanded(
            child: songs.isEmpty
                ? QEmpty(
                    widget.coordinator.allSongs.isEmpty
                        ? '共 0 首\n曲库为空，去整理页扫描'
                        : '没有匹配的歌曲',
                  )
                : Stack(
                    children: [
                      ListenableBuilder(
                        listenable: player,
                        builder: (context, _) =>
                            NotificationListener<ScrollNotification>(
                              onNotification: (_) {
                                _onScroll(songs);
                                return false;
                              },
                              child: ListView.builder(
                                controller: _scroll,
                                padding: EdgeInsets.only(
                                  bottom: player.current == null ? 92 : 170,
                                ),
                                itemCount: songs.length + 1,
                                itemBuilder: (ctx, i) {
                                  if (i == songs.length) {
                                    return SizedBox(
                                      height: 26,
                                      child: Center(
                                        child: Text(
                                          '已经到底了',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700,
                                            color: t.muted,
                                          ),
                                        ),
                                      ),
                                    );
                                  }
                                  final s = songs[i];
                                  final isCurrent =
                                      player.current?.path == s.path;
                                  return Container(
                                    key: ValueKey(s.path),
                                    height: _rowHeight,
                                    decoration: BoxDecoration(
                                      color: isCurrent
                                          ? t.accentSofter
                                          : Colors.transparent,
                                      border: Border(
                                        bottom: BorderSide(
                                          color: t.divider,
                                          width: 1,
                                        ),
                                      ),
                                    ),
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: () async {
                                        try {
                                          await player.playQueue(songs, i);
                                        } catch (_) {
                                          if (ctx.mounted) {
                                            qSnack(ctx, '无法播放这首歌');
                                          }
                                        }
                                      },
                                      onLongPress: () => showSongDetailsSheet(
                                        ctx,
                                        s,
                                        onPreview: player.toggle,
                                        playing: player.playing,
                                      ),
                                      child: Padding(
                                        // 右侧留索引栏空间
                                        padding: const EdgeInsets.fromLTRB(
                                          20,
                                          11,
                                          48,
                                          11,
                                        ),
                                        child: Row(
                                          children: [
                                            QCover(
                                              seed: s.path.hashCode,
                                              size: 52,
                                            ),
                                            const SizedBox(width: 14),
                                            Expanded(
                                              child: Column(
                                                mainAxisAlignment:
                                                    MainAxisAlignment.center,
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  Text(
                                                    _nameOf(s),
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 17,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                      color: isCurrent
                                                          ? t.primary
                                                          : t.text,
                                                    ),
                                                  ),
                                                  const SizedBox(height: 3),
                                                  Text(
                                                    _subtitle(s),
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 13,
                                                      color: t.muted,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                            if (isCurrent && player.playing)
                                              const Padding(
                                                padding: EdgeInsets.only(
                                                  right: 6,
                                                ),
                                                child: QEqBars(),
                                              ),
                                            // 裸三点：实心图标无圆形包裹
                                            GestureDetector(
                                              behavior: HitTestBehavior.opaque,
                                              onTap: () => showSongDetailsSheet(
                                                ctx,
                                                s,
                                                onPreview: player.toggle,
                                                playing: player.playing,
                                              ),
                                              child: Padding(
                                                padding: const EdgeInsets.all(
                                                  8,
                                                ),
                                                child: Icon(
                                                  QIcons.more,
                                                  size: 22,
                                                  color: t.muted,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                      ),
                      // 右侧首字母索引 A-Z + #
                      Positioned(
                        right: 0,
                        top: 0,
                        bottom: player.current == null ? 92 : 170,
                        width: 44,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            for (final letter in _letters.split(''))
                              GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () => _jumpToLetter(letter, songs),
                                child: Container(
                                  width: 30,
                                  height: 30,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: letter == _currentLetter
                                        ? t.primary
                                        : Colors.transparent,
                                  ),
                                  child: Text(
                                    letter,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w800,
                                      color: letter == _currentLetter
                                          ? Colors.white
                                          : present.contains(letter)
                                          ? t.muted
                                          : t.muted.withValues(alpha: 0.3),
                                    ),
                                  ),
                                ),
                              ),
                          ],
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

// ---------------- 整理（仪表盘） ----------------

class _OrganizePage extends StatelessWidget {
  const _OrganizePage({required this.coordinator});
  final ScanCoordinator coordinator;

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final totalBytes = coordinator.allSongs.fold<int>(
      0,
      (a, s) => a + s.sizeBytes,
    );
    final fakeCount = coordinator.allSongs
        .where((s) => s.isFakeLossless)
        .length;
    return ListView(
      padding: EdgeInsets.fromLTRB(
        20,
        MediaQuery.paddingOf(context).top + 22,
        20,
        _pageBottomInset(),
      ),
      children: [
        const QPageTitle('整理'),
        // mock .hero：仪表盘卡，样式由外观「仪表盘样式」决定，数据全部真实。
        ValueListenableBuilder<String>(
          valueListenable: SettingsService.dashboardStyleNotifier,
          builder: (context, dashStyle, _) {
            final night = dashStyle == 'night';
            final vinyl = dashStyle == 'vinyl';
            final heroText = night ? Colors.white : t.text;
            final heroMuted = night
                ? Colors.white.withValues(alpha: 0.72)
                : t.muted;
            return ClipRRect(
              borderRadius: BorderRadius.circular(QTokens.heroRadius),
              child: Container(
                color: night ? const Color(0xFF0E4D8F) : t.card,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: QDashboardGeo(
                        scanning: coordinator.scanning,
                        style: dashStyle,
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            coordinator.scanning
                                ? '正在扫描 · 已找到 ${coordinator.scanFound} 首'
                                : '曲库状态 · ${coordinator.status}',
                            style: TextStyle(fontSize: 13, color: heroMuted),
                          ),
                          const SizedBox(height: 6),
                          RichText(
                            text: TextSpan(
                              style: TextStyle(color: heroText),
                              children: [
                                TextSpan(
                                  text:
                                      '${coordinator.scanning ? coordinator.scanFound : coordinator.totalSongs}',
                                  style: const TextStyle(
                                    fontSize: 44,
                                    fontWeight: FontWeight.w800,
                                    height: 1.04,
                                    letterSpacing: -2,
                                  ),
                                ),
                                const TextSpan(
                                  text: ' 首歌曲',
                                  style: TextStyle(
                                    fontSize: 17,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '占用 ${qFmtBytes(totalBytes)}',
                            style: TextStyle(fontSize: 13, color: heroMuted),
                          ),
                          const SizedBox(height: 14),
                          // 统计格固定行高 74：数字 21 + 间距 3 + 标签 12 + 上下内边距 20
                          // 实测需 70，旧 GridView childAspectRatio 3.1 把格压到约 50，
                          // 标签溢出到胶囊外与下一行重叠。固定高度不随屏宽漂移。
                          Row(
                            children: [
                              Expanded(
                                child: SizedBox(
                                  height: 74,
                                  child: _stat(
                                    context,
                                    night: night,
                                    '${coordinator.groups.length} 组',
                                    '重复歌曲待处理',
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: SizedBox(
                                  height: 74,
                                  child: _stat(
                                    context,
                                    night: night,
                                    qFmtBytes(coordinator.totalSelectedBytes),
                                    '预计可释放',
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Expanded(
                                child: SizedBox(
                                  height: 74,
                                  child: _stat(
                                    context,
                                    '$fakeCount 首',
                                    '疑似假无损',
                                    night: night,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: SizedBox(
                                  height: 74,
                                  child: _stat(
                                    context,
                                    night: night,
                                    '${coordinator.totalSelected} 首',
                                    '已选待删除',
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 13),
                          Row(
                            children: [
                              Expanded(
                                child: QButton(
                                  label: '开始整理',
                                  bgOverride: night
                                      ? Colors.white
                                      : vinyl
                                      ? const Color(0xFF17212B)
                                      : null,
                                  fgOverride: night
                                      ? const Color(0xFF0E4D8F)
                                      : vinyl
                                      ? Colors.white
                                      : null,
                                  onTap: coordinator.scanning
                                      ? null
                                      : () =>
                                            _pushDecision(context, coordinator),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: QButton(
                                  label: coordinator.scanning ? '扫描中' : '重新扫描',
                                  secondary: true,
                                  bgOverride: night
                                      ? Colors.white.withValues(alpha: 0.18)
                                      : vinyl
                                      ? const Color(0xFFEEF3F8)
                                      : null,
                                  fgOverride: night
                                      ? Colors.white
                                      : vinyl
                                      ? const Color(0xFF17212B)
                                      : null,
                                  onTap: coordinator.scanning
                                      ? null
                                      : coordinator.scan,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
        // 空状态：四格统计保留显示 0（状态信息）；待处理队列无数据整段隐藏，
        // 不留空白占位；工具入口是功能入口，始终保留。
        if (coordinator.groups.isEmpty && fakeCount == 0) ...[
          const SizedBox(height: 14),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(
              '曲库很干净，没有待处理项',
              style: TextStyle(fontSize: 13, color: t.muted),
            ),
          ),
        ] else ...[
          const SizedBox(height: 14),
          QCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const QSection('待处理'),
                if (coordinator.groups.isNotEmpty)
                  QRow(
                    leading: const QIconTile(
                      QIcons.copy,
                      shape: QTileShape.circle,
                    ),
                    title: '重复歌曲',
                    subtitle: '${coordinator.groups.length} 组 · 宁可漏过，不可错选',
                    trailing: const QChevron(),
                    onTap: coordinator.scanning
                        ? null
                        : () => _pushDecision(context, coordinator),
                  ),
                if (fakeCount > 0)
                  QRow(
                    leading: const QIconTile(
                      QIcons.waveform,
                      shape: QTileShape.leaf,
                    ),
                    title: '假无损检测',
                    subtitle: '$fakeCount 首疑似转制 FLAC',
                    trailing: const QChevron(),
                    onTap: coordinator.scanning
                        ? null
                        : () => _pushDecision(context, coordinator),
                  ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 14),
        QCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const QSection('工具'),
              QRow(
                leading: const QIconTile(QIcons.lyrics, shape: QTileShape.arch),
                title: '歌词去重',
                subtitle: '内容相同的歌词文件',
                trailing: const QChevron(),
                onTap: () => _push(context, const LrcDedupScreen()),
              ),
              QRow(
                leading: const QIconTile(QIcons.recycle),
                title: '回收站',
                subtitle:
                    '可恢复 · ${SettingsService.trashRetentionDaysNotifier.value} 天自动清理',
                trailing: const QChevron(),
                onTap: () => _push(context, const TrashScreen()),
              ),
              QRow(
                leading: const QIconTile(QIcons.list),
                title: '导出清单',
                subtitle: '删除记录与历史清单',
                trailing: const QChevron(),
                onTap: () => _push(
                  context,
                  ExportListsScreen(groups: coordinator.groups),
                ),
              ),
              QRow(
                leading: const QIconTile(QIcons.chart),
                title: '目录统计',
                subtitle: '按目录查看重复分布与占用',
                trailing: const QChevron(),
                onTap: () => _push(
                  context,
                  DirStatsScreen(
                    groups: coordinator.groups,
                    totalBytes: totalBytes,
                  ),
                ),
              ),
              // 忽略的分组无数据时整行隐藏（IgnoredGroupsTile 内部按空返回占位，
              // 这里用 ValueListenableBuilder 在外层拦截）。
              ValueListenableBuilder<Set<String>>(
                valueListenable: IgnoreService.ignored,
                builder: (context, ignored, _) => ignored.isEmpty
                    ? const SizedBox.shrink()
                    : const IgnoredGroupsTile(),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _stat(
    BuildContext context,
    String value,
    String label, {
    bool night = false,
  }) {
    final t = QTokens.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: night ? Colors.white.withValues(alpha: 0.13) : t.page,
        borderRadius: BorderRadius.circular(QTokens.statRadius),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 21,
              fontWeight: FontWeight.w800,
              color: night ? Colors.white : t.text,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: night ? Colors.white.withValues(alpha: 0.72) : t.muted,
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------- 我的 ----------------

class _MinePage extends StatelessWidget {
  const _MinePage({required this.coordinator});
  final ScanCoordinator coordinator;

  @override
  Widget build(BuildContext context) {
    final totalBytes = coordinator.allSongs.fold<int>(
      0,
      (a, s) => a + s.sizeBytes,
    );
    return ListView(
      padding: EdgeInsets.fromLTRB(
        20,
        MediaQuery.paddingOf(context).top + 22,
        20,
        _pageBottomInset(),
      ),
      children: [
        const QPageTitle('我的'),
        QCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const QSection('数据'),
              const BackupTile(),
              const DataDirTile(),
            ],
          ),
        ),
        const SizedBox(height: 14),
        QCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const QSection('外观'),
              const AccentColorTile(),
              const ThemeModeTile(),
              const FontFamilyTile(),
              const DashboardStyleTile(),
              const PredictiveBackTile(),
            ],
          ),
        ),
        const SizedBox(height: 14),
        QCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const QSection('扫描'),
              QRow(
                leading: const QIconTile(QIcons.radar, shape: QTileShape.arch),
                title: '扫描设置',
                subtitle: '扫描范围、识别与保留规则',
                trailing: const QChevron(),
                onTap: () => _push(
                  context,
                  SettingsScreen(
                    dirGroups: coordinator.groups,
                    totalBytes: totalBytes,
                  ),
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
              const QSection('应用'),
              const UpdateCheckTile(),
              FutureBuilder<String>(
                future: AppVersion.display(),
                builder: (context, snap) => QRow(
                  leading: const QIconTile(
                    QIcons.info,
                    shape: QTileShape.circle,
                  ),
                  title: '关于',
                  subtitle: '版本 ${snap.data ?? ''} · 检查更新 · 开源许可',
                  trailing: const QChevron(),
                  onTap: () => _push(context, const AboutScreen()),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// ---------------- 播放条与全屏播放 ----------------

/// 迷你播放条：prism 液态玻璃白条（mock .mini），
/// 顶部高亮色进度线，封面大圆角方形，播放钮高亮色圆形。
class QMiniPlayer extends StatelessWidget {
  const QMiniPlayer({super.key});
  @override
  Widget build(BuildContext context) {
    final player = PlayerService.instance;
    final t = QTokens.of(context);
    final scheme = prism.Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: player,
      builder: (context, _) {
        final song = player.current;
        if (song == null) return const SizedBox.shrink();
        final dur = player.duration.inMilliseconds;
        final frac = dur > 0
            ? (player.position.inMilliseconds / dur).clamp(0.0, 1.0)
            : 0.0;
        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: prism.ElasticPress(
            child: GestureDetector(
              onTap: () => _push(context, const NowPlayingPage()),
              behavior: HitTestBehavior.opaque,
              child: prism.LiquidGlass(
                style: prism.LiquidGlassStyle.regular(scheme),
                borderRadius: BorderRadius.circular(QTokens.miniRadius),
                shadows: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: t.dark ? 0.28 : 0.10),
                    blurRadius: 24,
                    offset: const Offset(0, 8),
                  ),
                ],
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(QTokens.miniRadius),
                  child: Stack(
                    children: [
                      Positioned(
                        top: 0,
                        left: 18,
                        right: 18,
                        child: LayoutBuilder(
                          builder: (context, constraints) => Stack(
                            children: [
                              Container(
                                height: 3,
                                decoration: BoxDecoration(
                                  color: t.divider,
                                  borderRadius: BorderRadius.circular(99),
                                ),
                              ),
                              Container(
                                height: 3,
                                width: constraints.maxWidth * frac,
                                decoration: BoxDecoration(
                                  color: t.primary,
                                  borderRadius: BorderRadius.circular(99),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
                        child: Row(
                          children: [
                            QCover(seed: song.path.hashCode, size: 46),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    song.title.isEmpty
                                        ? song.displayName
                                        : song.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                      color: t.text,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    song.artist,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: t.muted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            prism.ElasticPress(
                              child: GestureDetector(
                                onTap: player.toggle,
                                behavior: HitTestBehavior.opaque,
                                child: Container(
                                  width: 46,
                                  height: 46,
                                  decoration: BoxDecoration(
                                    color: t.primary,
                                    shape: BoxShape.circle,
                                    boxShadow: [
                                      BoxShadow(
                                        color: t.primary.withValues(
                                          alpha: 0.34,
                                        ),
                                        blurRadius: 22,
                                        offset: const Offset(0, 10),
                                      ),
                                    ],
                                  ),
                                  child: Icon(
                                    player.playing ? QIcons.pause : QIcons.play,
                                    color: Colors.white,
                                    size: 20,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            prism.ElasticPress(
                              child: GestureDetector(
                                onTap: player.skipToNext,
                                behavior: HitTestBehavior.opaque,
                                child: SizedBox(
                                  width: 38,
                                  height: 46,
                                  child: Icon(
                                    QIcons.next,
                                    color: t.text,
                                    size: 20,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class NowPlayingPage extends StatelessWidget {
  const NowPlayingPage({super.key});
  String _fmt(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final player = PlayerService.instance;
    final t = QTokens.of(context);
    return Scaffold(
      backgroundColor: t.page,
      body: SafeArea(
        child: ListenableBuilder(
          listenable: player,
          builder: (context, _) {
            final song = player.current;
            if (song == null) return const QEmpty('没有正在播放的歌曲');
            final dur = player.duration;
            final pos = player.position > dur ? dur : player.position;
            final frac = dur.inMilliseconds > 0
                ? pos.inMilliseconds / dur.inMilliseconds
                : 0.0;
            return Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
              child: Column(
                children: [
                  Row(
                    children: [
                      QIconButton(
                        icon: QIcons.arrowDown,
                        onTap: () => Navigator.pop(context),
                      ),
                      Expanded(
                        child: Text(
                          '正在播放',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            color: t.text,
                          ),
                        ),
                      ),
                      QIconButton(
                        icon: QIcons.more,
                        onTap: () => showSongDetailsSheet(
                          context,
                          song,
                          onPreview: player.toggle,
                          playing: player.playing,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  // 大封面与列表同形：大圆角方形，高亮色渐变 + Q 环几何。
                  AspectRatio(
                    aspectRatio: 332 / 286,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(QTokens.albumRadius),
                      child: Container(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [
                              Color.alphaBlend(
                                t.primary.withValues(alpha: 0.52),
                                Colors.white,
                              ),
                              t.primary,
                            ],
                          ),
                        ),
                        child: Stack(
                          children: [
                            Center(
                              child: Container(
                                width: 205,
                                height: 205,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: Colors.white.withValues(alpha: 0.88),
                                    width: 30,
                                  ),
                                ),
                              ),
                            ),
                            Center(
                              child: Transform.translate(
                                offset: const Offset(48, 58),
                                child: Transform.rotate(
                                  angle: 0.73,
                                  child: Container(
                                    width: 84,
                                    height: 22,
                                    decoration: BoxDecoration(
                                      color: Colors.white,
                                      borderRadius: BorderRadius.circular(99),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const Center(
                              child: Text(
                                'QINGLING',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 3,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 24),
                  Text(
                    song.title.isEmpty ? song.displayName : song.title,
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 26,
                      fontWeight: FontWeight.w800,
                      color: t.text,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    [
                      if (song.artist.isNotEmpty) song.artist,
                      if (song.album.isNotEmpty) song.album,
                      song.extension.toUpperCase(),
                    ].join(' · '),
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: t.muted),
                  ),
                  const SizedBox(height: 22),
                  prism.Slider(
                    value: frac.clamp(0.0, 1.0),
                    onChanged: (v) => player.seekTo(
                      Duration(milliseconds: (v * dur.inMilliseconds).round()),
                    ),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(_fmt(pos), style: t.caption),
                      Text(_fmt(dur), style: t.caption),
                    ],
                  ),
                  const SizedBox(height: 18),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      IconButton(
                        iconSize: 26,
                        onPressed: player.skipToPrevious,
                        icon: Icon(QIcons.previous, color: t.text),
                      ),
                      const SizedBox(width: 28),
                      prism.ElasticPress(
                        child: GestureDetector(
                          onTap: player.toggle,
                          behavior: HitTestBehavior.opaque,
                          child: Container(
                            width: 78,
                            height: 78,
                            decoration: BoxDecoration(
                              color: t.primary,
                              shape: BoxShape.circle,
                              boxShadow: [
                                BoxShadow(
                                  color: t.primary.withValues(alpha: 0.34),
                                  blurRadius: 28,
                                  offset: const Offset(0, 12),
                                ),
                              ],
                            ),
                            child: Icon(
                              player.playing ? QIcons.pause : QIcons.play,
                              color: Colors.white,
                              size: 30,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 28),
                      IconButton(
                        iconSize: 26,
                        onPressed: player.skipToNext,
                        icon: Icon(QIcons.next, color: t.text),
                      ),
                    ],
                  ),
                  const SizedBox(height: 18),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      for (final m in PlayMode.values) ...[
                        QChip(
                          label: m.label,
                          selected: player.mode == m,
                          onTap: () async {
                            while (player.mode != m) {
                              await player.cycleMode();
                            }
                          },
                        ),
                        const SizedBox(width: 8),
                      ],
                    ],
                  ),
                  const Spacer(),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
