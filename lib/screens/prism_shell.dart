import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/song_file.dart';
import '../services/app_version.dart';
import '../services/ignore_service.dart';
import '../services/lyrics_service.dart';
import '../services/media_tags_service.dart';
import '../services/online/online_service.dart';
import '../services/pinyin_initial.dart';
import '../services/pending_fix_service.dart';
import '../services/player_service.dart';
import '../services/playlist_service.dart';
import '../services/scan_coordinator.dart';
import '../services/search_service.dart';
import '../services/service_error.dart';
import '../services/settings_service.dart';
import '../services/update_service.dart';
import '../ui/back_arbiter.dart';
import '../ui/qingling_ui.dart';
import '../widgets/add_songs_to_playlist_sheet.dart';
import '../widgets/add_to_playlist_sheet.dart';
import '../widgets/play_queue_sheet.dart';
import '../widgets/rolling_count.dart';
import '../widgets/service_error_text.dart';
import '../widgets/song_details_sheet.dart';
import '../widgets/update_prompt.dart';
import 'about_screen.dart';
import 'dir_stats_screen.dart';
import 'home_screen.dart';
import 'online_screen.dart';
import 'lrc_dedup_screen.dart';
import 'pending_fix_screen.dart';
import 'playlists_screen.dart';
import 'settings_screen.dart';
import 'trash_screen.dart';

/// 新三页：曲库 / 整理 / 我的，严格对照当前 mock
/// flclash-motion-optimized.html。旧页面只作功能入口。
/// 曲库搜索打开状态：外壳据此把一体底栏往下沉一截——
/// 选项卡行沉出屏幕、播放行留在搜索框下方继续可控，
/// 给搜索结果腾位置；搜索退出动画播完才升回原位。
final _librarySearchOpen = ValueNotifier<bool>(false);

class PrismShell extends StatefulWidget {
  const PrismShell({super.key});
  @override
  State<PrismShell> createState() => _PrismShellState();
}

class _PrismShellState extends State<PrismShell>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final coordinator = ScanCoordinator();
  final _pageController = PageController();
  final _libraryKey = GlobalKey<_LibraryPageState>();
  int _tab = 0;

  /// 搜索/抽屉开着时横滑不切页（先收起再切），
  /// 免得切走后返回键被看不见的搜索/抽屉消费。
  bool _pageDragBlocked = false;

  /// 返回键单一仲裁（#8/#16）：本监听先于路由 PopScope
  /// 收到系统返回，消费掉就不进 PopScope，在线页与曲库
  /// 不会双触发。层序：边栏 > 曲库搜索/下钻 > 在线
  /// （在线搜索/退在线交在线页自己的 PopScope）。
  /// 不在曲库页时：在线开着先回曲库页露出它，不在
  /// 不可见页里退在线/关搜索；其余交系统默认。
  @override
  Future<bool> didPopRoute() => _handleBack();

  Future<bool> _handleBack() async {
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final library = _libraryKey.currentState;
    if (_tab != 0) {
      if (library != null && library.onlineOpen) {
        _switchTab(0);
        return true;
      }
      return false;
    }
    return library?.handleBack() ?? false;
  }

  /// 三页横滑切页手动驱动：PageView 本身不可滚，横滑经
  /// 方向锁定识别器（横向占优才锁定）后在此跟手移页，
  /// 下滑列表的斜滑先被纵向列表赢走，不横移页面。
  double _pageDragStartPixels = 0;
  double _pageDragDx = 0;

  void _pageDragStart(DragStartDetails _) {
    _pageDragBlocked =
        _tab == 0 && (_libraryKey.currentState?.overlayOpen ?? false);
    if (_pageDragBlocked || !_pageController.hasClients) return;
    _pageDragStartPixels = _pageController.position.pixels;
    _pageDragDx = 0;
  }

  void _pageDragUpdate(DragUpdateDetails d) {
    if (_pageDragBlocked || !_pageController.hasClients) return;
    _pageDragDx += d.delta.dx;
    final position = _pageController.position;
    position.jumpTo(
      (_pageDragStartPixels - _pageDragDx).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
    );
  }

  void _pageDragEnd(DragEndDetails d) {
    if (_pageDragBlocked) {
      _pageDragBlocked = false;
      return;
    }
    if (!_pageController.hasClients) return;
    final page = _pageController.page ?? _tab.toDouble();
    final v = d.primaryVelocity ?? 0;
    final target = (page + (v < -300 ? 0.5 : (v > 300 ? -0.5 : 0)))
        .round()
        .clamp(0, 2);
    _switchTab(target, duration: const Duration(milliseconds: 300));
  }

  void _pageDragCancel() {
    if (_pageDragBlocked) {
      _pageDragBlocked = false;
      return;
    }
    if (!_pageController.hasClients) return;
    final target = (_pageController.page ?? _tab.toDouble()).round().clamp(
      0,
      2,
    );
    _switchTab(target, duration: const Duration(milliseconds: 300));
  }

  /// 开始整理扫描后自动进二级页的防重入标记（扫描中与跳转间隙都算）。
  bool _organizePending = false;

  /// 彩蛋：简约播放器拉到底保持 3 秒，把它发射出去再恢复。
  /// 发射副本走外壳层绘制（底栏卡会裁切），原行飞行期间隐藏占位。
  late final AnimationController _launch = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  );
  bool _launching = false;

  void _launchMiniPlayer() {
    if (_launching || _librarySearchOpen.value) return;
    setState(() => _launching = true);
    _launch.forward(from: 0).whenComplete(() {
      if (!mounted) return;
      setState(() => _launching = false);
      _launch.reset();
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    coordinator.addListener(_changed);
    coordinator.onScanError = (e) {
      if (!mounted) return;
      qSnack(
        context,
        e is EmptyScanScopeError
            ? '未选择扫描目录，请在设置里选择后再扫描'
            : e is ServiceError
            ? serviceErrorText(e)
            : '扫描失败，详情见诊断导出',
      );
    };
    coordinator.loadCachedSongs();
    coordinator.maybeAutoScan();
    _maybeCheckUpdate();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// 开始整理定版流程：切到整理页看仪表盘原地扫描，
  /// 扫完自动跳重复歌曲二级页出结果；扫描失败停在整理页。
  bool _decisionOpen = false;

  /// 切标签页统一入口：离开曲库前先收起搜索/抽屉，
  /// 不让不可见的浮层留到别的页消费返回键。同页重选
  /// 不收浮层，但仍动画对齐（横滑取消/回弹靠它归位）。
  void _switchTab(
    int i, {
    Duration duration = const Duration(milliseconds: 420),
  }) {
    if (i != _tab) {
      if (_tab == 0) _libraryKey.currentState?.closeOverlaysForTabSwitch();
      setState(() => _tab = i);
    }
    if (_pageController.hasClients) {
      _pageController.animateToPage(
        i,
        duration: duration,
        curve: Curves.easeOutCubic,
      );
    }
  }

  Future<void> _scanThenDecision({String? focusGroupKey}) async {
    if (_organizePending || coordinator.scanning) {
      if (mounted) qSnack(context, '正在整理，扫完会自动打开结果');
      return;
    }
    _organizePending = true;
    try {
      _switchTab(1);
      final outcome = await coordinator.scan();
      if (!mounted) return;
      // 取消/失败是半成品：停在整理页，不进二级页
      if (outcome != ScanOutcome.completed && outcome != ScanOutcome.reused) {
        return;
      }
      // 扫描期间用户已进别的二级页：不把结果页压到它上面。
      if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
      _pushDecision(focusGroupKey: focusGroupKey);
    } finally {
      _organizePending = false;
    }
  }

  /// 详情页跳组：现有结果里有这一组就直接进二级页定位，
  /// 没有结果（或组已不在结果里）先扫描再进二级页定位。
  Future<void> _openDecisionGroup(String key) async {
    if (coordinator.groups.any((g) => g.key == key)) {
      _pushDecision(focusGroupKey: key);
    } else {
      await _scanThenDecision(focusGroupKey: key);
    }
  }

  /// 重复歌曲二级页：一级整理页不展开结果列表。
  /// 页内再次整理退回整理页扫描，扫完自动重新进二级页。
  void _pushDecision({String? focusGroupKey}) {
    if (!mounted || _decisionOpen) return;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
    _decisionOpen = true;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (ctx) => HomeScreen(
          coordinator: coordinator,
          focusGroupKey: focusGroupKey,
          onRescanInOrganize: () {
            Navigator.pop(ctx);
            _scanThenDecision(focusGroupKey: focusGroupKey);
          },
        ),
      ),
    ).whenComplete(() => _decisionOpen = false);
  }

  Future<void> _maybeCheckUpdate() async {
    if (!SettingsService.updateCheckOnStartupNotifier.value) return;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final result = await UpdateService.checkForUpdate().catchError(
        (_) => const UpdateCheckResult(UpdateStatus.error),
      );
      if (!mounted) return;
      if (result.status == UpdateStatus.available && result.info != null) {
        showUpdatePrompt(context, result.info!, automatic: true);
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    coordinator.removeListener(_changed);
    coordinator.onScanError = null;
    _launch.dispose();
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
        // 内容延伸到一体底栏下方，滚动时从玻璃下穿过。
        extendBody: true,
        // 搜索框自己贴键盘上方升起，整页不被键盘顶起。
        resizeToAvoidBottomInset: false,
        body: Stack(
          children: [
            Positioned.fill(
              child: SafeArea(
                top: false,
                bottom: false,
                // 整页横向平移（mock .screen translateX），不淡入淡出。
                // PageView 本身不可滚：横滑经方向锁定识别器手动驱动，
                // 斜滑先纵向，下滑列表不横移页面。曲库页右滑开抽屉
                // 由曲库层同款识别器先赢（子级先判），不进切页。
                child: RawGestureDetector(
                  behavior: HitTestBehavior.translucent,
                  gestures: {
                    DirectionLockedHorizontalDragGestureRecognizer:
                        GestureRecognizerFactoryWithHandlers<
                          DirectionLockedHorizontalDragGestureRecognizer
                        >(
                          () =>
                              DirectionLockedHorizontalDragGestureRecognizer(),
                          (r) {
                            r.dragStartBehavior = DragStartBehavior.down;
                            r.onStart = _pageDragStart;
                            r.onUpdate = _pageDragUpdate;
                            r.onEnd = _pageDragEnd;
                            r.onCancel = _pageDragCancel;
                          },
                        ),
                  },
                  child: PageView(
                    controller: _pageController,
                    physics: const NeverScrollableScrollPhysics(),
                    onPageChanged: (i) {
                      if (i != _tab) setState(() => _tab = i);
                    },
                    children: [
                      _KeepAlivePage(
                        child: _LibraryPage(
                          key: _libraryKey,
                          coordinator: coordinator,
                          isCurrentPage: _tab == 0,
                          onOpenDecisionGroup: _openDecisionGroup,
                        ),
                      ),
                      _KeepAlivePage(
                        child: _OrganizePage(
                          coordinator: coordinator,
                          onStartOrganize: () => _scanThenDecision(),
                          // 已有结果直接开，不重扫：取消/失败后
                          // 也能看现成结果。
                          onOpenDuplicates: () => _pushDecision(),
                          onOpenFakeLossless: () {
                            // 检测关着时待完善不列假无损组，
                            // 明说而不是跳过去找不到（#18）。
                            if (!SettingsService
                                .spectralEnabledNotifier
                                .value) {
                              qSnack(context, '假无损检测已关闭，可在设置里开启');
                              return;
                            }
                            _push(
                              context,
                              PendingFixScreen(
                                coordinator: coordinator,
                                initialKind: PendingFixKind.fakeLossless,
                              ),
                            );
                          },
                        ),
                      ),
                      _KeepAlivePage(
                        child: _MinePage(coordinator: coordinator),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            // 一体底栏悬浮层：只占卡片本身命中，卡外/下方空处
            // 命中穿透到下面音乐列表。搜索状态下整栏下沉一截
            // 且裁切掉选项卡行：播放行留在搜索框下方可控，
            // 选项卡的蓝色选中高亮不从屏底穿帮；键盘把搜索框
            // 顶上去时播放行随之沉到键盘后，不透出简约播放器。
            // 退出动画播完再升回原位，与搜索框同步。
            ValueListenableBuilder<bool>(
              valueListenable: _librarySearchOpen,
              builder: (context, searching, child) {
                final keyboard = MediaQuery.viewInsetsOf(context).bottom;
                // 键盘超过 89 后搜索框贴键盘升起，播放行等量下沉。
                final sink = math.max(0.0, keyboard - 89);
                // 播放页展开直接覆盖底栏，不真挤压：底栏原地
                // 不动，展开页矩形长满后盖住它，收回露出。
                return AnimatedPositioned(
                  duration: const Duration(milliseconds: 260),
                  curve: Curves.easeOutCubic,
                  left: QTokens.dockHorizontalMargin,
                  right: QTokens.dockHorizontalMargin,
                  bottom: searching
                      ? QTokens.dockBottomMargin - sink
                      : MediaQuery.paddingOf(context).bottom +
                            QTokens.dockBottomMargin,
                  // 搜索时只露播放行：选项卡行整行裁切，
                  // 蓝色高亮与胶囊进度不从底部边缘穿帮。
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 260),
                    curve: Curves.easeOutCubic,
                    height: searching
                        ? QTokens.dockPlayHeight
                        : QTokens.dockCardHeightPlaying,
                    child: ClipRect(
                      // 只裁底部多出的选项卡行，左右/上方投影不切。
                      clipper: const _DockBottomClipper(),
                      child: OverflowBox(
                        alignment: Alignment.topCenter,
                        minHeight: QTokens.dockCardHeightPlaying,
                        maxHeight: QTokens.dockCardHeightPlaying,
                        child: child!,
                      ),
                    ),
                  ),
                );
              },
              child: _DockTintedNav(
                builder: (context, tint) => QFloatingNav(
                  headerTint: tint,
                  index: _tab,
                  header: IgnorePointer(
                    ignoring: _launching,
                    child: Opacity(
                      opacity: _launching ? 0 : 1,
                      child: QMiniPlayer(
                        coordinator: coordinator,
                        onLaunch: _launchMiniPlayer,
                      ),
                    ),
                  ),
                  onChanged: (i) {
                    // 不用过冲弹性曲线：过冲段会被 PageView 钳制，
                    // 表现为某些方向没有平移动画；统一 easeOutCubic，
                    // 三页任意方向同款整页横向平移。离开曲库时
                    // _switchTab 先收起搜索/抽屉再切。
                    _switchTab(i);
                  },
                ),
              ),
            ),
            // 彩蛋发射副本：从简约播放器原位飞出屏顶，停顿后
            // 弹性落回原位恢复；播放不中断，副本不接手势。
            if (_launching)
              AnimatedBuilder(
                animation: _launch,
                builder: (context, child) {
                  final h = MediaQuery.sizeOf(context).height;
                  final v = _launch.value;
                  final double dy;
                  final double scale;
                  final double angle;
                  if (v < 0.45) {
                    final k = Curves.easeInQuad.transform(v / 0.45);
                    dy = -h * k;
                    scale = 1 - 0.28 * k;
                    angle = -0.06 * k;
                  } else if (v < 0.58) {
                    dy = -h;
                    scale = 0.72;
                    angle = -0.06;
                  } else {
                    final k = Curves.elasticOut.transform((v - 0.58) / 0.42);
                    dy = -h * (1 - k);
                    scale = 0.72 + 0.28 * k;
                    angle = -0.06 * (1 - k);
                  }
                  return Positioned(
                    left: QTokens.dockHorizontalMargin,
                    right: QTokens.dockHorizontalMargin,
                    bottom:
                        MediaQuery.paddingOf(context).bottom +
                        QTokens.dockBottomMargin +
                        QTokens.dockTabHeight,
                    child: Transform.translate(
                      offset: Offset(0, dy),
                      child: Transform.rotate(
                        angle: angle,
                        child: Transform.scale(scale: scale, child: child),
                      ),
                    ),
                  );
                },
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(QTokens.dockRadius),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.18),
                          blurRadius: 28,
                          offset: const Offset(0, 12),
                        ),
                      ],
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(QTokens.dockRadius),
                      child: ColoredBox(
                        color: t.card.withValues(alpha: 0.94),
                        child: QMiniPlayer(coordinator: coordinator),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 底栏裁切：只切容器高度以下的选项卡行，
/// 左右与上方留出投影空间不切边。
class _DockBottomClipper extends CustomClipper<Rect> {
  const _DockBottomClipper();
  @override
  Rect getClip(Size size) =>
      Rect.fromLTRB(-32, -32, size.width + 32, size.height);
  @override
  bool shouldReclip(_DockBottomClipper oldClipper) => false;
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

/// 一体底栏底部遮挡量：系统底部安全区 + 卡高 + 底边距，再留 14 间隙。
/// 曲库列表留白、字母索引下界、定位按钮位置与定位落点
/// （播放条上方两首）共用，高度只认 QTokens 一处。
double _playingDockInset(BuildContext context) =>
    MediaQuery.paddingOf(context).bottom +
    QTokens.dockCardHeightPlaying +
    QTokens.dockBottomMargin +
    14;
double _idleDockInset(BuildContext context) =>
    MediaQuery.paddingOf(context).bottom +
    QTokens.dockCardHeightIdle +
    QTokens.dockBottomMargin +
    14;

/// 三页列表底部留白：遮挡量再加 12，确保最后一项能滚到
/// 一体底栏上方完整露出。
double _pageBottomInset(BuildContext context) =>
    PlayerService.instance.current == null
    ? _idleDockInset(context) + 12
    : _playingDockInset(context) + 12;

/// 整页右侧堆叠滑入（我的页设置项与二级页统一走这里，
/// 不直接弹出；播放页自下而上另走 _pushPlayer）。
void _push(BuildContext context, Widget page) =>
    Navigator.push(context, QSlidePageRoute(builder: (_) => page));

/// 回收站保留期文案（#19）：0 天是永不自动清理，
/// 不能写成「0 天自动清理」。
String trashRetentionLabel(int days) => days <= 0 ? '永不自动清理' : '$days 天自动清理';

/// 播放页从简约播放器处展开：起始矩形就是一体底栏的
/// 播放行位置，向上长满全屏；收回时缩回简约播放器。
/// 内容不缩放挤压，靠裁切矩形扩大露出。
/// 展开/收回曲线：整页与封面 Hero 共用同一组，避免封面
/// 先到、整页后到（或反过来）收尾错位。收回用
/// easeInOutCubic：起步与落回简约播放器都缓，末段
/// 不再仓促消失；此前 easeInCubic 前半程就收掉大半。
const _playerExpandCurve = Curves.easeOutCubic;
const _playerRetractCurve = Curves.easeInOutCubic;

/// 大封面与简约播放器小封面之间的飞行体：全程同一张封面
/// 缩放移动，圆角随大小过渡，收回时缩回简约播放器。
Widget _coverFlightShuttle(
  BuildContext context,
  Animation<double> animation,
  HeroFlightDirection direction,
  BuildContext fromContext,
  BuildContext toContext,
) {
  final song = PlayerService.instance.current;
  if (song == null) return const SizedBox.shrink();
  return AnimatedBuilder(
    animation: animation,
    builder: (context, _) {
      final v = direction == HeroFlightDirection.push
          ? animation.value
          : 1 - animation.value;
      return ClipRRect(
        borderRadius: BorderRadius.circular(12 + 2 * v.clamp(0.0, 1.0)),
        child: FittedBox(
          fit: BoxFit.cover,
          child: QSongCover(song: song, size: 320, radius: 14),
        ),
      );
    },
  );
}

/// 简约播放器（底栏播放行）染色：播放页收回期间先染成与播放页
/// 衔接的颜色（流光开取封面取色主色混播放页底色，关取底色），
/// 落位后置空渐变恢复玻璃原色，避免收回完成瞬间跳色。
/// 流光开时播放页是取色流体、底栏是白玻璃，跳色尤为明显。
typedef _DockTint = ({Color? color, double opacity, bool restoring});

final _dockHeaderTint = ValueNotifier<_DockTint>((
  color: null,
  opacity: 0,
  restoring: false,
));

/// 染色恢复长尾：落位时染色仍满格（与收回矩形颜色连续），
/// 落位后用 900ms easeOutCubic 慢慢收完，不在落位瞬间切回
/// 原色。此前收回后半程先把染色淡到 0.25，但那时不透明的
/// 收回矩形正盖着播放行，淡变全程看不见，落位矩形一撤、
/// 露出的已是淡掉的底栏，颜色像突然消失。
class _DockTintedNav extends StatefulWidget {
  const _DockTintedNav({required this.builder});
  final Widget Function(BuildContext context, Color? tint) builder;
  @override
  State<_DockTintedNav> createState() => _DockTintedNavState();
}

class _DockTintedNavState extends State<_DockTintedNav>
    with SingleTickerProviderStateMixin {
  late final _restore = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );
  double _restoreFrom = 0;

  @override
  void initState() {
    super.initState();
    _dockHeaderTint.addListener(_onTint);
  }

  void _onTint() {
    final v = _dockHeaderTint.value;
    if (v.restoring) {
      _restoreFrom = v.opacity;
      _restore.forward(from: 0);
    } else {
      _restore.stop();
      _restore.value = 0;
    }
  }

  @override
  void dispose() {
    _dockHeaderTint.removeListener(_onTint);
    _restore.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<_DockTint>(
      valueListenable: _dockHeaderTint,
      builder: (context, tint, _) => AnimatedBuilder(
        animation: _restore,
        builder: (context, _) {
          final opacity = tint.restoring
              ? _restoreFrom *
                    (1 - Curves.easeOutCubic.transform(_restore.value))
              : tint.opacity;
          final color = (tint.color == null || opacity <= 0.001)
              ? null
              : tint.color!.withValues(alpha: opacity.clamp(0.0, 1.0));
          return widget.builder(context, color);
        },
      ),
    );
  }
}

Color _playerDockTintColor(BuildContext context) {
  final t = QTokens.of(context);
  if (!SettingsService.fluidBackgroundNotifier.value) return t.page;
  final song = PlayerService.instance.current;
  final colors = song == null ? null : _FluidBackgroundState._cache[song.path];
  final main = (colors != null && colors.isNotEmpty)
      ? colors.first
      : _FluidBackgroundState._preset.first;
  // 流体是低透明色团叠在底色上：主色按比例混入底色近似其观感。
  return Color.alphaBlend(main.withValues(alpha: 0.38), t.page);
}

class _PlayerExpandTransition extends StatefulWidget {
  const _PlayerExpandTransition({required this.animation, required this.child});
  final Animation<double> animation;
  final Widget child;

  @override
  State<_PlayerExpandTransition> createState() =>
      _PlayerExpandTransitionState();
}

class _PlayerExpandTransitionState extends State<_PlayerExpandTransition> {
  late final CurvedAnimation curved = CurvedAnimation(
    parent: widget.animation,
    curve: _playerExpandCurve,
    reverseCurve: _playerRetractCurve,
  );

  @override
  void initState() {
    super.initState();
    widget.animation.addStatusListener(_onStatus);
    // 展开首帧播放行已被展开矩形盖住，此时染色不可见；
    // 收回露出时已是衔接色，落位再渐变恢复。延到帧后设置，
    // 避免在路由构建期通知底栏重建。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _dockHeaderTint.value = (
          color: _playerDockTintColor(context),
          opacity: 1,
          restoring: false,
        );
      }
    });
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.reverse) {
      _dockHeaderTint.value = (
        color: _playerDockTintColor(context),
        opacity: 1,
        restoring: false,
      );
    } else if (status == AnimationStatus.dismissed) {
      // 落位时染色满格与收回矩形同色衔接，再长尾柔和恢复。
      _dockHeaderTint.value = (
        color: _playerDockTintColor(context),
        opacity: 1,
        restoring: true,
      );
    } else if (status == AnimationStatus.completed) {
      // 展开完成时播放行被盖住，直接清掉染色待下次收回。
      _dockHeaderTint.value = (color: null, opacity: 0, restoring: false);
    }
  }

  @override
  void dispose() {
    widget.animation.removeStatusListener(_onStatus);
    curved.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    // 简约播放器矩形：底栏卡左右各留 12，播放行在卡上部。
    final miniTop =
        size.height -
        safeBottom -
        QTokens.dockBottomMargin -
        QTokens.dockCardHeightPlaying;
    return AnimatedBuilder(
      animation: curved,
      builder: (context, child) {
        final v = curved.value.clamp(0.0, 1.0);
        // 整页覆盖顶部：裁切矩形从一体底栏整卡长满全屏，
        // 页内整体缩放上移；封面另有 Hero 从简约播放器
        // 左侧飞到中央放大。收回整页反向收回。终态矩形与
        // 底栏整卡同宽高、同边距、同圆角（QTokens 单源），
        // 此前只收回播放行高、底边圆角悬在选项卡行上方，
        // 落位边缘与底栏尺寸对不上、尺寸跳变。
        final from = Rect.fromLTWH(
          QTokens.dockHorizontalMargin,
          miniTop,
          size.width - QTokens.dockHorizontalMargin * 2,
          QTokens.dockCardHeightPlaying,
        );
        final rect = Rect.lerp(from, Offset.zero & size, v)!;
        return Stack(
          children: [
            Positioned.fromRect(
              rect: rect,
              // 末段交叉淡出：矩形缩到接近整卡时渐隐，露出
              // 已染成衔接色的底栏，落位撤矩形无颜色跳变；
              // 展开起步同理渐入。封面 Hero 独立飞行不受影响。
              child: Opacity(
                opacity: (v / 0.18).clamp(0.0, 1.0),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(
                    QTokens.dockRadius * (1 - v),
                  ),
                  // 底色填满裁切矩形：页内缩放留下的边角空隙
                  // 不再透出底栏的蓝色选中胶囊残留。
                  child: ColoredBox(
                    color: QTokens.of(context).page,
                    child: OverflowBox(
                      alignment: Alignment.bottomCenter,
                      minWidth: size.width,
                      maxWidth: size.width,
                      minHeight: size.height,
                      maxHeight: size.height,
                      child: SizedBox(
                        width: size.width,
                        height: size.height,
                        child: Transform.scale(
                          scale: 0.92 + 0.08 * v,
                          alignment: Alignment.bottomCenter,
                          child: child,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
      child: widget.child,
    );
  }
}

/// 播放页从简约播放器处展开，收回缩回原处。
class _PlayerRoute extends PageRouteBuilder<void> {
  _PlayerRoute({required super.pageBuilder})
    : super(
        transitionDuration: const Duration(milliseconds: 420),
        reverseTransitionDuration: const Duration(milliseconds: 480),
        transitionsBuilder: (_, animation, _, child) =>
            _PlayerExpandTransition(animation: animation, child: child),
      );

  // 播放页自下而上盖住底层，不驱动底层堆叠左移，
  // 避免进入播放页时曲库往左挤压。
  @override
  bool canTransitionFrom(Route<dynamic> previousRoute) => false;
}

void _pushPlayer(BuildContext context, [ScanCoordinator? coordinator]) {
  Navigator.push(
    context,
    _PlayerRoute(
      pageBuilder: (_, _, _) => NowPlayingPage(coordinator: coordinator),
    ),
  );
}

// ---------------- 曲库（home-mock 定版） ----------------

/// 歌单边栏长按菜单（重命名/删除）：曲库与在线页共用。
Future<void> showPlaylistDrawerMenu(
  BuildContext context,
  Playlist playlist,
) async {
  if (playlist.isFavorites) return;
  final action = await qShowMenu<String>(
    context,
    items: const [
      QMenuItem('rename', '重命名'),
      QMenuItem('delete', '删除歌单', danger: true),
    ],
  );
  if (!context.mounted || action == null) return;
  if (action == 'rename') {
    final name = await showPlaylistNameDialog(
      context,
      title: '重命名歌单',
      initial: playlist.name,
      confirm: '保存',
    );
    if (name != null && name != playlist.name) {
      final renamed = await PlaylistService.rename(playlist.id, name);
      if (!renamed && context.mounted) {
        qSnack(context, '重命名失败，未保存，请重试');
      }
    }
  } else if (action == 'delete') {
    final ok = await qConfirm(
      context,
      title: '删除歌单',
      content: '删除「${playlist.name}」？歌单里的歌曲文件不会被删除。',
      confirm: '删除',
      danger: true,
    );
    if (ok) {
      final deleted = await PlaylistService.delete(playlist.id);
      if (context.mounted) {
        qSnack(context, deleted ? '已删除「${playlist.name}」' : '删除歌单失败，未保存，请重试');
      }
    }
  }
}

/// 歌单边栏层：曲库与在线页共用同一组件、同一手势。
/// 边栏藏在内容层下方，整页右滑时内容层右移露出，
/// 交界左侧阴影让边栏视觉上低于内容层；开着时点
/// 内容层或左滑收回。在线与本地切换只走边栏：
/// 点全部歌曲/我喜欢/歌单回本地，点在线进/留在在线，
/// 不另设返回入口。
class PlaylistDrawerLayer extends StatefulWidget {
  const PlaylistDrawerLayer({
    super.key,
    required this.child,
    required this.allSongs,
    required this.selectedPlaylistId,
    this.onlineSelected = false,
    this.gestureEnabled = true,
    required this.bottomInset,
    required this.onSelectPlaylist,
    required this.onSelectOnline,
    required this.onCreatePlaylist,
    this.onManagePlaylists,
    this.onOpenChanged,
  });

  final Widget child;
  final List<SongFile> allSongs;

  /// 当前本地歌单：null=全部歌曲（onlineSelected 时不选中）。
  final String? selectedPlaylistId;
  final bool onlineSelected;
  final bool gestureEnabled;
  final double bottomInset;
  final ValueChanged<String?> onSelectPlaylist;
  final VoidCallback onSelectOnline;
  final VoidCallback onCreatePlaylist;

  /// 歌单管理页入口（#15）：失效条目清理/重命名/删除
  /// 在管理页，边栏给入口不再无路可达。
  final VoidCallback? onManagePlaylists;

  /// 边栏可见性变化（系统返回先收边栏的页面据此拦截）。
  final ValueChanged<bool>? onOpenChanged;

  @override
  State<PlaylistDrawerLayer> createState() => PlaylistDrawerLayerState();
}

class PlaylistDrawerLayerState extends State<PlaylistDrawerLayer> {
  static const width = 104.0;
  double _offset = 0;
  bool _snap = false;
  bool get isOpen => _offset > width / 2;
  bool get isVisible => _offset > 0;

  bool _notifiedVisible = false;

  /// 已自愈补过封面的歌单 id（本会话只补一次）。
  final _healedCoverIds = <String>{};

  /// 边栏自建歌单拖动排序：记录拖起索引，松手时若
  /// 没挪位置（长按不拖）改为弹出重命名/删除菜单，
  /// 长按拖动与长按菜单不冲突。
  int? _drawerDragStart;
  final _drawerItemContexts = <String, BuildContext>{};

  /// 候选缓存：拖动每帧重建时不重建全库映射、不逐条
  /// 查文件存在；曲库对象换了整表失效。
  List<SongFile>? _candidatesSource;
  Map<String, SongFile> _candidatesLibrary = const {};
  final _candidatesCache = <String, List<SongFile>>{};
  final _existsCache = <String, bool>{};

  void _notifyVisible() {
    final visible = _offset > 0;
    if (visible == _notifiedVisible) return;
    _notifiedVisible = visible;
    widget.onOpenChanged?.call(visible);
  }

  void setOpen(bool open) {
    if (!mounted) return;
    setState(() {
      _snap = true;
      _offset = open ? width : 0;
    });
    _notifyVisible();
  }

  void close() => setOpen(false);

  /// 边栏本体（更窄样式）：约 104dp，只封面+名字不显示
  /// 首数；封面取歌单第一首有封面的歌，没有用灰音符
  /// 占位（全部歌曲/我喜欢同口径）。选中不用外边缘
  /// 描边：柔和白卡淡高亮 + 弹性按压膨大。底部新建
  /// 只加号钮，长按自建歌单重命名/删除。
  Widget _drawer(QTokens t) {
    final playlists = PlaylistService.playlists.value;
    final favorites = PlaylistService.favorites;
    final custom = [
      for (final playlist in playlists)
        if (!playlist.isFavorites) playlist,
    ];
    // 打开边栏时自愈旧歌单封面：自身没封面但歌里有
    // 封面 URL 的借首曲落盘（每歌单本会话只补一次，
    // 补完 playlists 通知重建、封面即刷新）。
    if (_offset > 0) {
      for (final playlist in playlists) {
        if (playlist.artworkUrl != null && playlist.artworkUrl!.isNotEmpty) {
          continue;
        }
        if (playlist.effectiveArtworkUrl == null) continue;
        if (!_healedCoverIds.add(playlist.id)) continue;
        Future.microtask(() => PlaylistService.healArtworkUrl(playlist.id));
      }
    }
    final all = widget.allSongs;
    if (!identical(_candidatesSource, all)) {
      _candidatesSource = all;
      _candidatesLibrary = {for (final song in all) song.path: song};
      _candidatesCache.clear();
      _existsCache.clear();
    }
    final library = _candidatesLibrary;
    List<SongFile> candidatesOf(Playlist playlist) {
      final key =
          '${playlist.id}|${playlist.entries.length}|'
          '${playlist.entries.isEmpty ? '' : playlist.entries.first.path}|'
          '${playlist.entries.isEmpty ? '' : playlist.entries.last.path}';
      return _candidatesCache.putIfAbsent(
        key,
        () => [
          for (final e in playlist.entries)
            if (library[e.path] != null)
              library[e.path]!
            else if (e.isOnline ||
                (_existsCache[e.path] ??= File(e.path).existsSync()))
              e.toSongFile(),
        ],
      );
    }

    Widget item({
      required String name,
      required List<SongFile> candidates,
      required String coverKey,
      required bool selected,
      required VoidCallback onTap,
      void Function(BuildContext itemContext)? onLongPress,
      Widget? icon,
      String? artworkUrl,
    }) {
      // 菜单锚点必须是条目自身的 Builder context：
      // 传整层 context 时锚点是整屏，菜单位置全错。
      return Builder(
        builder: (itemContext) => Center(
          child: SizedBox(
            width: 88,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              onLongPress: onLongPress == null
                  ? null
                  : () => onLongPress(itemContext),
              // 选中底色与缩放瞬时切换（任一时刻只有一张卡），
              // 按压膨大只留 QPress、无底色无阴影（样式 B）；
              // 补间会让旧选中卡在相邻图标下慢慢淡出，
              // 看起来像按压底色跑到相邻按钮。
              child: QPress(
                scale: 1.02,
                shadow: false,
                child: Transform.scale(
                  scale: selected ? 1.03 : 1.0,
                  child: Container(
                    margin: const EdgeInsets.symmetric(
                      horizontal: 2,
                      vertical: 8,
                    ),
                    padding: const EdgeInsets.fromLTRB(6, 10, 6, 9),
                    decoration: BoxDecoration(
                      color: selected ? t.card : Colors.transparent,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Column(
                      children: [
                        icon ??
                            _DrawerCover(
                              candidates: candidates,
                              coverKey: coverKey,
                              active: _offset > 0,
                              artworkUrl: artworkUrl,
                            ),
                        const SizedBox(height: 7),
                        Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w800,
                            color: selected ? t.primary : t.text,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      width: width,
      color: t.page,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(height: MediaQuery.paddingOf(context).top + 14),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(bottom: 12),
              children: [
                // 固定三项：全部歌曲 / 我喜欢 / 在线（导入
                // 音源后才出现），位置不动不参与排序。
                item(
                  name: '全部歌曲',
                  candidates: all,
                  coverKey: 'all|${identityHashCode(all)}|${all.length}',
                  selected:
                      !widget.onlineSelected &&
                      widget.selectedPlaylistId == null,
                  onTap: () => widget.onSelectPlaylist(null),
                  icon: _DrawerGlyph(t: t, kind: 'disc'),
                ),
                item(
                  name: favorites.name,
                  candidates: candidatesOf(favorites),
                  coverKey:
                      '${favorites.id}|${favorites.entries.length}|'
                      '${favorites.entries.isEmpty ? '' : favorites.entries.first.path}|'
                      '${favorites.entries.isEmpty ? '' : favorites.entries.last.path}',
                  selected:
                      !widget.onlineSelected &&
                      widget.selectedPlaylistId == favorites.id,
                  onTap: () => widget.onSelectPlaylist(favorites.id),
                  artworkUrl: favorites.artworkUrl,
                  icon: _DrawerGlyph(t: t, kind: 'heart'),
                ),
                if (OnlineService.hasAnySource)
                  item(
                    name: '在线',
                    candidates: const [],
                    coverKey: 'online',
                    selected: widget.onlineSelected,
                    onTap: () {
                      if (widget.onlineSelected) {
                        close();
                      } else {
                        widget.onSelectOnline();
                      }
                    },
                    icon: _DrawerGlyph(t: t, kind: 'online'),
                  ),
                // 自建/手动添加（含在线加入主页）的歌单：
                // 长按拖动改位置，顺序落盘；长按不拖松手
                // 弹重命名/删除菜单。key 必须在列表直接
                // 子项上，否则构建异常整块灰盒。
                if (custom.isNotEmpty)
                  ReorderableListView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    buildDefaultDragHandles: false,
                    proxyDecorator: (child, index, animation) =>
                        qReorderProxyDecorator(
                          context,
                          child,
                          index,
                          animation,
                        ),
                    onReorderStart: (index) => _drawerDragStart = index,
                    onReorderEnd: (endIndex) {
                      final start = _drawerDragStart;
                      _drawerDragStart = null;
                      if (start == null || start != endIndex) return;
                      if (endIndex < 0 || endIndex >= custom.length) {
                        return;
                      }
                      final playlist = custom[endIndex];
                      final itemContext = _drawerItemContexts[playlist.id];
                      if (itemContext != null && itemContext.mounted) {
                        showPlaylistDrawerMenu(itemContext, playlist);
                      }
                    },
                    onReorderItem: (oldIndex, newIndex) async {
                      if (oldIndex == newIndex) return;
                      final ok = await PlaylistService.reorderPlaylists(
                        oldIndex,
                        newIndex,
                      );
                      if (!ok && context.mounted) {
                        qSnack(context, '顺序调整保存失败，已恢复原顺序');
                      }
                    },
                    itemCount: custom.length,
                    itemBuilder: (context, index) {
                      final playlist = custom[index];
                      return ReorderableDelayedDragStartListener(
                        key: ValueKey('drawer-${playlist.id}'),
                        index: index,
                        child: Builder(
                          builder: (itemContext) {
                            _drawerItemContexts[playlist.id] = itemContext;
                            return item(
                              name: playlist.name,
                              candidates: candidatesOf(playlist),
                              coverKey:
                                  '${playlist.id}|${playlist.entries.length}|'
                                  '${playlist.entries.isEmpty ? '' : playlist.entries.first.path}|'
                                  '${playlist.entries.isEmpty ? '' : playlist.entries.last.path}',
                              selected:
                                  !widget.onlineSelected &&
                                  widget.selectedPlaylistId == playlist.id,
                              onTap: () => widget.onSelectPlaylist(playlist.id),
                              artworkUrl: playlist.artworkUrl,
                            );
                          },
                        ),
                      );
                    },
                  ),
                item(
                  name: '新建歌单',
                  candidates: const [],
                  coverKey: 'add',
                  selected: false,
                  onTap: widget.onCreatePlaylist,
                  icon: _DrawerGlyph(t: t, kind: 'add'),
                ),
                if (widget.onManagePlaylists != null)
                  item(
                    name: '歌单管理',
                    candidates: const [],
                    coverKey: 'manage',
                    selected: false,
                    onTap: widget.onManagePlaylists!,
                    icon: _DrawerGlyph(t: t, kind: 'playlist'),
                  ),
                SizedBox(height: widget.bottomInset),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    // 整页横滑判定（不限左缘）：关着只认右滑开、开着
    // 只认左滑收，方向锁定防斜滑误触。
    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: {
        DirectionLockedHorizontalDragGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<
              DirectionLockedHorizontalDragGestureRecognizer
            >(() => DirectionLockedHorizontalDragGestureRecognizer(), (r) {
              r.dragStartBehavior = DragStartBehavior.down;
              r.enabled = widget.gestureEnabled;
              r.acceptDirection = _offset > 0 ? -1 : 1;
              r.onStart = (_) => setState(() => _snap = false);
              r.onUpdate = (d) {
                setState(() {
                  _offset = (_offset + d.delta.dx).clamp(0.0, width);
                });
                _notifyVisible();
              };
              r.onEnd = (d) {
                final v = d.primaryVelocity ?? 0;
                setOpen(v.abs() > 300 ? v > 0 : isOpen);
              };
              r.onCancel = () => setOpen(isOpen);
            }),
      },
      child: Stack(
        children: [
          // 开合动画：跟手拖动时边栏视差滑入（左移 28→0）
          // + 淡入 + 微缩放，松手吸附与点选收回走
          // 280ms easeOutCubic，与内容层同步。
          Positioned.fill(
            child: Align(
              alignment: Alignment.centerLeft,
              child: AnimatedContainer(
                duration: Duration(milliseconds: _snap ? 280 : 0),
                curve: Curves.easeOutCubic,
                transformAlignment: Alignment.centerLeft,
                transform:
                    Matrix4.translationValues(-28 * (1 - _offset / width), 0, 0)
                      ..scaleByDouble(
                        0.97 + 0.03 * (_offset / width),
                        0.97 + 0.03 * (_offset / width),
                        1,
                        1,
                      ),
                child: AnimatedOpacity(
                  duration: Duration(milliseconds: _snap ? 280 : 0),
                  curve: Curves.easeOutCubic,
                  opacity: 0.35 + 0.65 * (_offset / width),
                  // 关闭态跳过整棵边栏构建（占位保布局），
                  // 开始拖动/打开时再建。
                  child: _offset > 0
                      ? _drawer(t)
                      : const SizedBox(width: width),
                ),
              ),
            ),
          ),
          AnimatedContainer(
            duration: Duration(milliseconds: _snap ? 280 : 0),
            curve: Curves.easeOutCubic,
            transform: Matrix4.translationValues(_offset, 0, 0),
            decoration: BoxDecoration(
              color: t.card,
              boxShadow: _offset > 0
                  ? [
                      BoxShadow(
                        color: Colors.black.withValues(
                          alpha: 0.22 * (_offset / width),
                        ),
                        blurRadius: 28,
                        offset: const Offset(-14, 0),
                      ),
                    ]
                  : null,
            ),
            child: widget.child,
          ),
          // 边栏开着时点内容层收回（横滑收回走整页判定），
          // 点按区随开合动画同步移动。
          if (_offset > 0)
            AnimatedPositioned(
              duration: Duration(milliseconds: _snap ? 280 : 0),
              curve: Curves.easeOutCubic,
              left: _offset,
              top: 0,
              bottom: 0,
              width: 400,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: close,
              ),
            ),
        ],
      ),
    );
  }
}

/// 下钻列表行：行级选择性监听播放器。播放器进度通知
/// 每 400ms 一次，只有本行「是否当前曲/是否播放中」
/// 变化时才 setState，其余通知直接忽略，不再整表重建。
class _DrillSongRow extends StatefulWidget {
  const _DrillSongRow({
    required this.song,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });
  final SongFile song;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  State<_DrillSongRow> createState() => _DrillSongRowState();
}

class _DrillSongRowState extends State<_DrillSongRow> {
  bool _isCurrent = false;
  bool _showEq = false;

  void _sync({bool rebuild = true}) {
    final player = PlayerService.instance;
    final isCurrent = player.current?.path == widget.song.path;
    final showEq = isCurrent && player.playing;
    if (isCurrent == _isCurrent && showEq == _showEq) return;
    _isCurrent = isCurrent;
    _showEq = showEq;
    if (rebuild && mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _sync(rebuild: false);
    PlayerService.instance.addListener(_sync);
  }

  @override
  void didUpdateWidget(_DrillSongRow old) {
    super.didUpdateWidget(old);
    if (old.song.path != widget.song.path) _sync(rebuild: false);
  }

  @override
  void dispose() {
    PlayerService.instance.removeListener(_sync);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      child: Container(
        height: 60,
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: _isCurrent ? t.accentSofter : Colors.transparent,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Row(
          children: [
            QSongCover(song: widget.song, size: 44),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: _isCurrent ? t.primary : t.text,
                    ),
                  ),
                  Text(
                    widget.subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: t.muted),
                  ),
                ],
              ),
            ),
            if (_showEq) const QEqBars(),
          ],
        ),
      ),
    );
  }
}

class _LibraryPage extends StatefulWidget {
  const _LibraryPage({
    super.key,
    required this.coordinator,
    this.isCurrentPage = true,
    this.onOpenDecisionGroup,
  });
  final ScanCoordinator coordinator;

  /// 是否为当前标签页：不是当前页时本页 PopScope 不拦截
  /// 返回键，免得在整理/我的页按返回被看不见的曲库浮层消费。
  final bool isCurrentPage;
  final ValueChanged<String>? onOpenDecisionGroup;
  @override
  State<_LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<_LibraryPage>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  String _query = '';
  bool _searchOpen = false;

  /// 底部搜索：输入框贴键盘上方，范围默认当前歌单可切全库；
  /// 空输入显示最近搜索与收藏快捷。
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  bool _searchAllLibrary = false;
  bool _searchClosing = false;

  /// 进入搜索先淡入面板：等底栏下沉裁切到位再显形，
  /// 避免搜索框与简约播放器在动画中重叠穿帮。
  bool _searchEntering = false;

  /// 搜索结果顶部标签：0 歌曲 / 1 歌手 / 2 专辑 / 3 歌单，
  /// 不再列表分组堆叠。点歌手/专辑/歌单进入其歌曲列表
  /// （drill），返回先退回标签列表，再按才退搜索。
  int _searchTab = 0;

  /// 标签内容切换方向：1 向右切，-1 向左切。
  int _searchTabDirection = 1;
  String? _searchDrillTitle;
  List<SongFile>? _searchDrillSongs;

  /// 搜索下钻的实时解析描述（#27）：kind=album/artist/
  /// playlist，key=组名/歌单 id。列表每次按当前曲库/
  /// 歌单重解析，删歌/删歌单后不留可点的旧快照。
  String? _searchDrillKind;
  String? _searchDrillKey;
  (Object, String, String)? _searchDrillCacheKey;
  List<SongFile>? _searchDrillCache;
  Timer? _searchCloseTimer;

  /// 搜索结果缓存：同来源同词不每帧全量搜索；
  /// 分组（空输入歌手/专辑）同理按来源缓存。
  (Object, String)? _searchCacheKey;
  SearchResults? _searchCache;
  (Object, bool)? _groupCacheKey2;
  List<SearchGroup>? _groupCache2;
  List<String> _recentSearches = const [];
  static const _recentKey = 'search_history_v1';

  /// 当前浏览的歌单：null=全部歌曲。点歌单只换浏览列表，
  /// 不停播、不动播放队列；点歌单内歌曲才换队列。
  String? _playlistId;

  /// 曲库顶部标签：0 歌曲 / 1 专辑 / 2 艺术家 / 3 文件夹 / 4 歌单，
  /// 直接在曲库页内切换内容，不单独开页面。点专辑/艺术家/
  /// 文件夹/歌单在本页内下钻其歌曲，返回先退下钻。
  int _libraryTab = 0;
  int _libraryTabDirection = 1;
  String? _libraryDrillTitle;
  List<SongFile>? _libraryDrillSongs;

  /// 曲库下钻的实时解析描述（#27）：kind=album/artist/
  /// folder/playlist，key=组名（文件夹为完整路径）/歌单 id。
  String? _libraryDrillKind;
  String? _libraryDrillKey;

  /// 歌单边栏：与在线页共用 PlaylistDrawerLayer，
  /// 本页只管选歌单/进在线的回调。
  final _drawerKey = GlobalKey<PlaylistDrawerLayerState>();
  final _onlineKey = GlobalKey<OnlineHomePageState>();
  bool _drawerOpen = false;

  /// 全库映射与歌单解析缓存（按曲库对象身份失效）：
  /// 歌单行每帧不重建全库映射、不逐条查文件。
  List<SongFile>? _libraryMapSource;
  Map<String, SongFile> _libraryMapCache = const {};
  final _existsCache = <String, bool>{};
  final _resolvedByPlaylist = <String, (Object, List<SongFile>)>{};

  Map<String, SongFile> _libraryMap() {
    final all = widget.coordinator.allSongs;
    if (!identical(_libraryMapSource, all)) {
      _libraryMapSource = all;
      _libraryMapCache = {for (final s in all) s.path: s};
      _existsCache.clear();
      _resolvedByPlaylist.clear();
    }
    return _libraryMapCache;
  }

  bool _entryExists(String path) =>
      _existsCache[path] ??= File(path).existsSync();
  final _scroll = ScrollController();
  final _drillScroll = ScrollController();
  final _albumScroll = ScrollController();
  final _artistScroll = ScrollController();
  final _folderScroll = ScrollController();
  // 专辑/艺术家分组缓存：此前每次重建都全库分组+排序，
  // 滑动时播放进度通知触发重建就卡；按曲库引用缓存。
  Object? _groupCacheSource;
  final _groupCache = <int, List<SearchGroup>>{};

  /// 艺术家头像代表歌缓存（按分组对象）：歌曲多的艺术家
  /// 不在每次重建时重数专辑。
  final _artistCoverCache = Expando<SongFile>();
  final _groupPresentCache = <int, Set<String>>{};
  String? _groupLetter;
  String? _groupScrubLetter;
  final _enteredGroups = <String>{};
  String _currentLetter = '';
  DateTime? _letterLockUntil;

  /// 字母滑动气泡：固定在索引条垂直中间显示当前字母，松手消失。
  String? _scrubLetter;

  /// 排序结果缓存：allSongs 对象换了或搜索词变了才重排。
  /// 切页/进度通知触发的 rebuild 直接复用，避免 3000 首反复排序堵帧。
  List<SongFile>? _cachedSongs;
  List<SongFile>? _cachedSource;
  String _cachedQuery = '';
  String? _cachedPlaylistId;
  List<SongFile>? _resolvedCache;
  Object? _resolvedKey;
  Set<String>? _cachedPresent;

  static const _rowHeight = 60.0;

  static const _letters = nameInitialOrder;

  @override
  void initState() {
    super.initState();
    PlaylistService.playlists.addListener(_playlistsChanged);
    // 音源导入/删光时边栏「在线」入口随之显隐。
    OnlineService.sourcesNotifier.addListener(_sourcesChanged);
    OnlineService.downloadedNotifier.addListener(_downloadedChanged);
    SharedPreferences.getInstance().then((prefs) {
      if (mounted) {
        setState(
          () => _recentSearches = prefs.getStringList(_recentKey) ?? const [],
        );
      }
    });
  }

  void _openSearch() {
    _searchCloseTimer?.cancel();
    _librarySearchOpen.value = true;
    setState(() {
      _searchOpen = true;
      _searchClosing = false;
      _searchEntering = true;
      _searchAllLibrary = false;
      _searchTab = 0;
      _clearSearchDrill();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _searchEntering = false);
      _searchFocus.requestFocus();
    });
  }

  /// 退出搜索：先收键盘，搜索框随键盘下沉回播放行上方、
  /// 面板淡出，动画播完才卸载面板并让音乐栏升回。两段同步，
  /// 搜索框不跑到播放栏下面被压住。
  void _closeSearch({bool immediate = false}) {
    if (!_searchOpen) return;
    if (immediate) {
      // 切标签页时立即关（#16）：不等退出动画，
      // 底栏同步升回，不在别的页留搜索状态。
      _searchCloseTimer?.cancel();
      _searchFocus.unfocus();
      setState(() {
        _searchOpen = false;
        _searchClosing = false;
        _searchEntering = false;
        _query = '';
        _searchTab = 0;
        _clearSearchDrill();
        _searchController.clear();
      });
      _librarySearchOpen.value = false;
      return;
    }
    if (_searchClosing) return;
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
        _searchTab = 0;
        _clearSearchDrill();
        _searchController.clear();
      });
      _librarySearchOpen.value = false;
    });
  }

  /// 搜索（本地/在线）或抽屉是否开着：开着时外壳禁用
  /// 横滑切页，点底栏切页则先收起（见 closeOverlaysForTabSwitch）。
  bool get overlayOpen => _searchOpen || _drawerOpen || _onlineSearchOpen;

  /// 切离曲库前收起浮层：本地搜索立即卸载（页面正滑走，
  /// 不播退出动画，底栏随切页直接升回）、抽屉收回。
  /// 在线搜索经在线页自己的 closeSearch 收起（回调同步
  /// 复位 _onlineSearchOpen 与底栏开关）。
  void closeOverlaysForTabSwitch() {
    if (_drawerOpen) _setDrawer(false);
    if (_searchOpen) _closeSearch(immediate: true);
    if (_onlineSearchOpen) {
      final online = _onlineKey.currentState;
      if (online != null) {
        online.closeSearch();
      } else {
        setState(() => _onlineSearchOpen = false);
      }
    }
    _librarySearchOpen.value = false;
  }

  Future<void> _recordSearch(String q) async {
    final query = q.trim();
    if (query.isEmpty) return;
    final next = [
      query,
      ..._recentSearches.where((e) => e != query),
    ].take(10).toList();
    setState(() => _recentSearches = next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_recentKey, next);
  }

  Future<void> _clearRecentSearches() async {
    setState(() => _recentSearches = const []);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_recentKey);
  }

  void _sourcesChanged() {
    if (mounted) setState(() {});
  }

  /// 在线下载完成：自动重扫，下载的歌直接进本地曲库，
  /// 不用用户回曲库手动下拉刷新。
  void _downloadedChanged() {
    if (!widget.coordinator.scanning) {
      unawaited(widget.coordinator.scan());
    }
  }

  void _playlistsChanged() {
    _resolvedCache = null;
    _resolvedKey = null;
    _resolvedByPlaylist.clear();
    // 当前歌单被删则回全部歌曲。
    if (_playlistId != null && PlaylistService.byId(_playlistId!) == null) {
      _playlistId = null;
    }
    // 下钻的歌单被删则退出下钻（#27），不留旧快照可点。
    if (_libraryDrillKind == 'playlist' &&
        _libraryDrillKey != null &&
        PlaylistService.byId(_libraryDrillKey!) == null) {
      _clearLibraryDrill();
    }
    if (_searchDrillKind == 'playlist' &&
        _searchDrillKey != null &&
        PlaylistService.byId(_searchDrillKey!) == null) {
      _clearSearchDrill();
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    PlaylistService.playlists.removeListener(_playlistsChanged);
    OnlineService.sourcesNotifier.removeListener(_sourcesChanged);
    OnlineService.downloadedNotifier.removeListener(_downloadedChanged);
    _searchCloseTimer?.cancel();
    _librarySearchOpen.value = false;
    _searchController.dispose();
    _searchFocus.dispose();
    _scroll.dispose();
    _drillScroll.dispose();
    _albumScroll.dispose();
    _artistScroll.dispose();
    _folderScroll.dispose();
    super.dispose();
  }

  String _nameOf(SongFile s) => s.title.isEmpty ? s.displayName : s.title;

  /// 曲库自己的排序：名称首字母拼音序，同字母内名称序，路径定序。
  /// 播放队列与右侧索引共用同一顺序。
  /// 当前浏览列表的歌曲源：全部歌曲，或某歌单条目解析出的
  /// 可播歌曲（曲库优先、快照兜底、失效项不进列表）。
  List<SongFile> _sourceSongs() {
    final all = widget.coordinator.allSongs;
    final id = _playlistId;
    if (id == null) return all;
    final playlist = PlaylistService.byId(id);
    if (playlist == null) return all;
    final key = (id, identityHashCode(all), identityHashCode(playlist));
    if (_resolvedCache != null && _resolvedKey == key) {
      return _resolvedCache!;
    }
    final library = _libraryMap();
    final resolved = <SongFile>[];
    for (final e in playlist.entries) {
      final inLibrary = library[e.path];
      if (inLibrary != null) {
        resolved.add(inLibrary);
      } else if (e.isOnline || _entryExists(e.path)) {
        resolved.add(e.toSongFile());
      }
    }
    _resolvedCache = resolved;
    _resolvedKey = key;
    return resolved;
  }

  Playlist? get _currentPlaylist =>
      _playlistId == null ? null : PlaylistService.byId(_playlistId!);

  /// 当前是否自建歌单：只有自建歌单有添加歌曲功能，
  /// 「全部歌曲」没有，「我喜欢」走收藏逻辑不走选歌添加。
  bool get _isCustomPlaylist {
    final pl = _currentPlaylist;
    return pl != null && !pl.isFavorites;
  }

  Future<void> _addSongsToCurrentPlaylist() async {
    final pl = _currentPlaylist;
    if (pl == null || pl.isFavorites) return;
    await showAddSongsToPlaylistSheet(
      context,
      playlist: pl,
      allSongs: widget.coordinator.allSongs,
    );
    if (mounted) setState(() {});
  }

  List<SongFile> _filtered() {
    // 主列表不被搜索过滤：搜索走底部升起的独立面板。
    const q = '';
    final source = _sourceSongs();
    final cached = _cachedSongs;
    if (cached != null &&
        identical(_cachedSource, source) &&
        _cachedQuery == q &&
        _cachedPlaylistId == _playlistId) {
      return cached;
    }
    final list = q.isEmpty
        ? source.toList()
        : source
              .where(
                (s) =>
                    s.title.toLowerCase().contains(q) ||
                    s.artist.toLowerCase().contains(q) ||
                    s.album.toLowerCase().contains(q),
              )
              .toList();
    // 装饰排序：每首歌的排序键只算一次，比较时不再重复查首字母/转小写。
    final keys = <SongFile, (int, String)>{
      for (final s in list)
        s: (nameInitialRank(nameInitial(_nameOf(s))), _nameOf(s).toLowerCase()),
    };
    list.sort((a, b) {
      final ka = keys[a]!, kb = keys[b]!;
      if (ka.$1 != kb.$1) return ka.$1.compareTo(kb.$1);
      final byName = ka.$2.compareTo(kb.$2);
      return byName != 0 ? byName : a.path.compareTo(b.path);
    });
    _cachedSongs = list;
    _cachedSource = source;
    _cachedQuery = q;
    _cachedPlaylistId = _playlistId;
    _cachedPresent = {for (final s in list) nameInitial(_nameOf(s))};
    return list;
  }

  /// 格式并入副信息：歌手 · 专辑 · 格式（无损写格式名，有损带码率）。
  String _subtitle(SongFile s) {
    if (s.isOnline) {
      return [
        if (s.artist.isNotEmpty) s.artist,
        if (s.album.isNotEmpty) s.album,
        '在线',
      ].join(' · ');
    }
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

  void _jumpToLetter(
    String letter,
    List<SongFile> songs, {
    bool animate = true,
  }) {
    // 短列表滚不到目标位置时高亮也立即切到所点字母；
    // 无歌字母跳到其后最近有歌处（没有则列表末尾）。
    if (_currentLetter != letter) setState(() => _currentLetter = letter);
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
    // 远距离直达不动画：animateTo 扫过中间几百行会逐行构建并触发
    // 封面加载，冷启动缓存未建时并发读图可把 Java 堆撑爆崩溃。
    final far =
        (target - _scroll.offset).abs() >
        _scroll.position.viewportDimension * 1.5;
    if (animate && !far) {
      _scroll.animateTo(
        target,
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutCubic,
      );
    } else {
      // 滑动 scrub 跟手直跳，不排队动画。
      _scroll.jumpTo(target);
    }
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

  /// 定位正在播放歌曲：该行停在一体底栏上方两首歌处，
  /// 其下露出两首；被搜索过滤掉时先清搜索再定位。
  /// 远距离直达不动画（防封面并发，见字母跳转）。
  void _locatePlaying(List<SongFile> songs) {
    final current = PlayerService.instance.current;
    if (current == null) return;
    final i = songs.indexWhere((s) => s.path == current.path);
    if (i < 0) {
      _closeSearch();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _locatePlaying(_filtered());
      });
      return;
    }
    final letter = nameInitial(_nameOf(songs[i]));
    if (_currentLetter != letter) setState(() => _currentLetter = letter);
    _letterLockUntil = DateTime.now().add(const Duration(milliseconds: 800));
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    // 行底距未被一体底栏遮住的视口下沿两行高；头尾钳制。
    final rowTopInViewport =
        pos.viewportDimension - _playingDockInset(context) - _rowHeight * 3;
    final target = (i * _rowHeight - rowTopInViewport).clamp(
      0.0,
      pos.maxScrollExtent,
    );
    if ((target - _scroll.offset).abs() > pos.viewportDimension * 1.5) {
      _scroll.jumpTo(target);
    } else {
      _scroll.animateTo(
        target,
        duration: const Duration(milliseconds: 380),
        curve: Curves.easeOutCubic,
      );
    }
  }

  bool _locateVisible(List<SongFile> songs) {
    final current = PlayerService.instance.current;
    if (current == null) return false;
    return _sourceSongs().any((s) => s.path == current.path);
  }

  /// 下钻列表（我喜欢/歌单/专辑/艺术家）定位正在播放：
  /// 行高 60，落点与曲库一致停在底栏上方两首处。
  void _locateDrill(List<SongFile> drill) {
    final current = PlayerService.instance.current;
    if (current == null || !_drillScroll.hasClients) return;
    final i = drill.indexWhere((s) => s.path == current.path);
    if (i < 0) return;
    final pos = _drillScroll.position;
    final rowTopInViewport =
        pos.viewportDimension - _playingDockInset(context) - _rowHeight * 3;
    final target = (i * _rowHeight - rowTopInViewport).clamp(
      0.0,
      pos.maxScrollExtent,
    );
    if ((target - _drillScroll.offset).abs() > pos.viewportDimension * 1.5) {
      _drillScroll.jumpTo(target);
    } else {
      _drillScroll.animateTo(
        target,
        duration: const Duration(milliseconds: 380),
        curve: Curves.easeOutCubic,
      );
    }
  }

  Widget _roundButton(
    QTokens t, {
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    Color? color,
  }) {
    return Semantics(
      button: true,
      label: label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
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
          child: Icon(icon, size: 26, color: color ?? t.muted),
        ),
      ),
    );
  }

  void _setDrawer(bool open) => _drawerKey.currentState?.setOpen(open);

  /// 外壳单一仲裁用：在线是否打开。
  bool get onlineOpen => _onlineOpen;

  /// 返回键层序（#8）：边栏 > 搜索（含搜索下钻）>
  /// 曲库下钻。在线打开且边栏已关时返回 false，交
  /// 在线页自己的 PopScope 处理搜索/退在线——同一
  /// 次返回只走一层，不双触发。
  bool handleBack() {
    // 层序决策走纯函数 decideBackLayer，全组合脚本测试
    // （tools/back_key_test.sh），一次返回只退一层。
    switch (decideBackLayer(
      drawerOpen: _drawerOpen,
      onlineOpen: _onlineOpen,
      searchOpen: _searchOpen,
      searchDrillOpen: _searchDrillTitle != null,
      libraryDrillOpen: _libraryDrillTitle != null,
    )) {
      case BackLayer.drawer:
        _setDrawer(false);
        return true;
      case BackLayer.online:
        final online = _onlineKey.currentState;
        if (online != null) return online.handleBack();
        _exitOnline();
        return true;
      case BackLayer.searchDrill:
        setState(_clearSearchDrill);
        return true;
      case BackLayer.search:
        _closeSearch();
        return true;
      case BackLayer.libraryDrill:
        setState(_clearLibraryDrill);
        return true;
      case BackLayer.none:
        return false;
    }
  }

  void _clearSearchDrill() {
    _searchDrillTitle = null;
    _searchDrillSongs = null;
    _searchDrillKind = null;
    _searchDrillKey = null;
    _searchDrillCacheKey = null;
    _searchDrillCache = null;
  }

  void _clearLibraryDrill() {
    _libraryDrillTitle = null;
    _libraryDrillSongs = null;
    _libraryDrillKind = null;
    _libraryDrillKey = null;
  }

  /// 曲库下钻实时列表（#27）：按描述从当前曲库/歌单
  /// 重解析；组/歌单已消失返回空列表（下钻头还在，
  /// 可返回），不展示已删歌曲的旧快照。
  List<SongFile>? _liveLibraryDrill() {
    final kind = _libraryDrillKind;
    final key = _libraryDrillKey;
    if (_libraryDrillTitle == null) return null;
    if (kind == null || key == null) return _libraryDrillSongs;
    switch (kind) {
      case 'playlist':
        final playlist = PlaylistService.byId(key);
        return playlist == null
            ? const <SongFile>[]
            : _resolvePlaylistSongs(playlist);
      case 'album':
        for (final g in _cachedGroups(1)) {
          if (g.name == key) return g.songs;
        }
        return const <SongFile>[];
      case 'artist':
        for (final g in _cachedGroups(2)) {
          if (g.name == key) return g.songs;
        }
        return const <SongFile>[];
      case 'folder':
        for (final g in _cachedGroups(3)) {
          if (g.subtitle == key) return g.songs;
        }
        return const <SongFile>[];
      default:
        return _libraryDrillSongs;
    }
  }

  /// 搜索下钻实时列表（#27）：同上，按当前搜索来源
  /// 重解析并按来源身份缓存，不每帧全量分组。
  List<SongFile>? _liveSearchDrill(List<SongFile> source) {
    final kind = _searchDrillKind;
    final key = _searchDrillKey;
    if (_searchDrillTitle == null) return null;
    if (kind == null || key == null) return _searchDrillSongs;
    if (kind == 'playlist') {
      final playlist = PlaylistService.byId(key);
      return playlist == null
          ? const <SongFile>[]
          : _resolvePlaylistSongs(playlist);
    }
    final cacheKey = (identityHashCode(source), kind, key);
    if (_searchDrillCacheKey == cacheKey && _searchDrillCache != null) {
      return _searchDrillCache;
    }
    final groups = SearchService.allGroups(source, isAlbum: kind == 'album');
    var songs = const <SongFile>[];
    for (final g in groups) {
      if (g.name == key) {
        songs = g.songs;
        break;
      }
    }
    _searchDrillCacheKey = cacheKey;
    _searchDrillCache = songs;
    return songs;
  }

  /// 在线页是否打开（与本地歌单同层切换）：边栏点
  /// 「在线」原地换内容、边栏收回，动画与进入歌单
  /// 完全一致，不走页面路由。退出时所在页面落盘，
  /// 重启照此恢复（音源删光不恢复在线）。
  bool _onlineOpen =
      OnlineService.restoreOnlinePage && OnlineService.hasAnySource;
  bool _onlineSearchOpen = false;

  void _openOnline() {
    setState(() => _onlineOpen = true);
    _setDrawer(false);
    OnlineService.saveLastPageOnline(true);
  }

  void _exitOnline() {
    if (!_onlineOpen) return;
    setState(() {
      _onlineOpen = false;
      _onlineSearchOpen = false;
    });
    _librarySearchOpen.value = false;
    OnlineService.saveLastPageOnline(false);
  }

  /// 点歌单只换浏览列表：不停播、不动队列，抽屉收回，
  /// 搜索清空、列表回顶。下钻中选歌单先清下钻回歌曲
  /// 标签，免得标题换了新歌单、列表还是旧下钻。
  void _selectPlaylist(String? id) {
    _closeSearch(immediate: true);
    setState(() {
      _onlineOpen = false;
      _onlineSearchOpen = false;
      _playlistId = id;
      _currentLetter = '';
      _libraryTabDirection = _libraryTab == 0 ? _libraryTabDirection : -1;
      _libraryTab = 0;
      _clearLibraryDrill();
      _clearSearchDrill();
    });
    _librarySearchOpen.value = false;
    OnlineService.saveLastPageOnline(false);
    _setDrawer(false);
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _openPlaylistManager() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlaylistsScreen(coordinator: widget.coordinator),
      ),
    );
  }

  Future<void> _createPlaylist() async {
    final name = await showPlaylistNameDialog(
      context,
      title: '新建歌单',
      confirm: '新建',
    );
    if (name == null || !mounted) return;
    final created = await PlaylistService.create(name);
    if (!mounted) return;
    if (created != null) {
      _selectPlaylist(created.id);
    } else {
      qSnack(context, '新建歌单失败，未保存，请重试');
    }
  }

  List<SongFile> _searchSource() {
    if (_searchAllLibrary) return widget.coordinator.allSongs;
    // 下钻列表（我喜欢/歌单/专辑/艺术家）内搜索只搜本列表，
    // 可切全库；普通歌单浏览搜当前歌单。
    final drill = _liveLibraryDrill();
    if (drill != null) return drill;
    return _playlistId == null ? widget.coordinator.allSongs : _sourceSongs();
  }

  List<SongFile> _favoriteSongs() {
    final library = _libraryMap();
    return [
      for (final e in PlaylistService.favorites.entries)
        if (library[e.path] != null)
          library[e.path]!
        else if (e.isOnline || _entryExists(e.path))
          e.toSongFile(),
    ];
  }

  Widget _highlightText(
    String text,
    TextStyle style,
    QTokens t, {
    int maxLines = 1,
  }) {
    final ranges = SearchService.highlightRanges(text, _query);
    if (ranges.isEmpty) {
      return Text(
        text,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    }
    final spans = <TextSpan>[];
    var pos = 0;
    for (final (start, end) in ranges) {
      if (start > pos) spans.add(TextSpan(text: text.substring(pos, start)));
      spans.add(
        TextSpan(
          text: text.substring(start, end),
          style: TextStyle(color: t.primary, fontWeight: FontWeight.w900),
        ),
      );
      pos = end;
    }
    if (pos < text.length) spans.add(TextSpan(text: text.substring(pos)));
    return Text.rich(
      TextSpan(children: spans),
      maxLines: maxLines,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
  }

  Widget _searchSongRow(QTokens t, SongFile s) {
    final player = PlayerService.instance;
    final isCurrent = player.current?.path == s.path;
    return QPress(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () async {
          // 点歌不退出搜索：插入当前播放之后并立即播放，
          // 不清空原队列，播完接着原队列后面的歌。
          await _recordSearch(_query);
          try {
            await player.insertAndPlay(s);
          } catch (_) {
            if (mounted) qSnack(context, '无法播放这首歌');
          }
          if (mounted) setState(() {});
        },
        child: Container(
          height: _rowHeight,
          decoration: BoxDecoration(
            color: isCurrent ? t.accentSofter : Colors.transparent,
            borderRadius: BorderRadius.circular(18),
          ),
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: Row(
            children: [
              QSongCover(song: s, size: 44),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _highlightText(
                      _nameOf(s),
                      TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: isCurrent ? t.primary : t.text,
                      ),
                      t,
                    ),
                    const SizedBox(height: 3),
                    _highlightText(
                      _subtitle(s),
                      TextStyle(fontSize: 13, color: t.muted),
                      t,
                    ),
                  ],
                ),
              ),
              if (isCurrent && player.playing) const QEqBars(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _searchSectionTitle(QTokens t, String title) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 18, 12, 6),
    child: Text(
      title,
      style: TextStyle(
        fontSize: 14,
        fontWeight: FontWeight.w900,
        color: t.muted,
      ),
    ),
  );

  Widget _searchGroupRow(QTokens t, SearchGroup group) {
    return QPress(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          // 点歌手/专辑进入其歌曲列表，留在搜索页挑歌。
          setState(() {
            _searchDrillTitle = group.name;
            _searchDrillSongs = group.songs;
            _searchDrillKind = group.isAlbum ? 'album' : 'artist';
            _searchDrillKey = group.name;
            _searchDrillCacheKey = null;
            _searchDrillCache = null;
          });
        },
        child: Container(
          height: _rowHeight,
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: Row(
            children: [
              if (group.songs.isNotEmpty)
                QSongCover(
                  song: group.isAlbum
                      ? group.songs.first
                      : (_artistCover(group) ?? group.songs.first),
                  size: 44,
                  radius: group.isAlbum ? null : 22,
                )
              else
                const SizedBox(width: 44, height: 44),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _highlightText(
                      group.name,
                      TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: t.text,
                      ),
                      t,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${group.songs.length} 首',
                      style: TextStyle(fontSize: 13, color: t.muted),
                    ),
                  ],
                ),
              ),
              Icon(QIcons.chevronRight, size: 20, color: t.muted),
            ],
          ),
        ),
      ),
    );
  }

  /// 歌单条目解析成可播歌曲：曲库优先、快照兜底、失效项不进。
  List<SongFile> _resolvePlaylistSongs(Playlist playlist) {
    final library = _libraryMap();
    final key = (
      identityHashCode(widget.coordinator.allSongs),
      identityHashCode(playlist),
      playlist.entries.length,
    );
    final hit = _resolvedByPlaylist[playlist.id];
    if (hit != null && hit.$1 == key) return hit.$2;
    final resolved = [
      for (final e in playlist.entries)
        if (library[e.path] != null)
          library[e.path]!
        else if (e.isOnline || _entryExists(e.path))
          e.toSongFile(),
    ];
    _resolvedByPlaylist[playlist.id] = (key, resolved);
    return resolved;
  }

  /// 歌单标签结果：空输入列全部歌单，输入按歌单名
  /// 直搜/拼音首字母过滤。
  List<Playlist> _searchPlaylists(String query) {
    final all = PlaylistService.playlists.value;
    if (query.isEmpty) return all;
    final q = SearchService.normalizeQuery(query);
    return [
      for (final pl in all)
        if (SearchService.fieldMatches(pl.name, q)) pl,
    ];
  }

  Widget _searchPlaylistRow(QTokens t, Playlist playlist) {
    final songs = _resolvePlaylistSongs(playlist);
    return QPress(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          // 点歌单进入其歌曲列表，留在搜索页挑歌。
          setState(() {
            _searchDrillTitle = playlist.name;
            _searchDrillSongs = songs;
            _searchDrillKind = 'playlist';
            _searchDrillKey = playlist.id;
            _searchDrillCacheKey = null;
            _searchDrillCache = null;
          });
        },
        child: Container(
          height: _rowHeight,
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: Row(
            children: [
              if (playlist.isFavorites)
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: t.accentSofter,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(QIcons.heart, size: 22, color: t.primary),
                )
              else if (songs.isNotEmpty)
                QSongCover(song: songs.first, size: 44)
              else
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: t.accentSofter,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(QIcons.queue, size: 22, color: t.muted),
                ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _highlightText(
                      playlist.name,
                      TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: t.text,
                      ),
                      t,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${songs.length} 首',
                      style: TextStyle(fontSize: 13, color: t.muted),
                    ),
                  ],
                ),
              ),
              Icon(QIcons.chevronRight, size: 20, color: t.muted),
            ],
          ),
        ),
      ),
    );
  }

  /// 搜索顶部悬浮玻璃层：半透明 + 高斯模糊（与一体底栏
  /// 同款）；列表视口裁切在标签栏下方，不穿到状态栏区域。
  Widget _searchGlass(
    QTokens t, {
    required double radius,
    required EdgeInsets padding,
    required Widget child,
  }) {
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: t.dark ? 0.28 : 0.10),
            blurRadius: 24,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: ColoredBox(
            color: t.card.withValues(alpha: t.dark ? 0.72 : 0.78),
            child: Padding(padding: padding, child: child),
          ),
        ),
      ),
    );
  }

  /// 搜索顶部标签行：歌曲/歌手/专辑/歌单胶囊分段切换，
  /// 有输入时标签带命中数；切标签退出 drill 列表。
  /// 悬浮在状态栏下方，列表在其下方滚动裁切。
  Widget _searchTabs(QTokens t, List<int?> counts) {
    const labels = ['歌曲', '歌手', '专辑', '歌单'];
    return _searchGlass(
      t,
      radius: 26,
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 6),
      // 与底栏同款 Q 弹胶囊滑动。
      child: QElasticTabs(
        labels: [
          for (var i = 0; i < labels.length; i++)
            counts[i] == null ? labels[i] : '${labels[i]} ${counts[i]}',
        ],
        index: _searchTab,
        capsuleColor: t.accentSofter,
        height: 40,
        fontSize: 15,
        onChanged: (i) => setState(() {
          _searchTabDirection = i >= _searchTab ? 1 : -1;
          _searchTab = i;
          _clearSearchDrill();
        }),
      ),
    );
  }

  /// drill 列表头：返回标签列表 + 标题/首数 + 播放全部
  /// （播放不退出搜索）。
  Widget _searchDrillHeader(QTokens t, String title, List<SongFile> songs) {
    return _searchGlass(
      t,
      radius: 22,
      padding: const EdgeInsets.fromLTRB(4, 4, 12, 4),
      child: Row(
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() {
              _clearSearchDrill();
            }),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Icon(
                QIcons.chevronRight,
                size: 20,
                color: t.muted,
                textDirection: TextDirection.rtl,
              ),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    color: t.text,
                  ),
                ),
                Text(
                  '${songs.length} 首',
                  style: TextStyle(fontSize: 12, color: t.muted),
                ),
              ],
            ),
          ),
          if (songs.isNotEmpty)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () async {
                await _recordSearch(_query);
                try {
                  await PlayerService.instance.playQueue(songs, 0);
                } catch (_) {
                  if (mounted) qSnack(context, '无法播放');
                }
                if (mounted) setState(() {});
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
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(QIcons.play, size: 16, color: t.primary),
                    const SizedBox(width: 4),
                    Text(
                      '播放全部',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: t.primary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 搜索面板：顶部标签页（歌曲/歌手/专辑/歌单）切换结果，
  /// 不再列表分组；输入框在底部，键盘收起时停在播放行上方，
  /// 键盘顶起时贴键盘升起、简约播放器沉到键盘后不透出。
  Widget _searchPanel(QTokens t) {
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    // 静止位：播放行（底边距 12、高 77，选项卡行已裁切）
    // 上方 10。键盘升过静止位后搜索框贴键盘（上方 10），
    // 与底栏下沉量同口径，两者不重叠穿帮。
    final restBottom = QTokens.dockBottomMargin + QTokens.dockPlayHeight + 10;
    final barBottom = _searchClosing
        ? restBottom
        : math.max(restBottom, keyboard + 10);
    final query = _query.trim();
    final source = _searchSource();
    final favorites =
        query.isEmpty && _searchTab == 0 && _searchDrillTitle == null
        ? _favoriteSongs()
        : const <SongFile>[];
    SearchResults? results;
    if (query.isNotEmpty) {
      final key = (identityHashCode(source), query);
      if (_searchCacheKey == key && _searchCache != null) {
        results = _searchCache;
      } else {
        results = SearchService.search(source, query);
        _searchCacheKey = key;
        _searchCache = results;
      }
    }
    List<SearchGroup> allGroupsCached(bool isAlbum) {
      final key = (identityHashCode(source), isAlbum);
      if (_groupCacheKey2 == key && _groupCache2 != null) {
        return _groupCache2!;
      }
      final groups = SearchService.allGroups(source, isAlbum: isAlbum);
      _groupCacheKey2 = key;
      _groupCache2 = groups;
      return groups;
    }

    final playlists = _searchPlaylists(query);
    final drillSongs = _liveSearchDrill(source);
    final counts = <int?>[
      if (query.isEmpty) ...[
        null,
        null,
        null,
        null,
      ] else ...[
        results!.songs.length,
        results.artists.length,
        results.albums.length,
        playlists.length,
      ],
    ];

    // 行构建器列表：只建可见行，不全量 eager 构建。
    List<Widget Function()> tabChildren() {
      if (drillSongs != null) {
        if (drillSongs.isEmpty) {
          return [
            () => SizedBox(
              height: MediaQuery.sizeOf(context).height * 0.35,
              child: const QEmpty('暂无歌曲', icon: QIcons.music),
            ),
          ];
        }
        return [
          for (var i = 0; i < drillSongs.length; i++)
            () => _searchSongRow(t, drillSongs[i]),
        ];
      }
      switch (_searchTab) {
        case 1:
          final groups = results?.artists ?? allGroupsCached(false);
          if (groups.isEmpty) {
            return [
              () => SizedBox(
                height: MediaQuery.sizeOf(context).height * 0.35,
                child: const QEmpty('没有匹配的歌手', icon: QIcons.search),
              ),
            ];
          }
          return [for (final g in groups) () => _searchGroupRow(t, g)];
        case 2:
          final groups = results?.albums ?? allGroupsCached(true);
          if (groups.isEmpty) {
            return [
              () => SizedBox(
                height: MediaQuery.sizeOf(context).height * 0.35,
                child: const QEmpty('没有匹配的专辑', icon: QIcons.search),
              ),
            ];
          }
          return [for (final g in groups) () => _searchGroupRow(t, g)];
        case 3:
          if (playlists.isEmpty) {
            return [
              () => SizedBox(
                height: MediaQuery.sizeOf(context).height * 0.35,
                child: const QEmpty('没有匹配的歌单', icon: QIcons.search),
              ),
            ];
          }
          return [for (final pl in playlists) () => _searchPlaylistRow(t, pl)];
        default:
          if (query.isNotEmpty) {
            if (results!.songs.isEmpty) {
              return [
                () => SizedBox(
                  height: MediaQuery.sizeOf(context).height * 0.35,
                  child: const QEmpty('没有匹配的歌曲', icon: QIcons.search),
                ),
              ];
            }
            final songs = results.songs;
            return [
              for (var i = 0; i < songs.length; i++)
                () => _searchSongRow(t, songs[i]),
            ];
          }
          // 空输入歌曲标签：最近搜索 + 收藏快捷（有界）。
          return [
            for (final w in <Widget>[
              if (_recentSearches.isNotEmpty) ...[
                Row(
                  children: [
                    Expanded(child: _searchSectionTitle(t, '最近搜索')),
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
                            _searchController.selection =
                                TextSelection.collapsed(offset: r.length);
                            setState(() {
                              _query = r;
                              _clearSearchDrill();
                            });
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
                _searchSectionTitle(t, '我喜欢'),
                for (var i = 0; i < favorites.length && i < 20; i++)
                  _searchSongRow(t, favorites[i]),
              ],
              if (_recentSearches.isEmpty && favorites.isEmpty)
                SizedBox(
                  height: MediaQuery.sizeOf(context).height * 0.35,
                  child: const QEmpty('输入歌名、歌手或专辑', icon: QIcons.search),
                ),
            ])
              () => w,
          ];
      }
    }

    final headerHeight = drillSongs != null ? 108.0 : 52.0;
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
                // 列表视口从标签栏下方开始并在此裁切：滚动时
                // 歌曲不穿过标签栏、更不透到状态栏区域。
                child: Padding(
                  padding: EdgeInsets.only(
                    top: MediaQuery.paddingOf(context).top + 12 + headerHeight,
                  ),
                  // 播放状态变化（点歌/切歌/暂停）刷新当前行高亮，
                  // 结果计算在监听外，不随进度通知重算。
                  child: QTabContentTransition(
                    switchKey: _searchTab,
                    direction: _searchTabDirection,
                    child: ListenableBuilder(
                      listenable: PlayerService.instance,
                      builder: (context, _) {
                        final builders = tabChildren();
                        return ListView.builder(
                          padding: EdgeInsets.fromLTRB(8, 8, 8, barBottom + 84),
                          itemCount: builders.length,
                          itemBuilder: (context, i) => builders[i](),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
            // 标签栏悬浮在状态栏下方；列表视口在其下方裁切，
            // 状态栏与标签栏区域不透歌曲。
            Positioned(
              top: MediaQuery.paddingOf(context).top + 12,
              left: 12,
              right: 12,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _searchTabs(t, counts),
                  if (drillSongs != null) ...[
                    const SizedBox(height: 8),
                    _searchDrillHeader(t, _searchDrillTitle ?? '', drillSongs),
                  ],
                ],
              ),
            ),
            QBottomSearchBar(
              hint: '搜索歌曲、歌手、专辑、歌单',
              controller: _searchController,
              focusNode: _searchFocus,
              closing: _searchClosing,
              // 曲库底栏搜索时下沉裁切、无安全区偏移，
              // 静止位用它自己的公式（播放行上方 10）。
              restBottom: restBottom,
              onChanged: (v) => setState(() {
                _query = v;
                _clearSearchDrill();
              }),
              onSubmitted: _recordSearch,
              onCancel: _closeSearch,
              leading: (_playlistId != null || _libraryDrillTitle != null)
                  ? GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      // 切范围清搜索下钻（#27）：下钻列表来自
                      // 旧范围，留着会与新范围标签对不上。
                      onTap: () => setState(() {
                        _searchAllLibrary = !_searchAllLibrary;
                        _clearSearchDrill();
                      }),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 9,
                        ),
                        decoration: BoxDecoration(
                          color: t.accentSofter,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          // 标签按实际来源（#27）：下钻内搜的是
                          // 下钻列表，优先写下钻名，不写歌单名。
                          _searchAllLibrary
                              ? '全库'
                              : (_libraryDrillTitle ??
                                    _currentPlaylist?.name ??
                                    '当前歌单'),
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w800,
                            color: t.primary,
                          ),
                        ),
                      ),
                    )
                  : null,
            ),
          ],
        ),
      ),
    );
  }

  Widget _libraryTabs(QTokens t) {
    const labels = ['歌曲', '专辑', '艺术家', '文件夹', '歌单'];
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      child: Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: t.accentSofter,
          borderRadius: BorderRadius.circular(999),
        ),
        // 与底栏同款 Q 弹胶囊滑动。
        child: QElasticTabs(
          labels: labels,
          index: _libraryTab,
          capsuleColor: t.card,
          height: 38,
          onChanged: (i) => setState(() {
            _libraryTabDirection = i >= _libraryTab ? 1 : -1;
            _libraryTab = i;
            _clearLibraryDrill();
          }),
        ),
      ),
    );
  }

  List<SearchGroup> _cachedGroups(int tab) {
    final source = widget.coordinator.allSongs;
    if (!identical(_groupCacheSource, source)) {
      _groupCacheSource = source;
      _groupCache.clear();
      _groupPresentCache.clear();
      _enteredGroups.clear();
    }
    return _groupCache.putIfAbsent(tab, () {
      final groups = tab == 3
          ? SearchService.folderGroups(source)
          : SearchService.allGroups(source, isAlbum: tab == 1);
      // 排序键预计算，不在比较器里反复查拼音首字母。
      final keys = {
        for (final g in groups)
          g: (nameInitialRank(nameInitial(g.name)), g.name.toLowerCase()),
      };
      groups.sort((a, b) {
        final ka = keys[a]!;
        final kb = keys[b]!;
        final byInitial = ka.$1.compareTo(kb.$1);
        if (byInitial != 0) return byInitial;
        final byName = ka.$2.compareTo(kb.$2);
        return byName != 0 ? byName : a.subtitle.compareTo(b.subtitle);
      });
      _groupPresentCache[tab] = {for (final g in groups) nameInitial(g.name)};
      return groups;
    });
  }

  /// 艺术家头像：歌曲最多专辑的封面（圆形），无封面
  /// QSongCover 回退灰占位。
  SongFile? _artistCover(SearchGroup group) {
    final cached = _artistCoverCache[group];
    if (cached != null) return cached;
    final song = SearchService.artistCoverSong(
      group.songs,
      hasCover: (s) => widget.coordinator.hasCoverMap[s.path] == true,
    );
    if (song != null) _artistCoverCache[group] = song;
    return song;
  }

  /// 专辑/艺术家入场错峰：只首屏前 12 项、只播一次，
  /// 滑动中新建的格子不逐个动画，免得越滑越卡。
  Widget _groupEnter(int tab, int i, Widget child) {
    final key = '$tab:$i';
    if (i >= 12 || _enteredGroups.contains(key)) return child;
    _enteredGroups.add(key);
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Duration(milliseconds: 320 + i * 28),
      curve: Curves.easeOutCubic,
      builder: (context, v, child) => Opacity(
        opacity: v.clamp(0.0, 1.0),
        child: Transform.translate(
          offset: Offset(0, 14 * (1 - v)),
          child: child,
        ),
      ),
      child: child,
    );
  }

  void _jumpGroupLetter(
    String letter,
    List<SearchGroup> groups, {
    required int tab,
    required bool animate,
  }) {
    if (_groupLetter != letter) setState(() => _groupLetter = letter);
    final controller = switch (tab) {
      1 => _albumScroll,
      3 => _folderScroll,
      _ => _artistScroll,
    };
    if (groups.isEmpty || !controller.hasClients) return;
    var i = groups.indexWhere(
      (g) => _letters.indexOf(nameInitial(g.name)) >= _letters.indexOf(letter),
    );
    if (i < 0) i = groups.length - 1;
    final double target;
    if (tab == 1) {
      final width = MediaQuery.sizeOf(context).width;
      final cellW = (width - 12 - 48 - 12) / 2;
      final rowH = cellW / 0.82 + 12;
      target = (i ~/ 2) * rowH;
    } else {
      target = i * 68.0;
    }
    final pos = controller.position;
    final clamped = target.clamp(0.0, pos.maxScrollExtent);
    final far =
        (clamped - controller.offset).abs() > pos.viewportDimension * 1.5;
    if (animate && !far) {
      controller.animateTo(
        clamped,
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutCubic,
      );
    } else {
      controller.jumpTo(clamped);
    }
  }

  /// 右侧字母列（专辑/艺术家）：与歌曲页同款，点按与 scrub
  /// 跳对应分类，气泡固定索引条中间。
  Widget _groupLetterBar(
    QTokens t, {
    required int tab,
    required List<SearchGroup> groups,
  }) {
    final player = PlayerService.instance;
    final present = _groupPresentCache[tab] ?? const <String>{};
    return Positioned(
      right: 0,
      top: 0,
      bottom: player.current == null
          ? _idleDockInset(context)
          : _playingDockInset(context),
      width: 44,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final itemH = constraints.maxHeight / _letters.length;
          final fontSize = itemH >= 24 ? 13.0 : (itemH >= 18 ? 11.0 : 9.5);
          final d = itemH < 30 ? itemH : 30.0;
          void scrub(double dy, {required bool animate}) {
            final i = (dy / itemH).floor().clamp(0, _letters.length - 1);
            final letter = _letters[i];
            setState(() => _groupScrubLetter = letter);
            _jumpGroupLetter(letter, groups, tab: tab, animate: animate);
          }

          void endScrub() {
            if (_groupScrubLetter != null) {
              setState(() => _groupScrubLetter = null);
            }
          }

          return Stack(
            clipBehavior: Clip.none,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (e) => scrub(e.localPosition.dy, animate: true),
                onTapUp: (_) => endScrub(),
                onTapCancel: endScrub,
                onVerticalDragStart: (e) =>
                    scrub(e.localPosition.dy, animate: false),
                onVerticalDragUpdate: (e) =>
                    scrub(e.localPosition.dy, animate: false),
                onVerticalDragEnd: (_) => endScrub(),
                onVerticalDragCancel: endScrub,
                child: Column(
                  children: [
                    for (final letter in _letters.split(''))
                      SizedBox(
                        width: 44,
                        height: itemH,
                        child: Center(
                          child: Container(
                            width: d,
                            height: d,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: letter == _groupLetter
                                  ? t.primary
                                  : Colors.transparent,
                            ),
                            child: Text(
                              letter,
                              style: TextStyle(
                                fontSize: fontSize,
                                fontWeight: FontWeight.w800,
                                height: 1,
                                color: letter == _groupLetter
                                    ? Colors.white
                                    : present.contains(letter)
                                    ? t.muted
                                    : t.muted.withValues(alpha: 0.3),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              Positioned(
                right: 52,
                top: (constraints.maxHeight - 64) / 2,
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: _groupScrubLetter == null ? 0 : 1,
                    duration: const Duration(milliseconds: 120),
                    child: AnimatedScale(
                      scale: _groupScrubLetter == null ? 0.7 : 1,
                      duration: const Duration(milliseconds: 140),
                      curve: Curves.easeOutCubic,
                      child: Container(
                        width: 64,
                        height: 64,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: t.primary,
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: t.primary.withValues(alpha: 0.35),
                              blurRadius: 20,
                              offset: const Offset(0, 8),
                            ),
                          ],
                        ),
                        child: Text(
                          _groupScrubLetter ?? '',
                          style: const TextStyle(
                            fontSize: 30,
                            fontWeight: FontWeight.w900,
                            height: 1,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _libraryTabContent(QTokens t) {
    final player = PlayerService.instance;
    final drill = _liveLibraryDrill();
    if (drill != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 20, 8),
            child: Row(
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() {
                    _clearLibraryDrill();
                  }),
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Transform.rotate(
                      angle: 3.14159,
                      child: Icon(QIcons.chevronRight, size: 22, color: t.text),
                    ),
                  ),
                ),
                Expanded(
                  child: Text(
                    '${_libraryDrillTitle ?? ''} · ${drill.length} 首',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: t.text,
                    ),
                  ),
                ),
                if (drill.isNotEmpty)
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () async {
                      try {
                        await player.playQueue(drill, 0);
                      } catch (_) {
                        if (mounted) qSnack(context, '无法播放');
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 9,
                      ),
                      decoration: BoxDecoration(
                        color: t.accentSofter,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '播放全部',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          color: t.primary,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: Stack(
              children: [
                // 不再整表监听播放器：进度通知每 400ms 一次，
                // 原先 ListenableBuilder 包整表，可见行每
                // 400ms 全量重建。改行级选择性监听（见
                // _DrillSongRow），只有高亮变化的行重建。
                ListView.builder(
                  controller: _drillScroll,
                  padding: EdgeInsets.fromLTRB(
                    12,
                    0,
                    12,
                    _pageBottomInset(context),
                  ),
                  itemCount: drill.length,
                  itemBuilder: (ctx, i) {
                    final song = drill[i];
                    return _DrillSongRow(
                      song: song,
                      title: _nameOf(song),
                      subtitle: _subtitle(song),
                      onTap: () async {
                        try {
                          await player.playQueue(drill, i);
                        } catch (_) {
                          if (ctx.mounted) qSnack(ctx, '无法播放这首歌');
                        }
                      },
                    );
                  },
                ),
                // 我喜欢等下钻列表补搜索与定位浮钮，与曲库同位：
                // 定位在下、搜索在上，右移贴近边缘。
                Positioned(
                  right: 48,
                  bottom:
                      (player.current == null
                          ? _idleDockInset(context)
                          : _playingDockInset(context)) +
                      12 +
                      (player.current != null &&
                              drill.any((s) => s.path == player.current!.path)
                          ? 64
                          : 0),
                  child: _roundButton(
                    t,
                    icon: QIcons.search,
                    label: '搜索',
                    onTap: _openSearch,
                  ),
                ),
                if (player.current != null &&
                    drill.any((s) => s.path == player.current!.path))
                  Positioned(
                    right: 48,
                    bottom: _playingDockInset(context) + 12,
                    child: _roundButton(
                      t,
                      icon: QIcons.locate,
                      label: '定位正在播放歌曲',
                      color: t.primary,
                      onTap: () => _locateDrill(drill),
                    ),
                  ),
              ],
            ),
          ),
        ],
      );
    }
    if (_libraryTab == 4) {
      final playlists = PlaylistService.playlists.value;
      final hasOnline = OnlineService.hasAnySource;
      return ListView.builder(
        padding: EdgeInsets.fromLTRB(12, 0, 12, _pageBottomInset(context)),
        // 全部歌曲 + 我喜欢 +（在线）+ 自建歌单
        itemCount: playlists.length + 1 + (hasOnline ? 1 : 0),
        itemBuilder: (ctx, i) {
          if (i == 0) {
            return _libraryGroupRow(
              t,
              name: '全部歌曲',
              subtitle: '${widget.coordinator.allSongs.length} 首',
              icon: QIcons.music,
              onTap: () => setState(() {
                _libraryTab = 0;
                _playlistId = null;
              }),
            );
          }
          if (hasOnline && i == 2) {
            return _libraryGroupRow(
              t,
              name: '在线',
              subtitle: OnlineService.enabledSources.isEmpty
                  ? '音源插件已停用'
                  : OnlineService.enabledSources
                        .map((s) => s.isLx ? '${s.platform}（落雪）' : s.platform)
                        .join(' · '),
              icon: QIcons.online,
              onTap: _openOnline,
            );
          }
          final pl = playlists[hasOnline && i > 2 ? i - 2 : i - 1];
          final songs = _resolvePlaylistSongs(pl);
          return _libraryGroupRow(
            t,
            name: pl.name,
            subtitle: '${songs.length} 首',
            cover: songs.isEmpty ? null : songs.first,
            icon: pl.isFavorites ? QIcons.heart : QIcons.playlist,
            onTap: () => setState(() {
              _libraryDrillTitle = pl.name;
              _libraryDrillSongs = songs;
              _libraryDrillKind = 'playlist';
              _libraryDrillKey = pl.id;
            }),
          );
        },
      );
    }
    final isAlbum = _libraryTab == 1;
    final isFolder = _libraryTab == 3;
    final groups = _cachedGroups(_libraryTab);
    if (groups.isEmpty) {
      return QEmpty(
        isAlbum
            ? '暂无专辑'
            : isFolder
            ? '暂无文件夹'
            : '暂无艺术家',
        icon: isAlbum
            ? QIcons.album
            : isFolder
            ? QIcons.folder
            : QIcons.artist,
      );
    }
    if (isAlbum) {
      return Stack(
        children: [
          GridView.builder(
            controller: _albumScroll,
            // 预取约一行多，封面提前解码；原 900 预取一屏多，
            // 切标签同帧多构建十余格大封面掉帧，收至 300。
            // 不保活滑出格子，免得大封面位图堆内存。
            scrollCacheExtent: const ScrollCacheExtent.pixels(300),
            addAutomaticKeepAlives: false,
            padding: EdgeInsets.fromLTRB(12, 0, 48, _pageBottomInset(context)),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: 0.82,
            ),
            itemCount: groups.length,
            itemBuilder: (ctx, i) {
              final g = groups[i];
              return _groupEnter(
                1,
                i,
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() {
                    _libraryDrillTitle = g.name;
                    _libraryDrillSongs = g.songs;
                    _libraryDrillKind = 'album';
                    _libraryDrillKey = g.name;
                  }),
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: t.card,
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Center(
                            child: QSongCover(song: g.songs.first, size: 120),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          g.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w800,
                            color: t.text,
                          ),
                        ),
                        Text(
                          '${g.songs.first.artist} · ${g.songs.length} 首',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: t.muted),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
          _groupLetterBar(t, tab: 1, groups: groups),
        ],
      );
    }
    return Stack(
      children: [
        ListView.builder(
          controller: isFolder ? _folderScroll : _artistScroll,
          scrollCacheExtent: const ScrollCacheExtent.pixels(300),
          addAutomaticKeepAlives: false,
          padding: EdgeInsets.fromLTRB(12, 0, 48, _pageBottomInset(context)),
          itemCount: groups.length,
          itemBuilder: (ctx, i) {
            final g = groups[i];
            return _groupEnter(
              _libraryTab,
              i,
              _libraryGroupRow(
                t,
                name: g.name,
                subtitle: isFolder
                    ? '${g.subtitle} · ${g.songs.length} 首'
                    : '${g.songs.length} 首',
                icon: isFolder ? QIcons.folder : QIcons.artist,
                cover: isFolder ? null : _artistCover(g),
                coverRadius: 26,
                onTap: () => setState(() {
                  _libraryDrillTitle = g.name;
                  _libraryDrillSongs = g.songs;
                  _libraryDrillKind = isFolder ? 'folder' : 'artist';
                  _libraryDrillKey = isFolder ? g.subtitle : g.name;
                }),
              ),
            );
          },
        ),
        _groupLetterBar(t, tab: _libraryTab, groups: groups),
      ],
    );
  }

  Widget _libraryGroupRow(
    QTokens t, {
    required String name,
    required String subtitle,
    required IconData icon,
    SongFile? cover,
    double? coverRadius,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: 68,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        child: Row(
          children: [
            if (cover != null)
              QSongCover(song: cover, size: 52, radius: coverRadius)
            else
              Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  color: t.accentSofter,
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, size: 26, color: t.primary),
              ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: t.text,
                    ),
                  ),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: t.muted),
                  ),
                ],
              ),
            ),
            Icon(QIcons.chevronRight, size: 20, color: t.muted),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final t = QTokens.of(context);
    final songs = _filtered();
    final player = PlayerService.instance;
    final present = _cachedPresent ?? const <String>{};
    if (_currentLetter.isEmpty && songs.isNotEmpty) {
      _currentLetter = nameInitial(_nameOf(songs.first));
    }
    // 抽屉整页横滑判定（不限左缘）：关着只认右滑开、开着
    // 只认左滑收，方向锁定防斜滑误触；搜索打开时不抢手势。
    // 左滑切页由外层切页识别器接（本层不认左滑时不锁定）。
    // 搜索打开时按返回先退出搜索收键盘，再按才正常返回；
    // 在歌手/专辑/歌单的歌曲列表里先退回标签列表。
    return PopScope(
      // 只在曲库为当前页时拦截：切到整理/我的后返回键
      // 不被看不见的搜索/抽屉/下钻消费。是当前页时与
      // 外壳单一仲裁同一层序（handleBack），系统返回先
      // 被外壳仲裁消费，这里只作兜底。
      canPop:
          !widget.isCurrentPage ||
          (!_searchOpen &&
              _libraryDrillTitle == null &&
              !_onlineOpen &&
              !_drawerOpen),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || !widget.isCurrentPage) return;
        handleBack();
      },
      child: Stack(
        children: [
          PlaylistDrawerLayer(
            key: _drawerKey,
            allSongs: widget.coordinator.allSongs,
            selectedPlaylistId: _playlistId,
            onlineSelected: _onlineOpen,
            gestureEnabled: !_searchOpen && !_onlineSearchOpen,
            bottomInset: _playingDockInset(context),
            onSelectPlaylist: _selectPlaylist,
            onSelectOnline: _openOnline,
            onCreatePlaylist: _createPlaylist,
            onManagePlaylists: _openPlaylistManager,
            onOpenChanged: (open) {
              if (_drawerOpen != open && mounted) {
                setState(() => _drawerOpen = open);
              }
            },
            child: _onlineOpen
                ? OnlineHomePage(
                    key: _onlineKey,
                    isCurrentPage: widget.isCurrentPage,
                    onExitOnline: _exitOnline,
                    onSearchOpenChanged: (open) {
                      _onlineSearchOpen = open;
                      // 底栏下沉与曲库搜索同一开关同一公式。
                      _librarySearchOpen.value = open;
                      if (mounted) setState(() {});
                    },
                  )
                : Column(
                    children: [
                      Padding(
                        padding: EdgeInsets.fromLTRB(
                          20,
                          MediaQuery.paddingOf(context).top + 20,
                          12,
                          12,
                        ),
                        child: SizedBox(
                          height: 44,
                          child: Row(
                            children: [
                              Flexible(
                                child: Text(
                                  _currentPlaylist?.name ?? '曲库',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 26,
                                    fontWeight: FontWeight.w900,
                                    color: t.text,
                                  ),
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
                            ],
                          ),
                        ),
                      ),
                      _libraryTabs(t),
                      Expanded(
                        child: QTabContentTransition(
                          switchKey: _libraryTab,
                          direction: _libraryTabDirection,
                          child: _libraryTab != 0
                              ? _libraryTabContent(t)
                              : songs.isEmpty
                              ? RefreshIndicator(
                                  color: t.primary,
                                  displacement: 18,
                                  strokeWidth: 4.5,
                                  backgroundColor: t.card,
                                  onRefresh: () async {
                                    if (!widget.coordinator.scanning) {
                                      await widget.coordinator.scan();
                                    }
                                  },
                                  child: ListView(
                                    physics:
                                        const AlwaysScrollableScrollPhysics(
                                          parent: ClampingScrollPhysics(),
                                        ),
                                    children: [
                                      SizedBox(
                                        height:
                                            MediaQuery.sizeOf(context).height *
                                            0.55,
                                        child: QEmpty(
                                          _isCustomPlaylist
                                              ? '歌单是空的'
                                              : _currentPlaylist?.isFavorites ==
                                                    true
                                              ? '还没有收藏'
                                              : widget
                                                    .coordinator
                                                    .allSongs
                                                    .isEmpty
                                              ? ScanCoordinator.libraryEmptyText(
                                                  scanning: widget
                                                      .coordinator
                                                      .scanning,
                                                  hasCompletedScan: widget
                                                      .coordinator
                                                      .hasCompletedScan,
                                                  scanFailed:
                                                      widget
                                                          .coordinator
                                                          .lastScanError !=
                                                      null,
                                                )
                                              : '没有匹配的歌曲',
                                          icon: _isCustomPlaylist
                                              ? QIcons.playlist
                                              : widget
                                                    .coordinator
                                                    .allSongs
                                                    .isEmpty
                                              ? QIcons.music
                                              : QIcons.search,
                                          actionLabel: _isCustomPlaylist
                                              ? '添加歌曲'
                                              : null,
                                          onAction: _isCustomPlaylist
                                              ? _addSongsToCurrentPlaylist
                                              : null,
                                        ),
                                      ),
                                    ],
                                  ),
                                )
                              : Stack(
                                  children: [
                                    ListenableBuilder(
                                      listenable: player,
                                      builder: (context, _) => NotificationListener<ScrollNotification>(
                                        onNotification: (_) {
                                          _onScroll(songs);
                                          return false;
                                        },
                                        // 下拉刷新触发扫描，无刷新按钮；
                                        // 扫完停曲库，数据一并更新。
                                        child: RefreshIndicator(
                                          color: t.primary,
                                          displacement: 18,
                                          strokeWidth: 4.5,
                                          backgroundColor: t.card,
                                          onRefresh: () async {
                                            if (!widget.coordinator.scanning) {
                                              await widget.coordinator.scan();
                                            }
                                          },
                                          child: ListView.builder(
                                            physics:
                                                const AlwaysScrollableScrollPhysics(
                                                  parent:
                                                      ClampingScrollPhysics(),
                                                ),
                                            controller: _scroll,
                                            padding: EdgeInsets.only(
                                              bottom: player.current == null
                                                  ? _idleDockInset(context)
                                                  : _playingDockInset(context),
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
                                                        fontWeight:
                                                            FontWeight.w700,
                                                        color: t.muted,
                                                      ),
                                                    ),
                                                  ),
                                                );
                                              }
                                              final s = songs[i];
                                              final isCurrent =
                                                  player.current?.path ==
                                                  s.path;
                                              return QPress(
                                                child: Container(
                                                  key: ValueKey(s.path),
                                                  height: _rowHeight,
                                                  // 高亮左右边距相等：左侧距
                                                  // 屏边 12，右侧以筛选字母
                                                  // 字形为标准、距字形约 12。
                                                  // 字母列容器宽 44，字形居中
                                                  // 左缘距屏右约 36，故右距
                                                  // 48；不透过字母列。
                                                  margin: const EdgeInsets.only(
                                                    left: 12,
                                                    right: 48,
                                                  ),
                                                  // 无分割线：靠行距留白区分，选中态保留浅底
                                                  decoration: BoxDecoration(
                                                    color: isCurrent
                                                        ? t.accentSofter
                                                        : Colors.transparent,
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          18,
                                                        ),
                                                  ),
                                                  child: GestureDetector(
                                                    behavior:
                                                        HitTestBehavior.opaque,
                                                    onTap: () async {
                                                      try {
                                                        await player.playQueue(
                                                          songs,
                                                          i,
                                                        );
                                                      } catch (_) {
                                                        if (ctx.mounted) {
                                                          qSnack(
                                                            ctx,
                                                            '无法播放这首歌',
                                                          );
                                                        }
                                                      }
                                                    },
                                                    onLongPress: () =>
                                                        showSongDetailsSheet(
                                                          ctx,
                                                          s,
                                                          onPlay: () =>
                                                              player.playQueue(
                                                                songs,
                                                                i,
                                                              ),
                                                          coordinator: widget
                                                              .coordinator,
                                                          onOpenDecision: widget
                                                              .onOpenDecisionGroup,
                                                        ),
                                                    child: Padding(
                                                      padding:
                                                          const EdgeInsets.fromLTRB(
                                                            8,
                                                            8,
                                                            4,
                                                            8,
                                                          ),
                                                      child: Row(
                                                        children: [
                                                          QSongCover(
                                                            song: s,
                                                            size: 44,
                                                          ),
                                                          const SizedBox(
                                                            width: 12,
                                                          ),
                                                          Expanded(
                                                            child: Column(
                                                              mainAxisAlignment:
                                                                  MainAxisAlignment
                                                                      .center,
                                                              crossAxisAlignment:
                                                                  CrossAxisAlignment
                                                                      .start,
                                                              children: [
                                                                Text(
                                                                  _nameOf(s),
                                                                  maxLines: 1,
                                                                  overflow:
                                                                      TextOverflow
                                                                          .ellipsis,
                                                                  style: TextStyle(
                                                                    fontSize:
                                                                        17,
                                                                    fontWeight:
                                                                        FontWeight
                                                                            .w700,
                                                                    color:
                                                                        isCurrent
                                                                        ? t.primary
                                                                        : t.text,
                                                                  ),
                                                                ),
                                                                const SizedBox(
                                                                  height: 3,
                                                                ),
                                                                Text(
                                                                  _subtitle(s),
                                                                  maxLines: 1,
                                                                  overflow:
                                                                      TextOverflow
                                                                          .ellipsis,
                                                                  style: TextStyle(
                                                                    fontSize:
                                                                        13,
                                                                    color:
                                                                        t.muted,
                                                                  ),
                                                                ),
                                                              ],
                                                            ),
                                                          ),
                                                          if (isCurrent &&
                                                              player.playing)
                                                            const Padding(
                                                              padding:
                                                                  EdgeInsets.only(
                                                                    right: 6,
                                                                  ),
                                                              child: QEqBars(),
                                                            ),
                                                          // 裸纵向三点：实心图标无圆形包裹，横向太占位
                                                          GestureDetector(
                                                            behavior:
                                                                HitTestBehavior
                                                                    .opaque,
                                                            onTap: () => showSongDetailsSheet(
                                                              ctx,
                                                              s,
                                                              onPlay: () =>
                                                                  player
                                                                      .playQueue(
                                                                        songs,
                                                                        i,
                                                                      ),
                                                              coordinator: widget
                                                                  .coordinator,
                                                              onOpenDecision: widget
                                                                  .onOpenDecisionGroup,
                                                            ),
                                                            child: Padding(
                                                              padding:
                                                                  const EdgeInsets.symmetric(
                                                                    horizontal:
                                                                        4,
                                                                    vertical: 8,
                                                                  ),
                                                              child: Icon(
                                                                QIcons
                                                                    .moreVertical,
                                                                size: 22,
                                                                color: t.muted,
                                                              ),
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              );
                                            },
                                          ),
                                        ),
                                      ),
                                    ),
                                    // 右侧索引 0 + A-Z + #：按可用高度均分每格，
                                    // 小屏幕也全显示；点按与上下滑动 scrub 都跳对应分类。
                                    Positioned(
                                      right: 0,
                                      top: 0,
                                      bottom: player.current == null
                                          ? _idleDockInset(context)
                                          : _playingDockInset(context),
                                      width: 44,
                                      child: LayoutBuilder(
                                        builder: (context, constraints) {
                                          final itemH =
                                              constraints.maxHeight /
                                              _letters.length;
                                          final fontSize = itemH >= 24
                                              ? 13.0
                                              : itemH >= 18
                                              ? 11.0
                                              : 9.5;
                                          final d = itemH < 30 ? itemH : 30.0;
                                          void scrub(
                                            double dy, {
                                            required bool animate,
                                          }) {
                                            final i = (dy / itemH)
                                                .floor()
                                                .clamp(0, _letters.length - 1);
                                            final letter = _letters[i];
                                            setState(() {
                                              _scrubLetter = letter;
                                            });
                                            _jumpToLetter(
                                              letter,
                                              songs,
                                              animate: animate,
                                            );
                                          }

                                          void endScrub() {
                                            if (_scrubLetter != null) {
                                              setState(
                                                () => _scrubLetter = null,
                                              );
                                            }
                                          }

                                          return Stack(
                                            clipBehavior: Clip.none,
                                            children: [
                                              GestureDetector(
                                                behavior:
                                                    HitTestBehavior.opaque,
                                                onTapDown: (e) => scrub(
                                                  e.localPosition.dy,
                                                  animate: true,
                                                ),
                                                onTapUp: (_) => endScrub(),
                                                onTapCancel: endScrub,
                                                onVerticalDragStart: (e) =>
                                                    scrub(
                                                      e.localPosition.dy,
                                                      animate: false,
                                                    ),
                                                onVerticalDragUpdate: (e) =>
                                                    scrub(
                                                      e.localPosition.dy,
                                                      animate: false,
                                                    ),
                                                onVerticalDragEnd: (_) =>
                                                    endScrub(),
                                                onVerticalDragCancel: endScrub,
                                                child: Column(
                                                  children: [
                                                    for (final letter
                                                        in _letters.split(''))
                                                      SizedBox(
                                                        width: 44,
                                                        height: itemH,
                                                        child: Center(
                                                          child: Container(
                                                            width: d,
                                                            height: d,
                                                            alignment: Alignment
                                                                .center,
                                                            decoration: BoxDecoration(
                                                              shape: BoxShape
                                                                  .circle,
                                                              color:
                                                                  letter ==
                                                                      _currentLetter
                                                                  ? t.primary
                                                                  : Colors
                                                                        .transparent,
                                                            ),
                                                            child: Text(
                                                              letter,
                                                              style: TextStyle(
                                                                fontSize:
                                                                    fontSize,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w800,
                                                                height: 1,
                                                                color:
                                                                    letter ==
                                                                        _currentLetter
                                                                    ? Colors
                                                                          .white
                                                                    : present.contains(
                                                                        letter,
                                                                      )
                                                                    ? t.muted
                                                                    : t.muted.withValues(
                                                                        alpha:
                                                                            0.3,
                                                                      ),
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                  ],
                                                ),
                                              ),
                                              // 圆形气泡固定在索引条垂直中间，
                                              // 只换字母不跟手，避免盖住底部定位按钮。
                                              Positioned(
                                                right: 52,
                                                top:
                                                    (constraints.maxHeight -
                                                        64) /
                                                    2,
                                                child: IgnorePointer(
                                                  child: AnimatedOpacity(
                                                    opacity:
                                                        _scrubLetter == null
                                                        ? 0
                                                        : 1,
                                                    duration: const Duration(
                                                      milliseconds: 120,
                                                    ),
                                                    child: AnimatedScale(
                                                      scale:
                                                          _scrubLetter == null
                                                          ? 0.7
                                                          : 1,
                                                      duration: const Duration(
                                                        milliseconds: 140,
                                                      ),
                                                      curve:
                                                          Curves.easeOutCubic,
                                                      child: Container(
                                                        width: 64,
                                                        height: 64,
                                                        alignment:
                                                            Alignment.center,
                                                        decoration: BoxDecoration(
                                                          color: t.primary,
                                                          shape:
                                                              BoxShape.circle,
                                                          boxShadow: [
                                                            BoxShadow(
                                                              color: t.primary
                                                                  .withValues(
                                                                    alpha: 0.35,
                                                                  ),
                                                              blurRadius: 20,
                                                              offset:
                                                                  const Offset(
                                                                    0,
                                                                    8,
                                                                  ),
                                                            ),
                                                          ],
                                                        ),
                                                        child: Text(
                                                          _scrubLetter ?? '',
                                                          style:
                                                              const TextStyle(
                                                                fontSize: 30,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w900,
                                                                height: 1,
                                                                color: Colors
                                                                    .white,
                                                              ),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ],
                                          );
                                        },
                                      ),
                                    ),
                                    // 添加歌曲在搜索上方（自建歌单才有），
                                    // 拇指够得着，不放标题栏顶上。
                                    if (_isCustomPlaylist)
                                      Positioned(
                                        right: 48,
                                        bottom:
                                            (player.current == null
                                                ? _idleDockInset(context)
                                                : _playingDockInset(context)) +
                                            12 +
                                            (_locateVisible(songs) ? 128 : 64),
                                        child: _roundButton(
                                          t,
                                          icon: QIcons.add,
                                          label: '添加歌曲',
                                          color: t.primary,
                                          onTap: _addSongsToCurrentPlaylist,
                                        ),
                                      ),
                                    // 搜索在定位上方，两钮右移贴近索引栏；
                                    // 当前歌不在当前歌单时定位隐藏（不停播）。
                                    Positioned(
                                      right: 48,
                                      bottom:
                                          (player.current == null
                                              ? _idleDockInset(context)
                                              : _playingDockInset(context)) +
                                          12 +
                                          (_locateVisible(songs) ? 64 : 0),
                                      child: _roundButton(
                                        t,
                                        icon: QIcons.search,
                                        label: '搜索',
                                        onTap: _openSearch,
                                      ),
                                    ),
                                    if (_locateVisible(songs))
                                      Positioned(
                                        right: 48,
                                        bottom: _playingDockInset(context) + 12,
                                        child: _roundButton(
                                          t,
                                          icon: QIcons.locate,
                                          label: '定位正在播放歌曲',
                                          color: t.primary,
                                          onTap: () => _locatePlaying(songs),
                                        ),
                                      ),
                                  ],
                                ),
                        ),
                      ),
                    ],
                  ),
          ),
          if (_searchOpen && !_onlineOpen) _searchPanel(t),
        ],
      ),
    );
  }
}

// ---------------- 整理（仪表盘） ----------------

/// 整理页回收站行：副标题监听保留期设置，改完回整理页即刷新；
/// 保留期 0 是永不自动清理，不显示「0 天」。
class TrashRetentionRow extends StatelessWidget {
  const TrashRetentionRow({super.key, required this.onTap});
  final VoidCallback onTap;

  static String subtitleFor(int days) =>
      '可恢复 · 删除记录 · ${trashRetentionLabel(days)}';

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: SettingsService.trashRetentionDaysNotifier,
      builder: (context, days, _) => QRow(
        leading: const QIconTile(QIcons.recycle),
        title: '回收站',
        subtitle: subtitleFor(days),
        trailing: const QChevron(),
        onTap: onTap,
      ),
    );
  }
}

class _OrganizePage extends StatelessWidget {
  const _OrganizePage({
    required this.coordinator,
    required this.onStartOrganize,
    required this.onOpenDuplicates,
    required this.onOpenFakeLossless,
  });
  final ScanCoordinator coordinator;

  /// 开始整理：直接扫描，扫完自动进重复歌曲二级页。
  final VoidCallback onStartOrganize;

  /// 重复行：直接开现有结果，不重扫。
  final VoidCallback onOpenDuplicates;

  /// 假无损行：跳待完善页的假无损组，不进重复页。
  final VoidCallback onOpenFakeLossless;

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final totalBytes = coordinator.totalBytes;
    final fakeCount = coordinator.fakeLosslessCount;
    return ListView(
      padding: EdgeInsets.fromLTRB(
        20,
        MediaQuery.paddingOf(context).top + 20,
        20,
        _pageBottomInset(context),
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
                      // 动画独立图层：扫描动画重绘不牵连整卡文字与统计格。
                      child: RepaintBoundary(
                        child: QDashboardGeo(
                          scanning: coordinator.scanning,
                          style: dashStyle,
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // 进度数字走独立 notifier（120ms 节流），只重建
                          // 这两行，不整树 rebuild（3000 首时每首通知一次
                          // 必卡）。计数以真实数为上限匀速追赶并保留
                          // 尾差，不超报、不提前追平卡最后一首；结束/
                          // 取消信号后才精确对齐终值。曲库刷新
                          // 扫描与开始整理共用同一协调器与这两行显示，
                          // 同口径（曲库页本身无计数显示）。
                          ValueListenableBuilder<int>(
                            valueListenable: coordinator.scanFoundNotifier,
                            builder: (context, found, _) => coordinator.scanning
                                ? RollingCount(
                                    value: found,
                                    builder: (context, displayed) => Text(
                                      '正在扫描 · 已找到 $displayed 首',
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: heroMuted,
                                      ),
                                    ),
                                  )
                                : Text(
                                    '曲库状态 · ${coordinator.status}',
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: heroMuted,
                                    ),
                                  ),
                          ),
                          const SizedBox(height: 6),
                          ValueListenableBuilder<int>(
                            valueListenable: coordinator.scanFoundNotifier,
                            builder: (context, found, _) => RollingCount(
                              value: coordinator.scanning
                                  ? found
                                  : coordinator.totalSongs,
                              animate: coordinator.scanning,
                              builder: (context, displayed) => RichText(
                                text: TextSpan(
                                  style: TextStyle(color: heroText),
                                  children: [
                                    TextSpan(
                                      text: '$displayed',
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
                          // 定版：只留开始整理一个按钮，点它直接扫描，
                          // 扫完自动跳重复歌曲二级页出结果；
                          // 扫描中按钮变取消扫描，其他状态不变。
                          QButton(
                            label: coordinator.scanning ? '取消扫描' : '开始整理',
                            icon: QIcons.radar,
                            iconSize: 24,
                            expand: true,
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
                                ? coordinator.cancelScan
                                : onStartOrganize,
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
        // 待完善数随假无损开关变（假无损类只在检测开启时列），
        // 这一段单独监听开关，切换后不用等下次扫描刷新。
        ValueListenableBuilder<bool>(
          valueListenable: SettingsService.spectralEnabledNotifier,
          builder: (context, _, _) {
            final pending = coordinator.pendingFix;
            if (coordinator.groups.isEmpty &&
                fakeCount == 0 &&
                pending.isEmpty &&
                pending.uncheckedCount == 0) {
              return const Padding(
                padding: EdgeInsets.only(top: 14),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: QEmpty('没有待处理项', icon: QIcons.check, compact: true),
                ),
              );
            }
            final pendingParts = <String>[
              if (pending.countOf(PendingFixKind.noCover) > 0)
                '无封面 ${pending.countOf(PendingFixKind.noCover)}',
              if (pending.countOf(PendingFixKind.noLyrics) > 0)
                '无歌词 ${pending.countOf(PendingFixKind.noLyrics)}',
              if (pending.countOf(PendingFixKind.incompleteTags) > 0)
                '标签不全 ${pending.countOf(PendingFixKind.incompleteTags)}',
              if (pending.countOf(PendingFixKind.fakeLossless) > 0)
                '假无损 ${pending.countOf(PendingFixKind.fakeLossless)}',
              if (pending.uncheckedCount > 0) '待检测 ${pending.uncheckedCount}',
            ];
            return Padding(
              padding: const EdgeInsets.only(top: 14),
              child: QCard(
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
                        onTap: coordinator.scanning ? null : onOpenDuplicates,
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
                        onTap: coordinator.scanning ? null : onOpenFakeLossless,
                      ),
                    if (!pending.isEmpty || pending.uncheckedCount > 0)
                      QRow(
                        leading: const QIconTile(
                          QIcons.edit,
                          shape: QTileShape.arch,
                        ),
                        title: '待完善',
                        subtitle: pending.isEmpty
                            ? '封面歌词待检测 ${pending.uncheckedCount} 首'
                            : '${pending.totalSongs} 首 · ${pendingParts.join(' · ')}',
                        trailing: const QChevron(),
                        onTap: coordinator.scanning
                            ? null
                            : () => _push(
                                context,
                                PendingFixScreen(coordinator: coordinator),
                              ),
                      ),
                  ],
                ),
              ),
            );
          },
        ),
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
                onTap: () => _push(
                  context,
                  LrcDedupScreen(
                    songPaths: coordinator.allSongs.map((s) => s.path).toList(),
                  ),
                ),
              ),
              TrashRetentionRow(
                onTap: () => _push(
                  context,
                  TrashScreen(
                    groups: coordinator.groups,
                    onRestored: () {
                      if (coordinator.scanning) return false;
                      coordinator.scan().ignore();
                      return true;
                    },
                  ),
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
        MediaQuery.paddingOf(context).top + 20,
        20,
        _pageBottomInset(context),
      ),
      children: [
        const QPageTitle('我的'),
        const QCard(child: AppearanceTile()),
        const SizedBox(height: 14),
        const QCard(child: PlaybackTile()),
        const SizedBox(height: 14),
        QCard(
          child: QRow(
            leading: const QIconTile(QIcons.settings, shape: QTileShape.arch),
            title: '设置',
            subtitle: '扫描、识别、保留规则与返回',
            trailing: const QChevron(),
            onTap: () => _push(
              context,
              SettingsScreen(
                dirGroups: coordinator.groups,
                totalBytes: totalBytes,
              ),
            ),
          ),
        ),
        const SizedBox(height: 14),
        QCard(child: DataTile(coordinator: coordinator)),
        const SizedBox(height: 14),
        QCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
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

// ---------------- 一体底栏播放行与全屏播放 ----------------

/// 一体底栏播放行：封面/歌名/歌手·格式 + 上一首/播放暂停/
/// 下一首/队列，底部胶囊分割条即歌曲进度条。点行（按钮外）
/// 打开全屏播放，队列按钮开队列弹层。无播放时常驻占位行，
/// 胶囊为空槽。
class QMiniPlayer extends StatelessWidget {
  const QMiniPlayer({super.key, this.coordinator, this.onLaunch});
  final ScanCoordinator? coordinator;

  /// 已预热的歌：迷你条在播时后台预取大封面（512 档）与歌词，
  /// 首次打开播放页首帧同步命中，不在展开动画里现解码/现解析。
  static String? _prewarmedPath;

  /// 彩蛋发射回调（拉到底保持 3 秒触发）。
  final VoidCallback? onLaunch;
  @override
  Widget build(BuildContext context) {
    final player = PlayerService.instance;
    return ListenableBuilder(
      listenable: player,
      builder: (context, _) {
        final song = player.current;
        if (song != null && QMiniPlayer._prewarmedPath != song.path) {
          QMiniPlayer._prewarmedPath = song.path;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (song.isOnline) {
              OnlineService.coverBytes(song.artworkUrl);
            } else {
              CoverArtService.load(
                song.id,
                song.path,
                song.sizeBytes,
                maxSize: 512,
                mtime: song.dateModified,
              );
            }
            LyricsService.prefetch(song);
          });
        }
        final dur = player.duration.inMilliseconds;
        final frac = song != null && dur > 0
            ? (player.position.inMilliseconds / dur).clamp(0.0, 1.0)
            : 0.0;
        // 无播放也常驻：占位封面 + 未播放文案，按钮保留但禁用。
        return QDockPlayRow(
          song: song,
          playing: song != null && player.playing,
          resolveState: player.resolveState,
          progress: frac,
          onOpen: () => _pushPlayer(context, coordinator),
          onPrevious: song == null ? null : player.skipToPrevious,
          onToggle: song == null ? null : player.toggle,
          onNext: song == null ? null : player.skipToNext,
          onQueue: song == null ? null : () => showPlayQueueSheet(context),
          onLaunch: onLaunch,
        );
      },
    );
  }
}

/// 播放行本体（与播放服务解耦，便于单独测布局与按钮）：
/// 总高 QTokens.dockPlayHeight（含底部胶囊进度分割带）。
class QDockPlayRow extends StatefulWidget {
  const QDockPlayRow({
    super.key,
    required this.song,
    required this.playing,
    this.resolveState = OnlineResolveState.none,
    required this.progress,
    required this.onOpen,
    required this.onPrevious,
    required this.onToggle,
    required this.onNext,
    required this.onQueue,
    this.onLaunch,
  });

  /// 为 null 时是无播放占位行：占位封面 + 未播放文案，按钮禁用。
  final SongFile? song;
  final bool playing;

  /// 在线状态机：加载/换源中胶囊进度条变波浪流动、
  /// 副标题「正在加载…/正在换源…」；失败停波浪、
  /// 副标题「播放失败」（原有提示照常）；成功恢复
  /// 直条与歌手·格式。
  final OnlineResolveState resolveState;

  bool get resolving =>
      resolveState == OnlineResolveState.loading ||
      resolveState == OnlineResolveState.switching;

  /// 播放进度 0~1。
  final double progress;
  final VoidCallback? onOpen;
  final VoidCallback? onPrevious;
  final VoidCallback? onToggle;
  final VoidCallback? onNext;
  final VoidCallback? onQueue;

  /// 彩蛋：纵向拉到底保持 3 秒触发发射，没按住重新计数。
  final VoidCallback? onLaunch;

  @override
  State<QDockPlayRow> createState() => _QDockPlayRowState();
}

class _QDockPlayRowState extends State<QDockPlayRow>
    with SingleTickerProviderStateMixin {
  /// 波浪流动相位：只在解析/换源中转动，停下不耗电。
  late final AnimationController _wave = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 3000),
  );

  @override
  void initState() {
    super.initState();
    if (widget.resolving) _wave.repeat();
  }

  @override
  void didUpdateWidget(QDockPlayRow old) {
    super.didUpdateWidget(old);
    if (widget.resolving && !_wave.isAnimating) {
      _wave.repeat();
    } else if (!widget.resolving && _wave.isAnimating) {
      _wave.stop();
    }
  }

  double _dx = 0;
  @override
  void dispose() {
    _wave.dispose();
    _cancelLaunchHold();
    super.dispose();
  }

  double _dy = 0;
  bool _settling = false;

  /// 彩蛋：拉到底（_dy 到下限附近）保持 3 秒发射；
  /// 松手或离开底部就取消计时，下次重新计数。
  Timer? _launchHoldTimer;
  static const _launchBottom = 64.0;
  static const _launchHold = Duration(seconds: 3);

  void _cancelLaunchHold() {
    _launchHoldTimer?.cancel();
    _launchHoldTimer = null;
  }

  void _verticalDragUpdate(DragUpdateDetails d) {
    setState(() => _dy = (_dy + d.delta.dy).clamp(-150.0, 70.0));
    if (_dy >= _launchBottom) {
      _launchHoldTimer ??= Timer(_launchHold, () {
        _launchHoldTimer = null;
        if (!mounted) return;
        setState(() => _dy = 0);
        widget.onLaunch?.call();
      });
    } else {
      _cancelLaunchHold();
    }
  }

  void _verticalDragEnd() {
    _cancelLaunchHold();
    setState(() => _dy = 0);
  }

  SongFile? get song => widget.song;
  bool get playing => widget.playing;
  double get progress => widget.progress;
  VoidCallback? get onOpen => widget.onOpen;
  VoidCallback? get onPrevious => widget.onPrevious;
  VoidCallback? get onToggle => widget.onToggle;
  VoidCallback? get onNext => widget.onNext;
  VoidCallback? get onQueue => widget.onQueue;

  void _dragEnd(DragEndDetails d) {
    final v = d.primaryVelocity ?? 0;
    final goNext = _dx < -48 || v < -350;
    final goPrev = _dx > 48 || v > 350;
    if ((!goNext && !goPrev) || song == null) {
      setState(() => _dx = 0);
      return;
    }
    setState(() {
      _settling = true;
      _dx = goNext ? -72 : 72;
    });
    Future<void>.delayed(const Duration(milliseconds: 180), () {
      if (!mounted) return;
      if (goNext) {
        onNext?.call();
      } else {
        onPrevious?.call();
      }
      setState(() {
        _settling = false;
        _dx = 0;
      });
    });
  }

  Widget _iconButton(
    BuildContext context, {
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
  }) {
    final t = QTokens.of(context);
    final enabled = onTap != null;
    final child = GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: label,
        child: SizedBox(
          width: 36,
          height: 46,
          child: Icon(
            icon,
            color: enabled ? t.text : t.muted.withValues(alpha: 0.45),
            size: 20,
          ),
        ),
      ),
    );
    return _pressable(enabled, child);
  }

  /// 禁用态不给按压膨大，避免看起来能点。
  Widget _pressable(bool enabled, Widget child) =>
      enabled ? prism.ElasticPress(maxPull: 0, child: child) : child;

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final s = song;
    final subtitle = s == null
        ? '选择一首歌曲开始播放'
        : switch (widget.resolveState) {
            OnlineResolveState.loading => '正在加载…',
            OnlineResolveState.switching => '正在换源…',
            OnlineResolveState.failed => '播放失败',
            OnlineResolveState.none => [
              if (s.artist.isNotEmpty) s.artist,
              if (s.extension.isNotEmpty) s.extension.toUpperCase(),
            ].join(' · '),
          };
    final row = GestureDetector(
      onTap: onOpen,
      onHorizontalDragUpdate: song == null
          ? null
          : (d) => setState(() => _dx = (_dx + d.delta.dx).clamp(-96.0, 96.0)),
      onHorizontalDragEnd: song == null ? null : _dragEnd,
      onHorizontalDragCancel: () => setState(() => _dx = 0),
      onVerticalDragUpdate: widget.onLaunch == null
          ? null
          : _verticalDragUpdate,
      onVerticalDragEnd: widget.onLaunch == null
          ? null
          : (_) => _verticalDragEnd(),
      onVerticalDragCancel: widget.onLaunch == null ? null : _verticalDragEnd,
      behavior: HitTestBehavior.opaque,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 8),
            child: Row(
              children: [
                if (s != null)
                  Hero(
                    tag: 'qingling-player-cover',
                    flightShuttleBuilder: _coverFlightShuttle,
                    curve: _playerExpandCurve,
                    reverseCurve: _playerRetractCurve,
                    child: QSongCover(song: s, size: 46),
                  )
                else
                  const QCover(size: 46),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s == null
                            ? '未在播放'
                            : (s.title.isEmpty ? s.displayName : s.title),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: s == null ? t.muted : t.text,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: switch (widget.resolveState) {
                            OnlineResolveState.failed => t.danger,
                            OnlineResolveState.loading ||
                            OnlineResolveState.switching => t.primary,
                            OnlineResolveState.none => t.muted,
                          },
                          fontWeight:
                              widget.resolveState == OnlineResolveState.none
                              ? FontWeight.normal
                              : FontWeight.w800,
                        ),
                      ),
                    ],
                  ),
                ),
                _iconButton(
                  context,
                  icon: QIcons.previous,
                  label: '上一首',
                  onTap: onPrevious,
                ),
                const SizedBox(width: 6),
                _pressable(
                  onToggle != null,
                  GestureDetector(
                    onTap: onToggle,
                    behavior: HitTestBehavior.opaque,
                    child: Semantics(
                      button: true,
                      enabled: onToggle != null,
                      label: playing ? '暂停' : '播放',
                      child: Container(
                        width: 46,
                        height: 46,
                        decoration: BoxDecoration(
                          color: onToggle == null
                              ? t.neutralBadgeBg
                              : t.primary,
                          shape: BoxShape.circle,
                          boxShadow: onToggle == null
                              ? null
                              : [
                                  BoxShadow(
                                    color: t.primary.withValues(alpha: 0.34),
                                    blurRadius: 22,
                                    offset: const Offset(0, 10),
                                  ),
                                ],
                        ),
                        child: Icon(
                          playing ? QIcons.pause : QIcons.play,
                          color: onToggle == null
                              ? t.muted.withValues(alpha: 0.45)
                              : Colors.white,
                          size: 20,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                _iconButton(
                  context,
                  icon: QIcons.next,
                  label: '下一首',
                  onTap: onNext,
                ),
                const SizedBox(width: 6),
                _iconButton(
                  context,
                  icon: QIcons.queue,
                  label: '播放队列',
                  onTap: onQueue,
                ),
              ],
            ),
          ),
          // 胶囊分割条即进度条：两头半圆粗线，浅灰轨道 +
          // 高亮填充按播放比例；无播放时 progress=0 为空槽。
          // 解析/换源中整条变高亮波浪流动（样式 A），不显
          // 已播比例；成功压平回直条，失败停波浪回直条。
          SizedBox(
            key: const ValueKey('q-dock-divider'),
            height: QTokens.dockDividerHeight,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18),
              child: Center(
                child: widget.resolving
                    ? LayoutBuilder(
                        builder: (context, constraints) => AnimatedBuilder(
                          animation: _wave,
                          builder: (context, _) => CustomPaint(
                            key: const ValueKey('q-dock-wave'),
                            size: Size(
                              constraints.maxWidth,
                              QTokens.dockDividerHeight,
                            ),
                            painter: _WaveProgressPainter(
                              color: t.primary,
                              phase: _wave.value,
                            ),
                          ),
                        ),
                      )
                    : LayoutBuilder(
                        builder: (context, constraints) => Stack(
                          children: [
                            Container(
                              height: 4,
                              decoration: BoxDecoration(
                                color: t.text.withValues(
                                  alpha: t.dark ? 0.16 : 0.12,
                                ),
                                borderRadius: BorderRadius.circular(999),
                              ),
                            ),
                            Container(
                              key: const ValueKey('q-dock-progress-fill'),
                              height: 4,
                              width:
                                  constraints.maxWidth *
                                  progress.clamp(0.0, 1.0),
                              decoration: BoxDecoration(
                                color: t.primary,
                                borderRadius: BorderRadius.circular(999),
                              ),
                            ),
                          ],
                        ),
                      ),
              ),
            ),
          ),
        ],
      ),
    );
    // 整行不再套 ElasticPress：纵向拉扯彩蛋大幅拖动时其
    // 变换会算出非有限值；按钮各自保留按压膨大。
    return AnimatedContainer(
      duration: Duration(
        milliseconds: _settling || (_dx == 0 && _dy == 0) ? 220 : 0,
      ),
      curve: Curves.easeOutCubic,
      transform: Matrix4.translationValues(_dx, _dy, 0),
      child: Opacity(
        opacity: (1 - _dx.abs() / 220).clamp(0.55, 1.0),
        child: row,
      ),
    );
  }
}

/// 换源波浪进度条（样式 A 整条波浪流动）：整条约
/// [peaks] 个波峰、3 秒走一个波长（等比例 mock C 档）；
/// 振幅压在分割带高度内，线宽 3 不糊成锯齿。相位
/// 0~1 对应波形右移一个波长，循环无缝。
class _WaveProgressPainter extends CustomPainter {
  const _WaveProgressPainter({required this.color, required this.phase});

  final Color color;
  final double phase;

  static const peaks = 6;
  static const amplitude = 2.3;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    final wavelength = size.width / peaks;
    final path = Path();
    for (var x = 0.0; x <= size.width; x += 2) {
      final y =
          size.height / 2 +
          math.sin((x / wavelength - phase) * 2 * math.pi) * amplitude;
      if (x == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_WaveProgressPainter old) =>
      old.phase != phase || old.color != color;
}

/// 全屏播放页（mock player-lyrics.html A 款）：
/// 默认大封面；点封面进样式二「封面加歌词」（开关控制，
/// 关掉点封面直接进全屏歌词）；横滑翻页进样式一全屏歌词。
/// 进入自下而上滑入，下滑或点收起向下收回。
class NowPlayingPage extends StatefulWidget {
  const NowPlayingPage({super.key, this.coordinator});
  final ScanCoordinator? coordinator;
  @override
  State<NowPlayingPage> createState() => _NowPlayingPageState();
}

class _NowPlayingPageState extends State<NowPlayingPage>
    with SingleTickerProviderStateMixin {
  final _pages = PageController();

  // 歌词列表（重）挂载时首帧直接跳到当前行，不从顶部再定位。
  late final _lyricScroll = ScrollController(
    onAttach: (pos) => _jumpOnAttach(pos, false),
  );
  late final _coverLyricScroll = ScrollController(
    onAttach: (pos) => _jumpOnAttach(pos, true),
  );
  int _page = 0;
  bool _coverLyrics = false;

  /// 隐藏歌词列表与行高测量延后到展开动画（420ms）结束后再建：
  /// 首帧同步测全部歌词行高（双份列表各测一遍）并预建两份
  /// 不可见列表，会和 Hero 展开叠加成首开轻微卡顿。
  bool _deferredReady = false;
  Timer? _deferredTimer;
  String? _lyricsPath;
  List<LyricLine> _lyrics = const [];
  bool _lyricsLoading = false;
  int _curLyricIndex = -1;
  int _lastLyricIndex = -2;
  int _lastCoverLyricIndex = -2;
  bool _lyricPageWasVisible = false;
  bool _coverWasVisible = false;

  void _jumpOnAttach(ScrollPosition pos, bool cover) {
    // 不能在 attach 当下 jumpTo：内容尺寸还没建立，
    // minScrollExtent 为空会抛空指针，整页变灰。延到帧后跳。
    if (_curLyricIndex <= 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!pos.hasContentDimensions || _curLyricIndex < 0) return;
      final heights = _heightsFor(cover: cover);
      if (_curLyricIndex >= heights.length) return;
      pos.jumpTo(
        _targetFor(heights, _curLyricIndex).clamp(0.0, pos.maxScrollExtent),
      );
    });
  }

  /// 每行实测高度（长行换行增高、译文注音占行），定位按
  /// 前缀和算，不再定高截断第二行。按当前行字号测，行高不随
  /// 高亮切换跳变；两份列表各缓存一份。
  final _heightsCache = <bool, (String, List<double>)>{};

  List<double> _heightsFor({required bool cover}) {
    final width = MediaQuery.sizeOf(context).width - 40;
    final key = '${identityHashCode(_lyrics)}|$width';
    final hit = _heightsCache[cover];
    if (hit != null && hit.$1 == key) return hit.$2;
    final rowHeight = cover ? _coverLyricRowHeight : _lyricRowHeight;
    final currentSize = cover ? 20.0 : 23.0;
    final normalSize = cover ? 16.0 : 17.0;
    final family = DefaultTextStyle.of(context).style.fontFamily;
    final scaler = MediaQuery.textScalerOf(context);
    double measure(String text, double size, FontWeight weight, double h) {
      final tp = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(
            fontSize: size,
            fontWeight: weight,
            height: h,
            fontFamily: family,
          ),
        ),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
      )..layout(maxWidth: width);
      return tp.height;
    }

    final heights = <double>[
      for (final line in _lyrics)
        math.max(
          rowHeight,
          measure(line.text, currentSize, FontWeight.w900, 1.3) +
              line.subs.fold<double>(
                0,
                (sum, sub) =>
                    sum +
                    4 +
                    measure(sub, normalSize - 2, FontWeight.w600, 1.35),
              ) +
              16,
        ),
    ];
    _heightsCache[cover] = (key, heights);
    return heights;
  }

  /// 当前行居中的滚动偏移：列表上下 padding 各为视口高/2，
  /// 目标即行中心距内容顶的距离。
  double _targetFor(List<double> heights, int index) {
    var top = 0.0;
    for (var i = 0; i < index && i < heights.length; i++) {
      top += heights[i];
    }
    return top + (index < heights.length ? heights[index] / 2 : 0);
  }

  double _dragDy = 0;

  /// 进度拖动预览：拖动中只更新预览比例/时间，不真 seek，
  /// 原播放继续，避免滑动全程杂音；松手才 seek 一次。
  /// 松手后预览保留到落点稳定（定时清除），期间位置流
  /// 不把滑条拽回旧位置，落点不抽搐。
  // 用 ValueNotifier 隔离重建：拖动高频更新只重建进度条+时间行，
  // 不拖封面/歌词整页跟着重建，滑条才跟得上手。
  final _seekPreview = ValueNotifier<double?>(null);
  bool _seekDragging = false;
  String? _seekSongPath;
  Timer? _seekSettleTimer;
  DateTime? _lastSeekCommitAt;
  double? _lastSeekCommitFrac;

  void _previewSeek(double f, String songPath) {
    _seekSettleTimer?.cancel();
    _seekDragging = true;
    _seekSongPath = songPath;
    _seekPreview.value = f.clamp(0.0, 1.0);
  }

  void _commitSeek(double f, Duration dur, String songPath) {
    if (dur.inMilliseconds <= 0) {
      _cancelSeekPreview();
      return;
    }
    final target = f.clamp(0.0, 1.0);
    _seekDragging = false;
    _seekSongPath = songPath;
    _seekPreview.value = target;
    // 外层条带与 Slider 点按可能各报一次松手：同位置短时内只 seek 一次。
    final now = DateTime.now();
    final duplicate =
        _lastSeekCommitAt != null &&
        now.difference(_lastSeekCommitAt!) <
            const Duration(milliseconds: 300) &&
        _lastSeekCommitFrac != null &&
        (target - _lastSeekCommitFrac!).abs() < 0.01;
    if (!duplicate) {
      _lastSeekCommitAt = now;
      _lastSeekCommitFrac = target;
      PlayerService.instance.seekTo(
        Duration(milliseconds: (target * dur.inMilliseconds).round()),
      );
    }
    _seekSettleTimer?.cancel();
    _seekSettleTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted && !_seekDragging) _seekPreview.value = null;
    });
  }

  void _cancelSeekPreview() {
    _seekSettleTimer?.cancel();
    _seekDragging = false;
    _seekPreview.value = null;
  }

  /// 点封面切样式二歌词的过渡：封面缩小飞左上、标题跟随、
  /// 歌词自下淡入（mock player-raised-lyrics.html）。
  late final _coverAnim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 460),
  );

  /// 逐字高亮扫过需要细粒度位置：位置流事件间隔粗，
  /// 播放中 33ms 轮询 just_audio 的插值位置，只重建当前行，
  /// 不拖整页跟着高频重建；暂停/seek 靠位置流即时同步。
  final _pos = ValueNotifier<Duration>(Duration.zero);
  StreamSubscription<Duration>? _posSub;
  Timer? _posTimer;

  static const _lyricRowHeight = 54.0;
  static const _coverLyricRowHeight = 46.0;

  @override
  void initState() {
    super.initState();
    _deferredTimer = Timer(const Duration(milliseconds: 500), () {
      if (mounted) setState(() => _deferredReady = true);
    });
    final player = PlayerService.instance;
    _pos.value = player.position;
    _posSub = player.positionStream.listen((pos) {
      if ((pos - _pos.value).abs() >= const Duration(milliseconds: 16)) {
        _pos.value = pos;
      }
    });
    SettingsService.fluidBackgroundNotifier.addListener(_onFluidChanged);
    _FluidBackgroundState.cacheVersion.addListener(_onFluidChanged);
    _posTimer = Timer.periodic(const Duration(milliseconds: 33), (_) {
      if (!player.playing) return;
      final pos = player.position;
      if (pos != _pos.value) _pos.value = pos;
    });
  }

  void _onFluidChanged() {
    if (mounted) setState(() {});
  }

  @override
  @override
  void dispose() {
    SettingsService.fluidBackgroundNotifier.removeListener(_onFluidChanged);
    _FluidBackgroundState.cacheVersion.removeListener(_onFluidChanged);
    _deferredTimer?.cancel();
    _seekSettleTimer?.cancel();
    _seekPreview.dispose();
    _posTimer?.cancel();
    _posSub?.cancel();
    _pos.dispose();
    _coverAnim.dispose();
    _pages.dispose();
    _lyricScroll.dispose();
    _coverLyricScroll.dispose();
    super.dispose();
  }

  String _fmt(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  void _ensureLyrics(SongFile song) {
    if (_lyricsPath == song.path) return;
    _lyricsPath = song.path;
    _lastLyricIndex = -2;
    _lastCoverLyricIndex = -2;
    // 缓存命中（含确认无歌词）首帧直接到位；未命中才异步加载，
    // 加载中显示加载态，不先误判「暂无歌词」。
    final hit = LyricsService.cached(song);
    if (hit != null) {
      _lyrics = hit;
      _lyricsLoading = false;
    } else {
      _lyrics = const [];
      _lyricsLoading = true;
      LyricsService.load(song)
          .then((lines) {
            if (mounted && _lyricsPath == song.path) {
              setState(() {
                _lyrics = lines;
                _lyricsLoading = false;
              });
            }
          })
          .catchError((_) {
            if (mounted && _lyricsPath == song.path) {
              setState(() {
                _lyrics = const [];
                _lyricsLoading = false;
              });
            }
          });
    }
    // 预取队列下一首，切歌时歌词首帧命中缓存。
    final player = PlayerService.instance;
    if (player.index + 1 < player.songs.length) {
      LyricsService.prefetch(player.songs[player.index + 1]);
    }
  }

  /// 当前行定位到视口中央。列表上下 padding 各为视口高/2，
  /// 目标偏移为行中心距内容顶距离（自适应行高前缀和）。
  /// 可见且小步进（正常唱到下一行）平滑滚；隐藏时或大跳
  /// （切歌/切页/拖进度）直接跳，切回可见首帧已在当前行，
  /// 不再每次重新定位。
  void _syncLyricScroll(
    ScrollController controller,
    int index,
    List<double> heights,
    bool isCoverList,
    bool visible,
    bool becameVisible,
  ) {
    if (index < 0 || index >= heights.length) return;
    final target = _targetFor(heights, index);
    final last = isCoverList ? _lastCoverLyricIndex : _lastLyricIndex;
    if (index == last) {
      // 切回可见时若偏移漂移（列表重挂载归零）直接跳回当前行；
      // 平时不纠正，保留用户手动翻看歌词的位置。
      if (becameVisible &&
          controller.hasClients &&
          controller.position.hasContentDimensions &&
          (controller.offset - target).abs() > heights[index]) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (controller.hasClients) {
            controller.jumpTo(
              target.clamp(0.0, controller.position.maxScrollExtent),
            );
          }
        });
      }
      return;
    }
    if (isCoverList) {
      _lastCoverLyricIndex = index;
    } else {
      _lastLyricIndex = index;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!controller.hasClients || !controller.position.hasContentDimensions) {
        return; // 挂载时 onAttach 帧后会跳
      }
      final clamped = target.clamp(0.0, controller.position.maxScrollExtent);
      final gap = (controller.offset - clamped).abs();
      if (!visible || gap > heights[index] * 1.5) {
        controller.jumpTo(clamped);
      } else {
        controller.animateTo(
          clamped,
          duration: const Duration(milliseconds: 420),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  void _onCoverTap() {
    _deferredReady = true;
    if (SettingsService.coverLyricsNotifier.value) {
      setState(() => _coverLyrics = !_coverLyrics);
      if (_coverLyrics) {
        _coverAnim.forward();
      } else {
        _coverAnim.reverse();
      }
    } else {
      _pages.animateToPage(
        1,
        duration: const Duration(milliseconds: 380),
        curve: Curves.easeOutCubic,
      );
    }
  }

  /// 流光跟色：开时按封面主色注入 tokens。浅色 B 同色系
  /// （浅底、文字控件染封面色相、主色做进度与播放键、玻璃钮
  /// 半透白+深图标）；深色 A 沉浸（背景压深、全白系、播放键
  /// 白底深字）。关时原主题色。mainColor 由 Tween 补间传入，
  /// 切歌换色平滑过渡。
  QTokens _fluidTokens(QTokens base, Color mainColor) {
    if (!SettingsService.fluidBackgroundNotifier.value) return base;
    final hsl = HSLColor.fromColor(mainColor);
    Color tone(double sat, double light) =>
        hsl.withSaturation(sat.clamp(0.0, 1.0)).withLightness(light).toColor();
    if (base.dark) {
      return base.tinted(
        primary: Colors.white,
        primaryText: tone(0.45, 0.16),
        page: tone(0.5, 0.07),
        card: Colors.white.withValues(alpha: 0.16),
        text: Colors.white,
        muted: Colors.white.withValues(alpha: 0.62),
      );
    }
    return base.tinted(
      primary: tone((hsl.saturation).clamp(0.55, 0.9), 0.42),
      primaryText: Colors.white,
      page: tone(0.55, 0.94),
      card: Colors.white.withValues(alpha: 0.55),
      text: tone(0.38, 0.15),
      muted: tone(0.28, 0.42),
    );
  }

  Color _coverMainColor(SongFile? song) {
    if (song == null) return _FluidBackgroundState._preset.first;
    return _FluidBackgroundState._cache[song.path]?.first ??
        _FluidBackgroundState._preset.first;
  }

  @override
  Widget build(BuildContext context) {
    final player = PlayerService.instance;
    final baseT = QTokens.of(context);
    final t = _fluidTokens(baseT, _coverMainColor(player.current));
    return Scaffold(
      backgroundColor: t.page,
      body: Stack(
        children: [
          Positioned.fill(
            child: ValueListenableBuilder<bool>(
              valueListenable: SettingsService.fluidBackgroundNotifier,
              builder: (context, fluidOn, _) => fluidOn
                  ? ListenableBuilder(
                      listenable: player,
                      builder: (context, _) =>
                          _FluidBackground(song: player.current, t: t),
                    )
                  : const SizedBox.shrink(),
            ),
          ),
          SafeArea(
            child: ListenableBuilder(
              listenable: player,
              builder: (context, _) {
                final song = player.current;
                if (song == null) return _emptyPlayerPage(context, t);
                _ensureLyrics(song);
                final dur = player.duration;
                final pos = player.position > dur ? dur : player.position;
                final baseFrac = dur.inMilliseconds > 0
                    ? pos.inMilliseconds / dur.inMilliseconds
                    : 0.0;
                final lyricIndex = LyricsService.currentIndex(_lyrics, pos);
                final coverLyricsOn =
                    _coverLyrics && SettingsService.coverLyricsNotifier.value;
                _curLyricIndex = lyricIndex;
                // 两份歌词列表都持续同步：隐藏时跳定位，切回首帧到位。
                // 展开动画期间跳过：_heightsFor 首测全部行高是重活，
                // 延后到动画结束（_deferredReady）再测再同步。
                if (_deferredReady) {
                  final lyricPageVisible = _page == 1;
                  _syncLyricScroll(
                    _lyricScroll,
                    lyricIndex,
                    _heightsFor(cover: false),
                    false,
                    lyricPageVisible,
                    lyricPageVisible && !_lyricPageWasVisible,
                  );
                  _lyricPageWasVisible = lyricPageVisible;
                  _syncLyricScroll(
                    _coverLyricScroll,
                    lyricIndex,
                    _heightsFor(cover: true),
                    true,
                    coverLyricsOn,
                    coverLyricsOn && !_coverWasVisible,
                  );
                  _coverWasVisible = coverLyricsOn;
                }
                return TweenAnimationBuilder<Color?>(
                  tween: ColorTween(end: _coverMainColor(song)),
                  duration: const Duration(milliseconds: 600),
                  curve: Curves.easeOutCubic,
                  builder: (context, mainColor, _) {
                    final t = _fluidTokens(baseT, mainColor!);
                    return Padding(
                      // 底部留白 24 -> 80：封面/进度条/播放控制整体抬高 56dp
                      // （方案 B），手指更容易够到进度条。
                      padding: const EdgeInsets.fromLTRB(20, 12, 20, 80),
                      child: Column(
                        children: [
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onVerticalDragUpdate: (d) => _dragDy += d.delta.dy,
                            onVerticalDragEnd: (d) {
                              if (_dragDy > 60 ||
                                  (d.primaryVelocity ?? 0) > 350) {
                                Navigator.pop(context);
                              }
                              _dragDy = 0;
                            },
                            child: SizedBox(
                              height: 44,
                              child: Row(
                                children: [
                                  GestureDetector(
                                    onTap: () => Navigator.pop(context),
                                    behavior: HitTestBehavior.opaque,
                                    child: Container(
                                      width: 40,
                                      height: 40,
                                      decoration: BoxDecoration(
                                        color: t.card,
                                        shape: BoxShape.circle,
                                      ),
                                      child: Icon(
                                        QIcons.arrowDown,
                                        color: t.text,
                                        size: 20,
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: Text(
                                      (_page == 1 || coverLyricsOn)
                                          ? '歌词'
                                          : '正在播放',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 15,
                                        color: t.muted,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  QIconButton(
                                    icon: QIcons.moreVertical,
                                    color: t.text,
                                    bg: t.card,
                                    onTap: () => showSongDetailsSheet(
                                      context,
                                      song,
                                      onPlay: player.toggle,
                                      coordinator: widget.coordinator,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          Expanded(
                            child: PageView(
                              controller: _pages,
                              onPageChanged: (i) => setState(() {
                                _page = i;
                                _deferredReady = true;
                              }),
                              children: [
                                _coverPage(t, song, lyricIndex),
                                // 保活：切回歌词页列表偏移不丢，首帧在当前行。
                                // 展开动画期间先占位，不预建整页歌词列表。
                                if (_deferredReady || _page == 1)
                                  _KeepAlivePage(
                                    child: _lyricsPage(t, lyricIndex),
                                  )
                                else
                                  const SizedBox.shrink(),
                              ],
                            ),
                          ),
                          // 睡眠定时/收藏/加入歌单：进度条上方横向
                          // 三等分，裸图标不带圆底；进歌词页
                          // 一起淡出隐藏，高度保留防布局跳变。
                          SizedBox(
                            height: 38,
                            child: IgnorePointer(
                              ignoring: _page == 1 || coverLyricsOn,
                              child: AnimatedOpacity(
                                opacity: (_page == 1 || coverLyricsOn) ? 0 : 1,
                                duration: const Duration(milliseconds: 220),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Center(
                                        child: Semantics(
                                          button: true,
                                          label: '睡眠定时',
                                          child: Builder(
                                            builder: (btnContext) => GestureDetector(
                                              behavior: HitTestBehavior.opaque,
                                              onTap: () => showSleepTimerMenu(
                                                btnContext,
                                              ),
                                              child: Padding(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 10,
                                                      vertical: 4,
                                                    ),
                                                child: QPress(
                                                  child: Row(
                                                    mainAxisSize:
                                                        MainAxisSize.min,
                                                    children: [
                                                      Icon(
                                                        QIcons.timer,
                                                        size: 26,
                                                        color:
                                                            player
                                                                .sleepTimerActive
                                                            ? t.primary
                                                            : t.muted,
                                                      ),
                                                      if (player
                                                          .sleepTimerActive) ...[
                                                        const SizedBox(
                                                          width: 4,
                                                        ),
                                                        Text(
                                                          sleepTimerLabel(
                                                            player,
                                                          ),
                                                          style: TextStyle(
                                                            fontSize: 13,
                                                            fontWeight:
                                                                FontWeight.w800,
                                                            color: t.primary,
                                                          ),
                                                        ),
                                                      ],
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      child: Center(
                                        child: ValueListenableBuilder<List<Playlist>>(
                                          valueListenable:
                                              PlaylistService.playlists,
                                          builder: (context, _, _) {
                                            final fav =
                                                PlaylistService.isFavorite(
                                                  song.path,
                                                );
                                            return Semantics(
                                              button: true,
                                              label: fav ? '取消收藏' : '收藏到我喜欢',
                                              child: GestureDetector(
                                                behavior:
                                                    HitTestBehavior.opaque,
                                                onTap: () async {
                                                  final result =
                                                      await PlaylistService.toggleFavorite(
                                                        song,
                                                      );
                                                  if (context.mounted) {
                                                    qSnack(
                                                      context,
                                                      switch (result) {
                                                        PlaylistToggleResult
                                                            .added =>
                                                          '已收藏到「我喜欢」',
                                                        PlaylistToggleResult
                                                            .removed =>
                                                          '已取消收藏',
                                                        PlaylistToggleResult
                                                            .failed =>
                                                          '收藏操作失败，未保存，请重试',
                                                      },
                                                    );
                                                  }
                                                },
                                                child: Padding(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 10,
                                                        vertical: 4,
                                                      ),
                                                  child: QPress(
                                                    child: QPopOnChange(
                                                      active: fav,
                                                      child: Icon(
                                                        QIcons.heart,
                                                        size: 26,
                                                        color: fav
                                                            ? t.danger
                                                            : t.muted,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      child: Center(
                                        child: Semantics(
                                          button: true,
                                          label: '加入歌单',
                                          child: GestureDetector(
                                            behavior: HitTestBehavior.opaque,
                                            onTap: () => showAddToPlaylistSheet(
                                              context,
                                              song,
                                            ),
                                            child: Padding(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 10,
                                                    vertical: 4,
                                                  ),
                                              child: QPress(
                                                child: Icon(
                                                  QIcons.add,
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
                            ),
                          ),
                          const SizedBox(height: 2),
                          // 进度条触摸热区加高到 56dp（视觉不变）：prism Slider
                          // 本体高 44 居中，上下各 6dp 的条带由外层手势接管。
                          // 拖动只预览、松手才 seek 一次（见 _previewSeek）：
                          // 滑动全程不真跳播，无杂音，滑条跟手不抽搐。
                          ValueListenableBuilder<double?>(
                            valueListenable: _seekPreview,
                            builder: (context, previewValue, _) {
                              // 拖动/落点期间只认预览，不被位置流拽回；
                              // 切歌预览失效。歌词仍认真实位置。
                              final preview = _seekSongPath == song.path
                                  ? previewValue
                                  : null;
                              final frac = preview ?? baseFrac;
                              final displayPos =
                                  preview != null && dur.inMilliseconds > 0
                                  ? Duration(
                                      milliseconds:
                                          (preview * dur.inMilliseconds)
                                              .round(),
                                    )
                                  : pos;
                              return Column(
                                children: [
                                  LayoutBuilder(
                                    builder: (context, constraints) {
                                      double fracAt(double dx) =>
                                          (dx / constraints.maxWidth).clamp(
                                            0.0,
                                            1.0,
                                          );

                                      return GestureDetector(
                                        behavior: HitTestBehavior.opaque,
                                        onTapDown: (d) => _previewSeek(
                                          fracAt(d.localPosition.dx),
                                          song.path,
                                        ),
                                        onTapUp: (d) => _commitSeek(
                                          fracAt(d.localPosition.dx),
                                          dur,
                                          song.path,
                                        ),
                                        onTapCancel: _cancelSeekPreview,
                                        onHorizontalDragStart: (d) =>
                                            _previewSeek(
                                              fracAt(d.localPosition.dx),
                                              song.path,
                                            ),
                                        onHorizontalDragUpdate: (d) =>
                                            _previewSeek(
                                              fracAt(d.localPosition.dx),
                                              song.path,
                                            ),
                                        onHorizontalDragEnd: (_) {
                                          final f = _seekPreview.value;
                                          if (f != null) {
                                            _commitSeek(f, dur, song.path);
                                          }
                                        },
                                        onHorizontalDragCancel:
                                            _cancelSeekPreview,
                                        child: SizedBox(
                                          height: 56,
                                          child: Center(
                                            child: prism.Theme(
                                              data: prism.ThemeData(
                                                colorScheme:
                                                    prism.ColorScheme.fromSeed(
                                                      seedColor: t.primary,
                                                      brightness: t.dark
                                                          ? Brightness.dark
                                                          : Brightness.light,
                                                      style: prism
                                                          .ColorStyle
                                                          .tinted,
                                                    ),
                                              ),
                                              child: prism.Slider(
                                                value: frac.clamp(0.0, 1.0),
                                                onChanged: (v) =>
                                                    _previewSeek(v, song.path),
                                                onChangeEnd: (v) => _commitSeek(
                                                  v,
                                                  dur,
                                                  song.path,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                  Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(
                                        _fmt(displayPos),
                                        style: preview != null
                                            ? t.caption.copyWith(
                                                color: t.primary,
                                                fontWeight: FontWeight.w700,
                                              )
                                            : t.caption,
                                      ),
                                      Text(_fmt(dur), style: t.caption),
                                    ],
                                  ),
                                ],
                              );
                            },
                          ),
                          const SizedBox(height: 8),
                          _controls(t, player),
                        ],
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// 无音乐播放页 B 灰占位极简：灰音符大封面、未在播放、
  /// 进度 0:00、控制禁用；底栏点播放行可进入。
  Widget _emptyPlayerPage(BuildContext context, QTokens t) {
    final disabled = t.muted.withValues(alpha: 0.45);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 80),
      child: Column(
        children: [
          SizedBox(
            height: 44,
            child: Row(
              children: [
                GestureDetector(
                  onTap: () => Navigator.pop(context),
                  behavior: HitTestBehavior.opaque,
                  child: Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: t.card,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(QIcons.arrowDown, color: t.text, size: 20),
                  ),
                ),
                Expanded(
                  child: Text(
                    '正在播放',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 15,
                      color: t.muted,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 40),
              ],
            ),
          ),
          const Spacer(),
          const QCover(size: 280, radius: 14),
          const SizedBox(height: 26),
          Text(
            '未在播放',
            style: TextStyle(
              fontSize: 25,
              fontWeight: FontWeight.w900,
              color: t.muted,
            ),
          ),
          const SizedBox(height: 5),
          Text('选择一首歌曲开始播放', style: TextStyle(color: t.muted, fontSize: 14)),
          const Spacer(),
          Container(
            height: 4,
            decoration: BoxDecoration(
              color: t.text.withValues(alpha: t.dark ? 0.16 : 0.12),
              borderRadius: BorderRadius.circular(999),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('0:00', style: TextStyle(color: t.muted, fontSize: 12)),
              Text('0:00', style: TextStyle(color: t.muted, fontSize: 12)),
            ],
          ),
          const SizedBox(height: 18),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              SizedBox(
                width: 56,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(QIcons.list, size: 24, color: disabled),
                    const SizedBox(height: 2),
                    Text(
                      '顺序',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: disabled,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(QIcons.previous, size: 30, color: disabled),
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  color: t.neutralBadgeBg,
                  shape: BoxShape.circle,
                ),
                child: Icon(QIcons.play, color: disabled, size: 30),
              ),
              Icon(QIcons.next, size: 30, color: disabled),
              SizedBox(
                width: 56,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(QIcons.queue, size: 24, color: disabled),
                    const SizedBox(height: 2),
                    Text(
                      '队列',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: disabled,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _titleBlock(QTokens t, SongFile song, {double size = 25}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          song.title.isEmpty ? song.displayName : song.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: size,
            fontWeight: FontWeight.w900,
            color: t.text,
          ),
        ),
        const SizedBox(height: 5),
        Text(
          [
            if (song.artist.isNotEmpty) song.artist,
            if (song.album.isNotEmpty) song.album,
          ].join(' · '),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: t.muted, fontSize: 14),
        ),
      ],
    );
  }

  static double _lerp(double a, double b, double t) => a + (b - a) * t;

  /// 无框歌词列表：当前行放大变深、平滑滚动居中、上下行渐淡；
  /// 有逐字时间戳时当前行高亮从左向右扫过，无逐字自动整行版。
  Widget _lyricsList({
    required QTokens t,
    required ScrollController controller,
    required int lyricIndex,
    required bool cover,
    required double currentSize,
    required double normalSize,
  }) {
    if (_lyrics.isEmpty) {
      // 加载中不显示空状态，确认无歌词后才显示。
      if (_lyricsLoading) return const QLoading(text: '歌词加载中');
      return const QEmpty('暂无歌词', icon: QIcons.lyrics);
    }
    final heights = _heightsFor(cover: cover);
    return LayoutBuilder(
      builder: (context, constraints) {
        final pad = constraints.maxHeight / 2;
        return ListView.builder(
          controller: controller,
          physics: const ClampingScrollPhysics(),
          padding: EdgeInsets.symmetric(vertical: pad),
          itemCount: _lyrics.length,
          itemBuilder: (context, i) {
            final line = _lyrics[i];
            final isCurrent = i == lyricIndex;
            final distance = lyricIndex < 0 ? 2 : (i - lyricIndex).abs();
            final alpha = isCurrent
                ? 1.0
                : distance == 1
                ? 0.72
                : distance == 2
                ? 0.48
                : 0.32;
            // 行高固定（heights 按当前行字号实测）；主行永远按
            // currentSize 排版，只用 transform 缩放呈现大小，
            // 动画逐帧不改排版、不换行，消除缩放抖动。字重与
            // 颜色随同一 emphasis 连续插值，时长与滚动同步 420ms。
            return SizedBox(
              height: heights[i],
              child: Align(
                alignment: Alignment.centerLeft,
                child: TweenAnimationBuilder<double>(
                  tween: Tween(end: isCurrent ? 1.0 : 0.0),
                  duration: const Duration(milliseconds: 420),
                  curve: Curves.easeOutCubic,
                  builder: (context, e, _) => AnimatedOpacity(
                    opacity: alpha,
                    duration: const Duration(milliseconds: 420),
                    curve: Curves.easeOutCubic,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Transform.scale(
                            scale: _lerp(normalSize / currentSize, 1, e),
                            // 底边锚定：缩放不改变与译文的组内间距。
                            alignment: Alignment.bottomLeft,
                            child: isCurrent && line.hasWords
                                ? _karaokeText(line, i, currentSize, t)
                                : Text(
                                    line.text,
                                    style: TextStyle(
                                      fontSize: currentSize,
                                      fontVariations: [
                                        ui.FontVariation(
                                          'wght',
                                          _lerp(500, 900, e),
                                        ),
                                      ],
                                      color: Color.lerp(t.muted, t.text, e),
                                      height: 1.3,
                                    ),
                                  ),
                          ),
                          for (final sub in line.subs)
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Text(
                                sub,
                                style: TextStyle(
                                  fontSize: normalSize - 2,
                                  fontVariations: [
                                    ui.FontVariation(
                                      'wght',
                                      _lerp(500, 600, e),
                                    ),
                                  ],
                                  color: t.muted,
                                  height: 1.35,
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
          },
        );
      },
    );
  }

  /// 逐字当前行：按词比例逐字上色，已唱高亮色、正在唱的
  /// 字颜色连续插值、未唱淡色，分界平滑扫过不整字跳变；
  /// 位置 33ms 轮询插值，不再叠 Tween 延迟。整行无逐字时
  /// 走普通文本回退，译文小字灰色不扫。
  Widget _karaokeText(LyricLine line, int index, double fontSize, QTokens t) {
    final nextTime = index + 1 < _lyrics.length
        ? _lyrics[index + 1].time
        : null;
    return ValueListenableBuilder<Duration>(
      valueListenable: _pos,
      builder: (context, pos, _) {
        final fractions = LyricsService.wordFractions(
          line,
          pos,
          nextTime: nextTime,
        );
        final spans = <TextSpan>[];
        for (var i = 0; i < line.words.length; i++) {
          var text = line.words[i].text;
          if (i == 0) text = text.trimLeft();
          if (i == line.words.length - 1) text = text.trimRight();
          if (text.isEmpty) continue;
          final f = fractions[i];
          if (f >= 1) {
            spans.add(
              TextSpan(
                text: text,
                style: TextStyle(color: t.primary),
              ),
            );
          } else if (f <= 0) {
            spans.add(
              TextSpan(
                text: text,
                style: TextStyle(color: t.muted),
              ),
            );
          } else {
            // 词内逐字（rune）分配比例，正在唱的字颜色插值。
            final runes = text.runes.toList();
            final sung = f * runes.length;
            for (var j = 0; j < runes.length; j++) {
              final cf = (sung - j).clamp(0.0, 1.0);
              spans.add(
                TextSpan(
                  text: String.fromCharCode(runes[j]),
                  style: TextStyle(color: Color.lerp(t.muted, t.primary, cf)),
                ),
              );
            }
          }
        }
        return Text.rich(
          TextSpan(children: spans),
          style: TextStyle(
            fontSize: fontSize,
            fontWeight: FontWeight.w900,
            height: 1.3,
          ),
        );
      },
    );
  }

  /// 封面页：大封面，或点封面动画切到样式二「中封面+标题+无框歌词」
  /// （开关控制，关掉点封面直接进全屏歌词）；再点封面反向切回。
  /// 封面缩小飞左上、标题跟随、歌词自下淡入，与 mock 一致。
  Widget _coverPage(QTokens t, SongFile song, int lyricIndex) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final height = constraints.maxHeight;
        final bigSize = math.min(
          math.min(width, 320.0),
          math.max(140.0, height - 190),
        );
        const smallSize = 150.0;
        const titleHeight = 66.0;
        // 大封面态：封面居中偏上（上下留白 1:2，整体抬高后不贴底），
        // 标题在封面下方；歌词态：封面 150 在左上，标题在其右侧。
        final free = math.max(0.0, height - bigSize - 26 - titleHeight);
        final bigCoverX = (width - bigSize) / 2;
        final bigCoverY = free / 3;
        const smallCoverY = 24.0;
        final lyricsTop = smallCoverY + smallSize + 20;
        return AnimatedBuilder(
          animation: _coverAnim,
          builder: (context, _) {
            final raw = _coverAnim.value;
            final v = Curves.easeInOutCubic.transform(raw);
            final coverSize = _lerp(bigSize, smallSize, v);
            final coverX = _lerp(bigCoverX, 0, v);
            final coverY = _lerp(bigCoverY, smallCoverY, v);
            final titleX = _lerp(0, smallSize + 16, v);
            final titleY = _lerp(
              bigCoverY + bigSize + 26,
              smallCoverY + (smallSize - titleHeight) / 2,
              v,
            );
            final titleWidth = _lerp(width, width - smallSize - 16, v);
            final lyricsOpacity = ((v - 0.25) / 0.75).clamp(0.0, 1.0);
            return Stack(
              clipBehavior: Clip.none,
              children: [
                // 无框歌词：自下淡入上移，位置在小封面+标题下方。
                Positioned(
                  left: 0,
                  right: 0,
                  top: lyricsTop,
                  bottom: 0,
                  child: IgnorePointer(
                    ignoring: raw < 0.5,
                    child: Opacity(
                      opacity: lyricsOpacity,
                      child: Transform.translate(
                        offset: Offset(0, 34 * (1 - lyricsOpacity)),
                        // 封面态下歌词不可见：展开动画期间不建列表，
                        // 延后预热或点封面时再建。
                        child: (raw == 0 && !_deferredReady)
                            ? const SizedBox.shrink()
                            : _lyricsList(
                                t: t,
                                controller: _coverLyricScroll,
                                lyricIndex: lyricIndex,
                                cover: true,
                                currentSize: 20,
                                normalSize: 16,
                              ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: titleX,
                  top: titleY,
                  width: titleWidth,
                  child: _titleBlock(t, song, size: _lerp(25, 22, v)),
                ),
                Positioned(
                  left: coverX,
                  top: coverY,
                  width: coverSize,
                  height: coverSize,
                  // 封面拖动优先：_TiltCover 独占手势，位移过阈值
                  // 锁定倾斜（取消点击切歌词与横滑歌词），未过
                  // 阈值松手才算点击。
                  child: Hero(
                    tag: 'qingling-player-cover',
                    flightShuttleBuilder: _coverFlightShuttle,
                    curve: _playerExpandCurve,
                    reverseCurve: _playerRetractCurve,
                    child: _TiltCover(
                      onTap: _onCoverTap,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: FittedBox(
                          fit: BoxFit.cover,
                          child: QSongCover(
                            song: song,
                            size: bigSize,
                            radius: 14,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  /// 样式一全屏歌词：只展示歌词，不显示封面与歌曲信息，
  /// 歌词区占满整页；无框歌词当前行放大居中同步滚动、
  /// 上下淡出。点封面进的样式二（封面+歌词）不在此列。
  Widget _lyricsPage(QTokens t, int lyricIndex) {
    return _lyricsList(
      t: t,
      controller: _lyricScroll,
      lyricIndex: lyricIndex,
      cover: false,
      currentSize: 23,
      normalSize: 17,
    );
  }

  Widget _controls(QTokens t, PlayerService player) {
    // 随机+循环合二为一（原随机位）：点按轮换
    // 顺序→随机→列表循环→单曲循环，图标下小字标当前模式。
    final modeIcon = switch (player.mode) {
      PlayMode.sequential => QIcons.list,
      PlayMode.shuffle => QIcons.shuffle,
      PlayMode.repeatAll => QIcons.repeat,
      PlayMode.repeatOne => QIcons.repeatOne,
    };
    final modeActive = player.mode != PlayMode.sequential;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        QPress(
          child: Semantics(
            button: true,
            label: '播放模式：${player.mode.label}，点按切换',
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: player.cycleMode,
              child: SizedBox(
                width: 56,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (player.mode == PlayMode.sequential)
                      QSequentialIcon(size: 24, color: t.muted)
                    else
                      Icon(
                        modeIcon,
                        size: 24,
                        color: modeActive ? t.primary : t.muted,
                      ),
                    const SizedBox(height: 2),
                    Text(
                      player.mode.shortLabel,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: modeActive ? t.primary : t.muted,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        QPress(
          child: IconButton(
            iconSize: 30,
            onPressed: player.skipToPrevious,
            icon: Icon(QIcons.previous, color: t.text),
          ),
        ),
        QPress(
          child: GestureDetector(
            onTap: player.toggle,
            behavior: HitTestBehavior.opaque,
            child: Container(
              width: 72,
              height: 72,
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
                color: t.primaryText,
                size: 30,
              ),
            ),
          ),
        ),
        QPress(
          child: IconButton(
            iconSize: 30,
            onPressed: player.skipToNext,
            icon: Icon(QIcons.next, color: t.text),
          ),
        ),
        // 音乐列表（播放队列）：原循环位。
        QPress(
          child: Semantics(
            button: true,
            label: '播放队列',
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => showPlayQueueSheet(context),
              child: SizedBox(
                width: 56,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(QIcons.queue, size: 24, color: t.muted),
                    const SizedBox(height: 2),
                    Text(
                      '队列',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: t.muted,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 边栏封面：取候选里第一首有封面的歌（62dp），都没有用
/// 灰音符占位。抽屉首次露出才解析，避免冷启动抢封面限流；
/// 顺序逐首查（同步命中优先，未命中才异步读），最多查 60 首
/// 防全无封面大库逐首读盘，预建完成后基本全是同步命中。

/// 边栏柔白组图标：72 同尺寸，全部歌曲自绘唱片、我喜欢粉红
/// 实心心、新建粗加号；整块随 item 一起弹性膨大。
class _DrawerGlyph extends StatelessWidget {
  const _DrawerGlyph({required this.t, required this.kind});
  final QTokens t;
  final String kind;
  @override
  Widget build(BuildContext context) {
    return Container(
      width: 72,
      height: 72,
      decoration: BoxDecoration(
        color: t.accentSofter,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Center(
        child: switch (kind) {
          'heart' => const Icon(
            QIcons.heart,
            size: 38,
            color: Color(0xFFFF4D6D),
          ),
          'add' => Icon(QIcons.add, size: 36, color: t.primary),
          'online' => Icon(QIcons.online, size: 36, color: t.primary),
          'album' => Icon(QIcons.album, size: 36, color: t.primary),
          'playlist' => Icon(QIcons.playlist, size: 36, color: t.primary),
          'artist' => Icon(QIcons.artist, size: 36, color: t.primary),
          _ => CustomPaint(size: const Size(42, 42), painter: _DiscPainter(t)),
        },
      ),
    );
  }
}

class _DiscPainter extends CustomPainter {
  const _DiscPainter(this.t);
  final QTokens t;
  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.width / 2;
    canvas.drawCircle(c, r, Paint()..color = t.primary);
    canvas.drawCircle(
      c,
      r * 0.62,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = Colors.white.withValues(alpha: 0.35),
    );
    canvas.drawCircle(c, r * 0.30, Paint()..color = Colors.white);
    canvas.drawCircle(c, r * 0.12, Paint()..color = t.primary);
  }

  @override
  bool shouldRepaint(_DiscPainter old) => old.t != t;
}

/// 播放页流体背景：默认从封面取色（四象限平均），无封面用
/// 预制色彩；色团缓慢漂移，低透明度不抢文字。
class _FluidBackground extends StatefulWidget {
  const _FluidBackground({required this.song, required this.t});
  final SongFile? song;
  final QTokens t;
  @override
  State<_FluidBackground> createState() => _FluidBackgroundState();
}

class _FluidBackgroundState extends State<_FluidBackground>
    with SingleTickerProviderStateMixin {
  static final _cache = <String, List<Color>>{};

  /// 取色缓存更新通知：播放页跟色 tokens 靠它刷新。
  static final cacheVersion = ValueNotifier<int>(0);
  static const _preset = [
    Color(0xFF88C6EC),
    Color(0xFF1687FF),
    Color(0xFFFFC46B),
    Color(0xFFFF8FA3),
  ];
  // 42 秒一轮：四团周期 7/8.4/6/7 秒（整除 42，循环无跳变），
  // 相位错开不同步流动。旧版 18 秒往返、位移仅 8% 看着像静态。
  late final _anim = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 42),
  )..repeat();
  List<Color> _fromColors = _preset;
  List<Color> _toColors = _preset;
  late final _colorAnim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 600),
  );

  List<Color> get _colors => [
    for (var i = 0; i < 4; i++)
      Color.lerp(_fromColors[i], _toColors[i], _colorAnim.value) ??
          _toColors[i],
  ];

  bool _notifyScheduled = false;

  void _setColors(List<Color> colors) {
    _fromColors = _colors;
    _toColors = colors;
    _colorAnim.forward(from: 0);
    // 缓存命中可能在构建期同步走到这里：通知延到帧后合并。
    if (_notifyScheduled) return;
    _notifyScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _notifyScheduled = false;
      cacheVersion.value++;
    });
  }

  @override
  void initState() {
    super.initState();
    _extract();
  }

  @override
  void didUpdateWidget(_FluidBackground old) {
    super.didUpdateWidget(old);
    if (old.song?.path != widget.song?.path) _extract();
  }

  Future<void> _extract() async {
    final song = widget.song;
    if (song == null) {
      _setColors(_preset);
      return;
    }
    final hit = _cache[song.path];
    if (hit != null) {
      _setColors(hit);
      return;
    }
    // 在线歌封面走 artworkUrl 下载缓存取色，与本地同口径；
    // 失败回退预制色彩。
    Uint8List? bytes;
    try {
      bytes = song.isOnline
          ? await OnlineService.coverBytes(song.artworkUrl)
          : await CoverArtService.load(
              song.id,
              song.path,
              song.sizeBytes,
              maxSize: 64,
              mtime: song.dateModified,
            );
    } catch (_) {
      bytes = null;
    }
    if (!mounted || widget.song?.path != song.path) return;
    if (bytes == null) {
      // 取色失败不缓存预制色：封面下载瞬时失败时缓存成
      // 预制色，自动续播切到这首流体色就一直不对；不
      // 缓存则下次切回/重进播放页会重新取色。
      _setColors(_preset);
      return;
    }
    try {
      final codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: 16,
        targetHeight: 16,
      );
      final frame = await codec.getNextFrame();
      final data = await frame.image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (data == null || !mounted) return;
      final w = frame.image.width, h = frame.image.height;
      Color avg(int x0, int y0) {
        var r = 0, g = 0, b = 0, n = 0;
        for (var y = y0; y < y0 + h ~/ 2; y++) {
          for (var x = x0; x < x0 + w ~/ 2; x++) {
            final i = (y * w + x) * 4;
            r += data.getUint8(i);
            g += data.getUint8(i + 1);
            b += data.getUint8(i + 2);
            n++;
          }
        }
        final avgColor = Color.fromARGB(255, r ~/ n, g ~/ n, b ~/ n);
        // 象限平均会把颜色洗灰：提饱和、压亮度，流体才看得出取色。
        final hsl = HSLColor.fromColor(avgColor);
        return hsl
            .withSaturation((hsl.saturation * 1.7 + 0.18).clamp(0.35, 1.0))
            .withLightness(hsl.lightness.clamp(0.32, 0.62))
            .toColor();
      }

      final colors = [
        avg(0, 0),
        avg(w ~/ 2, 0),
        avg(0, h ~/ 2),
        avg(w ~/ 2, h ~/ 2),
      ];
      _cache[song.path] = colors;
      if (mounted && widget.song?.path == song.path) {
        _setColors(colors);
      }
    } catch (_) {
      if (mounted) _setColors(_preset);
    }
  }

  @override
  void dispose() {
    _anim.dispose();
    _colorAnim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: Listenable.merge([_anim, _colorAnim]),
        builder: (context, _) => CustomPaint(
          painter: _FluidPainter(
            colors: _colors,
            phase: _anim.value,
            base: widget.t.page,
            dark: widget.t.dark,
          ),
          size: Size.infinite,
        ),
      ),
    );
  }
}

class _FluidPainter extends CustomPainter {
  const _FluidPainter({
    required this.colors,
    required this.phase,
    required this.base,
    required this.dark,
  });
  final List<Color> colors;
  final double phase;
  final Color base;
  final bool dark;
  @override
  void paint(Canvas canvas, Size size) {
    // 底色先染一层主色，整页立刻能看出封面色调。
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..color = Color.alphaBlend(
          colors[0].withValues(alpha: dark ? 0.38 : 0.30),
          base,
        ),
    );
    // 加强版流动：横向位移约 20% 屏宽、纵向约 12% 屏高，
    // 各团周期/相位错开，半径 ±15% 呼吸缩放。
    const cycles = [6.0, 5.0, 7.0, 6.0];
    const offsets = [0.0, 0.37, 0.61, 0.83];
    const bases = [
      Offset(0.18, 0.16),
      Offset(0.86, 0.30),
      Offset(0.22, 0.82),
      Offset(0.80, 0.88),
    ];
    for (var i = 0; i < 4; i++) {
      final a = 2 * math.pi * (phase * cycles[i] + offsets[i]);
      final center = Offset(
        size.width * (bases[i].dx + 0.10 * math.sin(a)),
        size.height * (bases[i].dy + 0.06 * math.cos(a * 0.9 + i)),
      );
      final r = size.width * 0.62 * (1 + 0.15 * math.sin(a + 1.3));
      final paint = Paint()
        ..shader = ui.Gradient.radial(
          center,
          r,
          [
            colors[i].withValues(alpha: dark ? 0.62 : 0.58),
            colors[i].withValues(alpha: 0.22),
            colors[i].withValues(alpha: 0),
          ],
          [0.0, 0.55, 1.0],
        );
      canvas.drawCircle(center, r, paint);
    }
  }

  @override
  bool shouldRepaint(_FluidPainter old) =>
      old.phase != phase || old.colors != colors || old.base != base;
}

/// 封面镜面倾斜：Listener 只听指针不进手势竞技场，不与点按
/// 切歌词/横滑歌词冲突；拖动沿对角跟手倾斜，透明薄膜局部
/// 反光随倾斜移动，松手弹性回正。
/// 按下即赢下手势竞技场：封面上的拖动不被横滑歌词抢走，
/// 点击改由 _TiltCover 按位移阈值手动判定。
class _ImmediateRecognizer extends OneSequenceGestureRecognizer {
  @override
  void addPointer(PointerDownEvent event) {
    startTrackingPointer(event.pointer);
    resolve(GestureDisposition.accepted);
  }

  @override
  void handleEvent(PointerEvent event) {}

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  String get debugDescription => 'tiltCoverImmediate';
}

class _TiltCover extends StatefulWidget {
  const _TiltCover({required this.child, this.onTap});
  final Widget child;
  final VoidCallback? onTap;
  @override
  State<_TiltCover> createState() => _TiltCoverState();
}

class _TiltCoverState extends State<_TiltCover> {
  Offset _tilt = Offset.zero;
  bool _down = false;
  bool _dragLocked = false;
  static const _tapThreshold = 12.0;

  // 固定光源：左上前方。视线 V=(0,0,1)，半角向量 h=normalize(L+V)。
  static const _light = (-0.45, -0.60, 0.66);

  @override
  Widget build(BuildContext context) {
    return RawGestureDetector(
      gestures: {
        _ImmediateRecognizer:
            GestureRecognizerFactoryWithHandlers<_ImmediateRecognizer>(
              () => _ImmediateRecognizer(),
              (_) {},
            ),
      },
      child: Listener(
        onPointerDown: (_) => setState(() {
          _down = true;
          _dragLocked = false;
        }),
        // 拖动 1:1 跟手：位移直接换算倾角，无平滑、无延迟；
        // 倾斜轴与手指位移一致（抓住封面往哪拖、哪边朝向观者）。
        // 位移过阈值锁定拖动倾斜，取消点击与横滑歌词。
        onPointerMove: (e) => setState(() {
          _tilt = Offset(
            (_tilt.dx + e.delta.dx).clamp(-72.0, 72.0),
            (_tilt.dy + e.delta.dy).clamp(-72.0, 72.0),
          );
          if (_tilt.distance > _tapThreshold) _dragLocked = true;
        }),
        onPointerUp: (_) {
          final wasTap = !_dragLocked;
          setState(() {
            _down = false;
            _dragLocked = false;
            _tilt = Offset.zero;
          });
          // 未过阈值松手才算点击切歌词。
          if (wasTap) widget.onTap?.call();
        },
        onPointerCancel: (_) => setState(() {
          _down = false;
          _dragLocked = false;
          _tilt = Offset.zero;
        }),
        child: TweenAnimationBuilder<Offset>(
          tween: Tween(end: _tilt),
          // 按下时时长 0 立即跟手；松手才弹性回正。
          duration: Duration(milliseconds: _down ? 0 : 520),
          curve: Curves.elasticOut,
          builder: (context, tilt, _) {
            final rx = (tilt.dy / 327).clamp(-0.22, 0.22);
            final ry = (-tilt.dx / 327).clamp(-0.22, 0.22);
            // 法线 n=Rx(Ry(0,0,1))；镜面高光强度 pow(max(n·h,0),24)，
            // 高光位置由反射向量 r=2(n·V)n-V 投影决定。
            final nx = math.sin(ry);
            final ny = -math.cos(ry) * math.sin(rx);
            final nz = math.cos(ry) * math.cos(rx);
            final hx = _light.$1, hy = _light.$2, hz = _light.$3 + 1;
            final hl = math.sqrt(hx * hx + hy * hy + hz * hz);
            final ndh = math.max(0.0, (nx * hx + ny * hy + nz * hz) / hl);
            final spec = math.pow(ndh, 24).toDouble();
            final rxv = 2 * nz * nx, ryv = 2 * nz * ny;
            // 原版单束镜面反光：一道斜带，方向沿反射投影，
            // 位置随投影移动，倾角越大反射越强；不用多束柔光。
            final rl = math.sqrt(rxv * rxv + ryv * ryv);
            final dx = rl < 0.01 ? 0.707 : rxv / rl;
            final dy = rl < 0.01 ? 0.707 : ryv / rl;
            final cx = (rxv * 1.6).clamp(-1.0, 1.0);
            final cy = (ryv * 1.6).clamp(-1.0, 1.0);
            final tiltAmt = math.min(1.0, rl / 0.44);
            final bandAlpha = 0.04 + 0.34 * spec * (0.35 + 0.65 * tiltAmt);
            return Transform(
              alignment: Alignment.center,
              transform: Matrix4.identity()
                ..setEntry(3, 2, 0.0012)
                ..rotateX(rx)
                ..rotateY(ry),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  widget.child,
                  IgnorePointer(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(14),
                      child: ValueListenableBuilder<String>(
                        valueListenable: SettingsService.coverLightNotifier,
                        builder: (context, light, _) => light == 'soft'
                            // 柔和多光：三处径向柔光随反射投影漂移。
                            ? Stack(
                                fit: StackFit.expand,
                                children: [
                                  for (final (ox, oy, a) in [
                                    (cx, cy, 0.22),
                                    (cx - 0.7, cy + 0.5, 0.12),
                                    (cx + 0.6, cy - 0.6, 0.10),
                                  ])
                                    DecoratedBox(
                                      decoration: BoxDecoration(
                                        gradient: RadialGradient(
                                          center: Alignment(
                                            ox.clamp(-1.0, 1.0),
                                            oy.clamp(-1.0, 1.0),
                                          ),
                                          radius: 1.1,
                                          colors: [
                                            Colors.white.withValues(
                                              alpha: a * (0.4 + spec),
                                            ),
                                            Colors.white.withValues(alpha: 0),
                                          ],
                                        ),
                                      ),
                                    ),
                                ],
                              )
                            // 镜面（默认）：原版单束斜带。
                            : DecoratedBox(
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    begin: Alignment(cx - dx, cy - dy),
                                    end: Alignment(cx + dx, cy + dy),
                                    colors: [
                                      Colors.white.withValues(alpha: 0),
                                      Colors.white.withValues(alpha: bandAlpha),
                                      Colors.white.withValues(alpha: 0),
                                    ],
                                    stops: const [0.32, 0.5, 0.68],
                                  ),
                                ),
                              ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _DrawerCover extends StatefulWidget {
  const _DrawerCover({
    required this.candidates,
    required this.coverKey,
    required this.active,
    this.artworkUrl,
  });
  final List<SongFile> candidates;
  final String coverKey;
  final bool active;

  /// 歌单自身封面 URL（在线歌单加入主页时落盘），
  /// 优先于借首曲封面；加载失败回退候选歌曲。
  final String? artworkUrl;
  @override
  State<_DrawerCover> createState() => _DrawerCoverState();
}

class _DrawerCoverState extends State<_DrawerCover> {
  static const _size = 72.0;
  SongFile? _song;
  Uint8List? _bytes;
  bool _resolved = false;
  bool _resolving = false;

  @override
  void initState() {
    super.initState();
    if (widget.active) _resolve();
  }

  @override
  void didUpdateWidget(_DrawerCover old) {
    super.didUpdateWidget(old);
    if (old.coverKey != widget.coverKey) {
      _song = null;
      _bytes = null;
      _resolved = false;
      _resolving = false;
    }
    if (widget.active && !_resolved && !_resolving) _resolve();
  }

  Future<void> _resolve() async {
    _resolving = true;
    try {
      await _resolveInner();
    } catch (_) {
      if (mounted) {
        setState(() {
          _resolved = true;
          _resolving = false;
        });
      }
    }
  }

  Future<void> _resolveInner() async {
    final key = widget.coverKey;
    // 1) 歌单自身封面（在线歌单落盘的封面 URL）。
    final own = widget.artworkUrl;
    if (own != null && own.isNotEmpty) {
      final bytes = await OnlineService.coverBytes(own);
      if (!mounted || widget.coverKey != key) return;
      if (bytes != null) {
        setState(() {
          _bytes = bytes;
          _resolved = true;
          _resolving = false;
        });
        return;
      }
      // 失败回退借首曲封面（下方候选逐首试）。
    }
    // 2) 候选歌曲逐首：在线歌走封面 URL，本地歌走内嵌图。
    SongFile? found;
    Uint8List? foundBytes;
    var checked = 0;
    for (final song in widget.candidates) {
      if (checked++ >= 60) break;
      if (song.isOnline) {
        final url = song.artworkUrl;
        if (url == null || url.isEmpty) continue;
        final bytes = await OnlineService.coverBytes(url);
        if (!mounted || widget.coverKey != key) return;
        if (bytes != null) {
          foundBytes = bytes;
          break;
        }
        continue;
      }
      final (hit, bytes) = CoverArtService.peekSync(
        song.path,
        song.sizeBytes,
        maxSize: 186,
        mtime: song.dateModified,
      );
      if (hit) {
        if (bytes != null) {
          found = song;
          break;
        }
        continue;
      }
      final loaded = await CoverArtService.load(
        song.id,
        song.path,
        song.sizeBytes,
        maxSize: 186,
        mtime: song.dateModified,
      );
      if (!mounted || widget.coverKey != key) return;
      if (loaded != null) {
        found = song;
        break;
      }
    }
    if (!mounted || widget.coverKey != key) return;
    setState(() {
      _song = found;
      _bytes = foundBytes;
      _resolved = true;
      _resolving = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    if (bytes != null) return QCover(size: _size, bytes: bytes, radius: 18);
    final song = _song;
    if (song == null) {
      // 未解析完与确认无封面都显示灰音符占位，不闪透明空位。
      return const QCover(size: _size, radius: 18);
    }
    return QSongCover(song: song, size: _size, radius: 18);
  }
}
