import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show ImageFilter;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding;

import '../models/song_file.dart';
import '../services/media_tags_service.dart';
import '../services/online/online_service.dart';
import '../services/search_service.dart';
import '../services/settings_service.dart';
import 'package:mingcute_flutter/mingcute_static.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

/// 清聆图标：MingCute Filled 实心（Apache-2.0），静态常量走字体树摇，
/// 只打包实际用到的图标。未选中中性灰、选中高亮色由调用处给色。
class QIcons {
  const QIcons._();
  static const library = MingCuteFilledConst.music;
  static const organize = MingCuteFilledConst.sparkles;
  static const mine = MingCuteFilledConst.user_3;
  static const search = MingCuteFilledConst.search;
  static const refresh = MingCuteFilledConst.refresh_1;
  static const play = MingCuteFilledConst.play;
  static const pause = MingCuteFilledConst.pause;
  static const stop = MingCuteFilledConst.stop;
  static const next = MingCuteFilledConst.skip_forward;
  static const previous = MingCuteFilledConst.skip_previous;
  static const music = MingCuteFilledConst.music;
  static const copy = MingCuteFilledConst.copy_2;
  static const waveform = MingCuteFilledConst.audio_waveform;
  static const lyrics = MingCuteFilledConst.text;
  static const recycle = MingCuteFilledConst.recycle;
  static const chart = MingCuteFilledConst.chart_pie;
  static const list = MingCuteFilledConst.list_check;
  static const repeat = MingCuteFilledConst.repeat;
  static const repeatOne = MingCuteFilledConst.repeat_one;
  static const shuffle = MingCuteFilledConst.shuffle;
  static const shield = MingCuteFilledConst.shield;
  static const radar = MingCuteFilledConst.radar;
  static const clock = MingCuteFilledConst.clock_2;
  static const settings = MingCuteFilledConst.settings_1;
  static const backup = MingCuteFilledConst.database_backup;
  static const folder = MingCuteFilledConst.folder;
  static const info = MingCuteFilledConst.information;
  static const download = MingCuteFilledConst.download;
  static const scale = MingCuteFilledConst.scale;
  static const feedback = MingCuteFilledConst.message_3;
  static const share = MingCuteFilledConst.share_2;
  static const delete = MingCuteFilledConst.delete_2;
  static const deleteSweep = MingCuteFilledConst.broom;
  // 恢复：逆时针箭头。MingCute restore 字形像复制双页，
  // 真机反馈看不懂，换 history_anticlockwise。
  static const restore = MingCuteFilledConst.history_anticlockwise;
  static const edit = MingCuteFilledConst.edit;
  static const tag = MingCuteFilledConst.tag;
  static const more = MingCuteFilledConst.more_1;
  // 纵向三点：行尾入口用，横向太占位。
  static const moreVertical = MingCuteFilledConst.more_2;
  static const chevronRight = MingCuteFilledConst.right;
  static const arrowBack = MingCuteFilledConst.arrow_left;
  static const arrowDown = MingCuteFilledConst.down;
  static const expandMore = MingCuteFilledConst.down;
  static const expandLess = MingCuteFilledConst.up;
  static const warning = MingCuteFilledConst.warning;
  static const image = MingCuteFilledConst.pic;
  static const check = MingCuteFilledConst.check;
  static const sort = MingCuteFilledConst.az_sort_ascending_letters;
  static const star = MingCuteFilledConst.star;
  static const rule = MingCuteFilledConst.list_check;
  static const eyeOff = MingCuteFilledConst.eye_off;
  static const fingerprint = MingCuteFilledConst.fingerprint;
  static const split = MingCuteFilledConst.arrows_left;
  static const timer = MingCuteFilledConst.time;
  static const update = MingCuteFilledConst.refresh_2;
  static const darkMode = MingCuteFilledConst.moon;
  static const bug = MingCuteFilledConst.bug;
  static const newFolder = MingCuteFilledConst.folder;
  static const heart = MingCuteFilledConst.heart;
  static const box = MingCuteFilledConst.box;
  static const locate = MingCuteFilledConst.aiming_2;
  static const queue = MingCuteFilledConst.playlist;
  static const playlist = MingCuteFilledConst.playlist;
  static const add = MingCuteFilledConst.add;
  static const album = MingCuteFilledConst.album;
  static const online = MingCuteFilledConst.earth;
  static const sourcePlugin = MingCuteFilledConst.cloud;
  static const artist = MingCuteFilledConst.user_3;
  // 队列拖拽手柄选 A 细线版（Regular），不用 Filled 粗版；
  // 全应用图标实心口径的唯一例外。
  static const dragHandle = MingCuteRegularConst.rows_3;
}

/// 顺序播放图标：两根平行同向（向右）箭头，自绘与通知栏
/// ic_stat_mode_sequential 同形。上下箭头留足间隙、箭头头
/// 不碰另一根，头不大、小尺寸下清晰不糊。
class QSequentialIcon extends StatelessWidget {
  const QSequentialIcon({super.key, required this.size, required this.color});
  final double size;
  final Color color;
  @override
  Widget build(BuildContext context) =>
      CustomPaint(size: Size.square(size), painter: _SequentialPainter(color));
}

class _SequentialPainter extends CustomPainter {
  const _SequentialPainter(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final k = size.width / 24;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2 * k
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    for (final y in [8.0, 16.0]) {
      canvas.drawLine(Offset(4 * k, y * k), Offset(16.5 * k, y * k), paint);
      final head = Path()
        ..moveTo(13.8 * k, (y - 2.6) * k)
        ..lineTo(17.4 * k, y * k)
        ..lineTo(13.8 * k, (y + 2.6) * k);
      canvas.drawPath(head, paint);
    }
  }

  @override
  bool shouldRepaint(_SequentialPainter old) => old.color != color;
}

/// 清聆设计令牌：唯一定义处，逐项对照当前 mock
/// ui-mock/flclash-motion-optimized.html。
/// 白色表面 + 单一摄取高亮色：accent 为当前高亮色，
/// soft/softer/selected/iconTile/badge 全部由它派生，不再有蓝金双色。
/// 静态滚动物理：内容不满屏完全不可拖（不接受用户位移），
/// 内容超屏才可滚，到边钳制不拉伸不回弹。全应用经
/// MaterialApp.scrollBehavior 统一生效。
class QScrollPhysics extends ClampingScrollPhysics {
  const QScrollPhysics({super.parent});

  @override
  QScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      QScrollPhysics(parent: buildParent(ancestor));

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) =>
      position.maxScrollExtent > 0.5;
}

/// 方向锁定的横向拖拽识别器：横向净位移超过 [threshold] 且
/// 超过纵向净位移的 [dominance] 倍才锁定横向；斜滑时纵向
/// 列表先过自身阈值赢得手势，下滑歌曲不会横移页面。
/// 一旦锁定，后续纵向漂移不再带偏（手势竞技场已判横向胜）。
/// [acceptDirection] 为 1 只认右滑、-1 只认左滑、null 双向；
/// [enabled] 为 false 时永不锁定。两者可在 RawGestureDetector
/// 的 initializer 里随 build 更新。
class DirectionLockedHorizontalDragGestureRecognizer
    extends HorizontalDragGestureRecognizer {
  DirectionLockedHorizontalDragGestureRecognizer({super.debugOwner});

  static const threshold = 24.0;
  static const dominance = 2.0;

  int? acceptDirection;
  bool enabled = true;
  Offset _total = Offset.zero;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _total = Offset.zero;
    super.addAllowedPointer(event);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerMoveEvent) _total += event.delta;
    super.handleEvent(event);
  }

  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) {
    if (!enabled) return false;
    final dx = _total.dx.abs();
    final dy = _total.dy.abs();
    if (dx <= threshold || dx <= dy * dominance) return false;
    if (acceptDirection != null && _total.dx.sign != acceptDirection) {
      return false;
    }
    return true;
  }
}

/// 选项行统一按压：膨大到约 1.04 增触感，弹簧稍快带过冲，
/// 无底色、只膨大加暗灰阴影显眼但不夸张；不跟手拖动，页面静态不变。
/// QRow、重复组行、曲库行共用。
class QPress extends StatefulWidget {
  const QPress({
    super.key,
    required this.child,
    this.scale = pressScale,
    this.shadow = true,
  });
  final Widget child;

  /// 按住放大倍数；菜单等贴边容器里调小，避免行缘贴到容器边缘。
  final double scale;

  /// 是否绘边缘阴影；贴边容器里阴影会被裁切挤成细线，关掉。
  final bool shadow;

  /// 按住时目标放大倍数。
  static const pressScale = 1.04;

  /// 弹簧：比 prism 默认（刚度 311）更快，阻尼比 0.55 带一点过冲回弹。
  static final spring = SpringDescription.withDampingRatio(
    mass: 1,
    stiffness: 520,
    ratio: 0.55,
  );

  @override
  State<QPress> createState() => _QPressState();
}

class _QPressState extends State<QPress> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController.unbounded(
    vsync: this,
  );
  int? _pointer;

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _to(double target) {
    _c.animateWith(
      SpringSimulation(QPress.spring, _c.value, target, _c.velocity),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: (e) {
        if (_pointer != null) return;
        _pointer = e.pointer;
        _to(1);
      },
      onPointerUp: (e) {
        if (e.pointer != _pointer) return;
        _pointer = null;
        _to(0);
      },
      onPointerCancel: (e) {
        if (e.pointer != _pointer) return;
        _pointer = null;
        _to(0);
      },
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, child) {
          final v = _c.value;
          final glow = v.clamp(0.0, 1.0);
          return Transform.scale(
            scale: 1 + (widget.scale - 1) * v,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                if (widget.shadow && glow > 0.01)
                  Positioned.fill(
                    child: IgnorePointer(
                      // 按键本身透明，BoxShadow 的模糊会透进内部成一层
                      // 灰底；改自绘阴影并挖掉内部，只留边缘外一圈。
                      child: CustomPaint(painter: _QPressShadowPainter(glow)),
                    ),
                  ),
                child!,
              ],
            ),
          );
        },
        child: widget.child,
      ),
    );
  }
}

/// 状态翻转膨大：active 变 true 时弹性放大过冲回弹（收藏心形），
/// 变 false 时轻缩再回正（取消收藏）。只做 transform 缩放，
/// 不改布局尺寸，周边控件不跳。
class QPopOnChange extends StatefulWidget {
  const QPopOnChange({super.key, required this.active, required this.child});
  final bool active;
  final Widget child;

  @override
  State<QPopOnChange> createState() => _QPopOnChangeState();
}

class _QPopOnChangeState extends State<QPopOnChange> {
  double _scale = 1;
  bool _returning = false;

  @override
  void didUpdateWidget(QPopOnChange old) {
    super.didUpdateWidget(old);
    if (old.active != widget.active) {
      _returning = false;
      _scale = widget.active ? 1.45 : 0.78;
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedScale(
      scale: _scale,
      duration: Duration(milliseconds: _returning ? 420 : 140),
      curve: _returning ? Curves.elasticOut : Curves.easeOut,
      onEnd: () {
        if (!_returning && _scale != 1 && mounted) {
          setState(() {
            _returning = true;
            _scale = 1;
          });
        }
      },
      child: widget.child,
    );
  }
}

/// 按压阴影：模糊圆角矩形挖掉按键内部，阴影只露在边缘外，
/// 不透过透明按键在内部形成灰底。
class _QPressShadowPainter extends CustomPainter {
  const _QPressShadowPainter(this.glow);
  final double glow;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(
      rect,
      const Radius.circular(QTokens.rowRadius),
    );
    canvas.saveLayer(rect.inflate(48), Paint());
    // 阴影与行同心、不向下偏移：我的页等行嵌在白卡内，
    // 下偏会让阴影堆在卡内底部留白里，与卡片自身底影叠成
    // 一条过重的底影；同心时四边均匀只露一圈。
    canvas.drawRRect(
      rrect.inflate(-2),
      Paint()
        ..color = const Color(0xFF444444).withValues(alpha: 0.16 * glow)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, 16 * glow),
    );
    canvas.drawRRect(rrect, Paint()..blendMode = BlendMode.clear);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_QPressShadowPainter old) => old.glow != glow;
}

class QTokens {
  const QTokens._(
    this.dark, {
    this.primaryOverride,
    this.primaryTextOverride,
    this.pageOverride,
    this.cardOverride,
    this.textOverride,
    this.mutedOverride,
  });
  final bool dark;

  /// 局部跟色覆盖（播放页流光开时按封面色注入），空则走主题色。
  final Color? primaryOverride;
  final Color? primaryTextOverride;
  final Color? pageOverride;
  final Color? cardOverride;
  final Color? textOverride;
  final Color? mutedOverride;

  QTokens tinted({
    Color? primary,
    Color? primaryText,
    Color? page,
    Color? card,
    Color? text,
    Color? muted,
  }) => QTokens._(
    dark,
    primaryOverride: primary,
    primaryTextOverride: primaryText,
    pageOverride: page,
    cardOverride: card,
    textOverride: text,
    mutedOverride: muted,
  );
  factory QTokens.forBrightness(bool dark) => QTokens._(dark);
  static QTokens of(BuildContext context) => QTokens._(
    prism.Theme.of(context).colorScheme.brightness == Brightness.dark,
  );

  /// 高亮色（外观色点可选，默认蓝）。全界面只跟随这一个颜色，
  /// 值由 SettingsService 持久化，切换后整树重建即时生效。
  static Color get accent => SettingsService.accentColorNotifier.value;

  /// 深色模式高亮：同色相提亮，保证深底对比。
  static Color get accentDark {
    final hsl = HSLColor.fromColor(accent);
    return hsl.withLightness((hsl.lightness + 0.14).clamp(0.0, 0.82)).toColor();
  }

  /// 外观色点候选（mock 六色）。
  static const accentChoices = <Color>[
    Color(0xFF1687FF),
    Color(0xFF12A150),
    Color(0xFFF06423),
    Color(0xFF7C4DFF),
    Color(0xFFE84393),
    Color(0xFF0097A7),
  ];

  Color get primary => primaryOverride ?? (dark ? accentDark : accent);
  Color get primaryText => primaryTextOverride ?? Colors.white;
  Color get page =>
      pageOverride ??
      (dark ? const Color(0xFF101114) : const Color(0xFFF5F6F8));
  Color get card =>
      cardOverride ?? (dark ? const Color(0xFF1C1E22) : Colors.white);
  Color get text =>
      textOverride ??
      (dark ? const Color(0xFFF2F3F5) : const Color(0xFF15181C));
  Color get muted =>
      mutedOverride ??
      (dark ? const Color(0xFF9AA3AD) : const Color(0xFF7B8490));
  Color get section => muted;

  /// 高亮色 12% / 6% 混入表面（mock --accent-soft / --accent-softer）。
  Color get accentSoft =>
      Color.alphaBlend(primary.withValues(alpha: dark ? 0.22 : 0.12), card);
  Color get accentSofter =>
      Color.alphaBlend(primary.withValues(alpha: dark ? 0.14 : 0.06), card);
  Color get selected => accentSoft;
  Color get selectedText => primary;
  Color get iconTile => accentSoft;
  Color get badgeBg => accentSoft;
  Color get badgeText => primary;

  /// 中性徽章（mock .b-gray）：浅中性底 + 深灰字，如组头首数。
  Color get neutralBadgeBg =>
      dark ? const Color(0xFF2A2E34) : const Color(0xFFEDF1F4);
  Color get neutralBadgeText =>
      dark ? const Color(0xFF9AA3AD) : const Color(0xFF6D7D8B);

  /// 大卡细边框（mock .release border #e8ebee）。
  Color get cardBorder =>
      dark ? Colors.white.withValues(alpha: 0.08) : const Color(0xFFE8EBEE);

  /// 底部操作条：白卡面 + 细描边，与当前风格一致，不用黑底。
  Color get mini => card;
  Color get miniText => text;
  Color get miniBorder => divider;
  Color get miniMuted =>
      dark ? const Color(0xFF5B6672) : const Color(0xFF9AA3AD);
  Color get divider => text.withValues(alpha: dark ? 0.08 : 0.06);
  Color get danger => const Color(0xFFD93A2B);

  static const pagePadding = 16.0;
  static const cardRadius = 30.0;
  static const rowRadius = 22.0;
  static const coverRadius = 19.0;

  static const heroRadius = 34.0;
  static const statRadius = 24.0;
  static const albumRadius = 38.0;

  /// 一体底栏（Poweramp 式 A）：播放行与选项卡共用一张卡，
  /// 播放行与选项卡之间的胶囊分割条本身就是歌曲进度条。
  /// 高度常量单源，列表留白/索引下界/定位落点的遮挡量都由
  /// 这里推导，改高度只改这一处。
  static const dockRadius = 26.0;
  static const dockBottomMargin = 12.0;

  /// 一体卡左右边距：底栏定位与播放页展开/收回终态矩形共用，
  /// 收回落位边缘与底栏严丝合缝，不两处各写一份。
  static const dockHorizontalMargin = 12.0;

  /// 胶囊进度分割带总高（线粗 4，上下留白），在播放行底部。
  static const dockDividerHeight = 9.0;

  /// 播放行高：上下内边距 14/8 + 封面/按钮 46 + 胶囊进度带 9。
  static const dockPlayHeight = 77.0;

  /// 选项卡行高：图标加文字，选中滑动指示器在行内。
  static const dockTabHeight = 60.0;

  /// 一体卡总高（不含底边距）：播放行常驻，无播放时同高，
  /// 只换占位封面与未播放文案，底栏高度不跳变。
  static const dockCardHeightPlaying = dockPlayHeight + dockTabHeight;
  static const dockCardHeightIdle = dockCardHeightPlaying;

  /// 页面标题与曲库标题一致：26 号 w900。
  TextStyle get pageTitle =>
      TextStyle(fontSize: 26, fontWeight: FontWeight.w900, color: text);
  TextStyle get sectionLabel =>
      TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: section);
  TextStyle get rowTitle =>
      TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: text);
  TextStyle get rowSub => TextStyle(fontSize: 12, color: muted, height: 1.35);
  TextStyle get body => TextStyle(fontSize: 14, color: text, height: 1.5);
  TextStyle get caption => TextStyle(fontSize: 12, color: muted);

  /// 中间层标题三档（全应用统一，不许页面自写字号）：
  /// 大=卡片/组名/空状态标题 17，中=弹层标题 16，小=行内强调标题 15。
  TextStyle get titleLg =>
      TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: text);
  TextStyle get titleMd =>
      TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: text);
  TextStyle get titleSm =>
      TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: text);
  TextStyle get dialogTitle =>
      TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: text);
  TextStyle get statNumber =>
      TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: text);

  static const menuRadius = 22.0;
  static const menuItemRadius = 16.0;
  static const sheetRadius = 30.0;
  static const dialogRadius = 30.0;
  static const progressHeight = 8.0;
}

/// mock 弹性曲线 cubic-bezier(.2,1.35,.28,1) 的 Flutter 等价。
const qSpring = Cubic(0.2, 1.35, 0.28, 1);

/// 页面壳：mock 页面底色 + 16 边距；子页带返回与标题。
/// 右侧整页堆叠滑入路由（参考 RuleSearch）：新页从右侧
/// 整页滑入盖住旧页，旧页同步左移约三成并变暗，形成堆叠
/// 层次；返回时反向滑出。不走默认 Zoom 直接弹出。
class QSlidePageRoute<T> extends PageRouteBuilder<T> {
  QSlidePageRoute({required WidgetBuilder builder, super.settings})
    : super(
        pageBuilder: (context, animation, secondaryAnimation) =>
            builder(context),
        transitionDuration: const Duration(milliseconds: 340),
        reverseTransitionDuration: const Duration(milliseconds: 300),
        transitionsBuilder: (context, animation, secondaryAnimation, child) =>
            _QSlideTransition(
              animation: animation,
              secondaryAnimation: secondaryAnimation,
              child: child,
            ),
      );
}

/// 滑入过渡：CurvedAnimation 由本组件持有并释放，
/// 不在每次构建时新建泄漏。
class _QSlideTransition extends StatefulWidget {
  const _QSlideTransition({
    required this.animation,
    required this.secondaryAnimation,
    required this.child,
  });
  final Animation<double> animation;
  final Animation<double> secondaryAnimation;
  final Widget child;

  @override
  State<_QSlideTransition> createState() => _QSlideTransitionState();
}

class _QSlideTransitionState extends State<_QSlideTransition> {
  late CurvedAnimation _enter;
  late CurvedAnimation _stack;

  CurvedAnimation _make(Animation<double> parent) => CurvedAnimation(
    parent: parent,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );

  @override
  void initState() {
    super.initState();
    _enter = _make(widget.animation);
    _stack = _make(widget.secondaryAnimation);
  }

  @override
  void didUpdateWidget(_QSlideTransition old) {
    super.didUpdateWidget(old);
    if (old.animation != widget.animation) {
      _enter.dispose();
      _enter = _make(widget.animation);
    }
    if (old.secondaryAnimation != widget.secondaryAnimation) {
      _stack.dispose();
      _stack = _make(widget.secondaryAnimation);
    }
  }

  @override
  void dispose() {
    _enter.dispose();
    _stack.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([_enter, _stack]),
      builder: (context, child) {
        final dx = (1 - _enter.value) - 0.28 * _stack.value;
        return FractionalTranslation(
          translation: Offset(dx, 0),
          child: Stack(
            fit: StackFit.expand,
            clipBehavior: Clip.none,
            children: [
              child!,
              if (_stack.value > 0)
                ColoredBox(
                  color: Colors.black.withValues(alpha: 0.18 * _stack.value),
                ),
              if (_enter.value > 0 && _enter.value < 1)
                Positioned(
                  left: -24,
                  top: 0,
                  bottom: 0,
                  width: 24,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: [
                          Colors.transparent,
                          Colors.black.withValues(alpha: 0.22 * _enter.value),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
      child: widget.child,
    );
  }
}

class QPage extends StatelessWidget {
  const QPage({
    super.key,
    required this.child,
    this.title,
    this.actions = const [],
    this.bottom,
  });
  final Widget child;
  final String? title;
  final List<Widget> actions;
  final Widget? bottom;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return Scaffold(
      backgroundColor: t.page,
      bottomNavigationBar: bottom,
      body: SafeArea(
        bottom: bottom == null,
        child: Column(
          children: [
            if (title != null)
              Padding(
                // 与曲库标题行一致：左 20、上 20、右 12、下 12、行高 44；
                // 返回按钮与标题同一行，不额外占一行。
                padding: const EdgeInsets.fromLTRB(20, 20, 12, 12),
                child: SizedBox(
                  height: 44,
                  child: Row(
                    children: [
                      if (Navigator.canPop(context)) ...[
                        QBackButton(
                          size: 44,
                          onTap: () => Navigator.pop(context),
                        ),
                        const SizedBox(width: 12),
                      ],
                      Expanded(
                        child: Text(
                          title!,
                          style: t.pageTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      ...actions,
                    ],
                  ),
                ),
              ),
            Expanded(child: child),
          ],
        ),
      ),
    );
  }
}

/// 全应用统一返回键：圆形高斯模糊底 + MingCute Filled 左箭头，
/// 箭头约圆径一半、视觉居中微偏左补偿，所有二级页共用。
class QBackButton extends StatelessWidget {
  const QBackButton({super.key, required this.onTap, this.size = 42});
  final VoidCallback onTap;
  final double size;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return prism.ElasticPress(
      maxPull: 0,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: ClipOval(
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
            child: Container(
              width: size,
              height: size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: t.card.withValues(alpha: 0.55),
                border: Border.all(color: t.divider),
              ),
              child: Transform.translate(
                offset: const Offset(-1, 0),
                child: Icon(QIcons.arrowBack, size: size / 2, color: t.text),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 一级页顶栏：左上角只显示页面名（曲库/整理/我的），
/// 不显示程序名；右侧只放有实际功能的按钮。
class QPageTitle extends StatelessWidget {
  const QPageTitle(this.title, {super.key, this.trailing});
  final String title;
  final Widget? trailing;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: SizedBox(
        height: 44,
        child: Row(
          children: [
            Flexible(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: t.pageTitle,
              ),
            ),
            const SizedBox(width: 12),
            const Spacer(),
            if (trailing != null) trailing!,
          ],
        ),
      ),
    );
  }
}

/// mock 搜索胶囊：白底全圆，聚焦时高亮色柔光圈 + 轻微放大。
class QSearch extends StatefulWidget {
  const QSearch({
    super.key,
    required this.hint,
    this.onChanged,
    this.controller,
    this.focusNode,
    this.dense = false,
  });
  final String hint;
  final ValueChanged<String>? onChanged;
  final TextEditingController? controller;

  /// 外部焦点（搜索升起动画后由页面请求焦点，与曲库同款）。
  final FocusNode? focusNode;

  /// 紧凑档：重复页顶部控件收窄高度用。
  final bool dense;
  @override
  State<QSearch> createState() => _QSearchState();
}

class _QSearchState extends State<QSearch> {
  late FocusNode _focus;
  bool _ownFocus = false;
  bool _focused = false;

  void _onFocusChanged() {
    if (mounted) setState(() => _focused = _focus.hasFocus);
  }

  @override
  void initState() {
    super.initState();
    _ownFocus = widget.focusNode == null;
    _focus = widget.focusNode ?? FocusNode();
    _focus.addListener(_onFocusChanged);
    _focused = _focus.hasFocus;
  }

  @override
  void didUpdateWidget(QSearch old) {
    super.didUpdateWidget(old);
    if (old.focusNode == widget.focusNode) return;
    // 换绑：摘旧监听（自有节点释放），绑新节点，
    // 外部节点释放后不再回调本组件。
    _focus.removeListener(_onFocusChanged);
    if (_ownFocus) _focus.dispose();
    _ownFocus = widget.focusNode == null;
    _focus = widget.focusNode ?? FocusNode();
    _focus.addListener(_onFocusChanged);
    _focused = _focus.hasFocus;
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocusChanged);
    if (_ownFocus) _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return AnimatedScale(
      scale: _focused ? 1.015 : 1,
      duration: const Duration(milliseconds: 400),
      curve: qSpring,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 300),
        decoration: BoxDecoration(
          color: t.card,
          borderRadius: BorderRadius.circular(999),
          boxShadow: [
            if (_focused)
              BoxShadow(color: t.accentSoft, blurRadius: 0, spreadRadius: 4),
            BoxShadow(
              color: Colors.black.withValues(alpha: t.dark ? 0.25 : 0.045),
              blurRadius: 24,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: TextField(
          controller: widget.controller,
          focusNode: _focus,
          onChanged: widget.onChanged,
          style: TextStyle(fontSize: 14, color: t.text),
          decoration: InputDecoration(
            isDense: widget.dense,
            hintText: widget.hint,
            hintStyle: TextStyle(fontSize: 14, color: t.muted),
            prefixIcon: Padding(
              padding: EdgeInsets.only(left: widget.dense ? 15 : 17, right: 10),
              child: Icon(
                QIcons.search,
                size: widget.dense ? 18 : 20,
                color: t.muted,
              ),
            ),
            prefixIconConstraints: const BoxConstraints(
              minWidth: 0,
              minHeight: 0,
            ),
            border: InputBorder.none,
            contentPadding: EdgeInsets.symmetric(
              vertical: widget.dense ? 9 : 14,
            ),
          ),
        ),
      ),
    );
  }
}

/// 分组卡片：prism Card，30 圆角，9 内边距（mock .card）。
class QCard extends StatelessWidget {
  const QCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(11),
    this.onTap,
    this.fill,
  });
  final Widget child;
  final EdgeInsets padding;
  final VoidCallback? onTap;
  final Color? fill;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(QTokens.cardRadius),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: t.dark ? 0.25 : 0.045),
            blurRadius: 28,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: prism.Card(
        radius: QTokens.cardRadius,
        padding: padding,
        fill: fill ?? t.card,
        onPressed: onTap,
        child: child,
      ),
    );
  }
}

class QSection extends StatelessWidget {
  const QSection(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(8, 6, 8, 9),
    child: Text(text, style: QTokens.of(context).sectionLabel),
  );
}

/// 搜索命中高亮文本：命中段高亮色加粗，与曲库
/// 搜索同一口径（SearchService.highlightRanges，
/// 含拼音首字母命中）。
class QHighlightText extends StatelessWidget {
  const QHighlightText(
    this.text, {
    super.key,
    required this.query,
    required this.style,
    this.maxLines = 1,
  });
  final String text;
  final String query;
  final TextStyle style;
  final int maxLines;

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final ranges = SearchService.highlightRanges(text, query);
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
}

/// 列表行：mock .row，padding 11/10，gap 13，圆角 22；
/// 选中浅高亮底 + 高亮标题，按压走 QPress 膨大。
class QRow extends StatelessWidget {
  const QRow({
    super.key,
    this.leading,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.onLongPress,
    this.selected = false,
    this.titleColor,
    this.pressable = false,
    this.highlightQuery = '',
  });
  final Widget? leading;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;

  /// 长按回调（设置页晦涩选项长按看用途说明）。
  final VoidCallback? onLongPress;
  final bool selected;
  final Color? titleColor;

  /// 整行无 onTap、靠行尾开关/下拉/分段操作的选项行：
  /// 也走 QPress 膨大，点按手感与可点行一致。
  final bool pressable;

  /// 搜索命中高亮词：标题与副标题里命中段高亮
  /// （与曲库搜索同一高亮口径），空则不高亮。
  final String highlightQuery;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final row = AnimatedContainer(
      // 新选中行淡入，旧行立即清除，避免两行同时留底色。
      duration: Duration(milliseconds: selected ? 180 : 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
      decoration: BoxDecoration(
        color: selected ? t.accentSofter : Colors.transparent,
        borderRadius: BorderRadius.circular(QTokens.rowRadius),
      ),
      child: Row(
        children: [
          if (leading != null) ...[leading!, const SizedBox(width: 14)],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                QHighlightText(
                  title,
                  query: highlightQuery,
                  style: t.rowTitle.copyWith(
                    color: titleColor ?? (selected ? t.primary : t.text),
                  ),
                ),
                if (subtitle != null && subtitle!.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  QHighlightText(
                    subtitle!,
                    query: highlightQuery,
                    style: t.rowSub,
                    maxLines: 2,
                  ),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 8), trailing!],
        ],
      ),
    );
    if (onTap == null && onLongPress == null && !pressable) return row;
    return QPress(
      child: onTap == null && onLongPress == null
          ? row
          : GestureDetector(
              onTap: onTap,
              onLongPress: onLongPress,
              behavior: HitTestBehavior.opaque,
              child: row,
            ),
    );
  }
}

/// 图标块形状（mock .ico 四式）；封面不走这里，封面只用大圆角方形。
enum QTileShape { circle, leaf, arch, squircle }

class QIconTile extends StatelessWidget {
  const QIconTile(
    this.icon, {
    super.key,
    this.size = 46,
    this.shape = QTileShape.squircle,
  });
  final IconData icon;
  final double size;
  final QTileShape shape;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final radius = switch (shape) {
      QTileShape.circle => BorderRadius.circular(size / 2),
      QTileShape.leaf => BorderRadius.only(
        topLeft: Radius.circular(size * 0.48),
        topRight: Radius.circular(size * 0.2),
        bottomRight: Radius.circular(size * 0.48),
        bottomLeft: Radius.circular(size * 0.2),
      ),
      QTileShape.arch => BorderRadius.only(
        topLeft: Radius.circular(size / 2),
        topRight: Radius.circular(size / 2),
        bottomLeft: Radius.circular(size * 0.26),
        bottomRight: Radius.circular(size * 0.26),
      ),
      QTileShape.squircle => BorderRadius.circular(size * 0.35),
    };
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: t.iconTile, borderRadius: radius),
      child: Icon(icon, size: 22, color: t.primary),
    );
  }
}

/// 封面：只用大圆角方形 squircle（列表/底栏播放行/全屏统一）；
/// 无封面占位 A 浅灰底深灰音符。
class QCover extends StatelessWidget {
  const QCover({
    super.key,
    this.seed = 0,
    this.size = 54,
    this.bytes,
    this.radius,
  });
  final int seed;
  final double size;
  final Uint8List? bytes;

  /// 圆角半径；不传按尺寸比例（列表/底栏播放行），大封面传小圆角固定值。
  final double? radius;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final effectiveSize = size.isFinite ? size.clamp(0.0, 1024.0) : 0.0;
    final r = (radius ?? effectiveSize * 0.35).clamp(0.0, 512.0);
    if (bytes != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(r),
        child: Image.memory(
          bytes!,
          width: effectiveSize,
          height: effectiveSize,
          // 按显示尺寸解码：原图全尺寸解码在列表滚动/切页时堵帧耗内存。
          cacheWidth: (effectiveSize * MediaQuery.devicePixelRatioOf(context))
              .round()
              .clamp(1, 2048),
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) =>
              QCover(seed: seed, size: effectiveSize, radius: radius),
        ),
      );
    }
    // 无封面占位 A：浅灰底 + 深灰实心音符（小尺寸与大图统一，
    // 2026-12-27 定版；深色模式走中性徽章色对自动适配）。
    return ClipRRect(
      borderRadius: BorderRadius.circular(r),
      child: Container(
        width: effectiveSize,
        height: effectiveSize,
        color: t.neutralBadgeBg,
        child: Center(
          child: Icon(
            QIcons.music,
            color: t.neutralBadgeText,
            size: effectiveSize * 0.42,
          ),
        ),
      ),
    );
  }
}

/// 封面回填分帧器：封面异步读到后不立刻各自 setState，
/// 统一排队、每帧最多揭示 4 个。原先整列封面同帧读完
/// 时逐个 setState 加图片解码挤在一帧，形成回填风暴
/// 掉帧；分帧后揭示摊到后续几帧，肉眼仍是陆续出图。
class CoverRevealBatcher {
  CoverRevealBatcher._();
  static final _queue = <VoidCallback>[];
  static bool _scheduled = false;
  static const perFrame = 4;

  /// 待揭示数量（测试观测）。
  static int get pendingCount => _queue.length;

  static void schedule(VoidCallback reveal) {
    _queue.add(reveal);
    if (_scheduled) return;
    _scheduled = true;
    SchedulerBinding.instance.addPostFrameCallback(_flush);
    SchedulerBinding.instance.scheduleFrame();
  }

  static void _flush(Duration _) {
    _scheduled = false;
    var done = 0;
    while (_queue.isNotEmpty && done < perFrame) {
      _queue.removeAt(0)();
      done++;
    }
    if (_queue.isNotEmpty) {
      _scheduled = true;
      SchedulerBinding.instance.addPostFrameCallback(_flush);
      SchedulerBinding.instance.scheduleFrame();
    }
  }
}

/// 带真实封面的封面组件：异步读取内嵌图，无图回退占位。
class QSongCover extends StatefulWidget {
  const QSongCover({
    super.key,
    required this.song,
    this.size = 54,
    this.radius,
  });
  final SongFile song;
  final double size;
  final double? radius;
  @override
  State<QSongCover> createState() => _QSongCoverState();
}

class _QSongCoverState extends State<QSongCover> {
  Uint8List? _bytes;
  bool _resolved = false;
  int _generation = 0;

  // 只按显示尺寸请求：列表行 52dp 只读 ~156px 图，不再全库读 512px。
  int get _maxSize => (widget.size * 3).ceil().clamp(128, 512);

  void _resolve() {
    final generation = ++_generation;
    // 在线歌封面走 artworkUrl 下载缓存，口径同本地：
    // 同步命中首帧出图，未下载先透明占位不闪灰音符。
    if (widget.song.isOnline) {
      final (hit, bytes) = OnlineService.peekCoverSync(widget.song.artworkUrl);
      if (hit) {
        _bytes = bytes;
        _resolved = true;
        return;
      }
      _bytes = null;
      _resolved = false;
      OnlineService.coverBytes(widget.song.artworkUrl)
          .then((bytes) {
            CoverRevealBatcher.schedule(() {
              if (!mounted || generation != _generation) return;
              setState(() {
                _bytes = bytes;
                _resolved = true;
              });
            });
          })
          .catchError((_) {
            CoverRevealBatcher.schedule(() {
              if (mounted && generation == _generation) {
                setState(() => _resolved = true);
              }
            });
          });
      return;
    }
    // 内存同步命中优先：已回填时首帧就是真图（或确认无封面
    // 直接占位）；磁盘命中走异步 load，构建期不读盘。
    final (hit, bytes) = CoverArtService.peekSync(
      widget.song.path,
      widget.song.sizeBytes,
      maxSize: _maxSize,
      mtime: widget.song.dateModified,
    );
    if (hit) {
      _bytes = bytes;
      _resolved = true;
      return;
    }
    _bytes = null;
    _resolved = false;
    final path = widget.song.path;
    CoverArtService.load(
      widget.song.id,
      path,
      widget.song.sizeBytes,
      maxSize: _maxSize,
      mtime: widget.song.dateModified,
    ).then((bytes) {
      CoverRevealBatcher.schedule(() {
        if (!mounted || generation != _generation) return;
        setState(() {
          _bytes = bytes;
          _resolved = true;
        });
      });
    });
  }

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(QSongCover old) {
    super.didUpdateWidget(old);
    // 全字段比对：同路径换封面地址/修改时间/大小也重取。
    if (old.song.path != widget.song.path ||
        old.song.id != widget.song.id ||
        old.song.sizeBytes != widget.song.sizeBytes ||
        old.song.dateModified != widget.song.dateModified ||
        old.song.artworkUrl != widget.song.artworkUrl ||
        old.song.isOnline != widget.song.isOnline ||
        old.size != widget.size) {
      _resolve();
    }
  }

  @override
  Widget build(BuildContext context) {
    // 未确认有无封面前不显示占位底图（透明占位保布局），
    // 避免先闪灰音符再换真图；确认无封面才显示占位 A。
    if (!_resolved) {
      return SizedBox(width: widget.size, height: widget.size);
    }
    return QCover(
      seed: widget.song.path.hashCode,
      size: widget.size,
      bytes: _bytes,
      radius: widget.radius,
    );
  }
}

/// 在线封面图（歌单/歌手/歌曲共用）：artworkUrl 下载
/// 缓存，未下载先透明占位不闪；下载失败显示占位，
/// 过重试间隔下次显示自动重试（见 OnlineService）。
class QArtworkCover extends StatefulWidget {
  const QArtworkCover({
    super.key,
    required this.artworkUrl,
    this.size = 54,
    this.radius,
  });
  final String? artworkUrl;
  final double size;
  final double? radius;
  @override
  State<QArtworkCover> createState() => _QArtworkCoverState();
}

class _QArtworkCoverState extends State<QArtworkCover> {
  Uint8List? _bytes;
  bool _resolved = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(QArtworkCover old) {
    super.didUpdateWidget(old);
    if (old.artworkUrl != widget.artworkUrl || old.size != widget.size) {
      _resolve();
    }
  }

  void _resolve() {
    final generation = ++_generation;
    final (hit, bytes) = OnlineService.peekCoverSync(widget.artworkUrl);
    if (hit) {
      _bytes = bytes;
      _resolved = true;
      return;
    }
    _bytes = null;
    _resolved = false;
    OnlineService.coverBytes(widget.artworkUrl)
        .then((bytes) {
          CoverRevealBatcher.schedule(() {
            if (!mounted || generation != _generation) return;
            setState(() {
              _bytes = bytes;
              _resolved = true;
            });
          });
        })
        .catchError((_) {
          CoverRevealBatcher.schedule(() {
            if (mounted && generation == _generation) {
              setState(() => _resolved = true);
            }
          });
        });
  }

  @override
  Widget build(BuildContext context) {
    if (!_resolved) return SizedBox(width: widget.size, height: widget.size);
    return QCover(size: widget.size, bytes: _bytes, radius: widget.radius);
  }
}

class QBadge extends StatelessWidget {
  const QBadge(this.text, {super.key, this.bg, this.fg, this.icon});
  final String text;
  final IconData? icon;

  /// 覆盖底色/字色（如扫描结果页需确认组黄色标注）；为空走高亮色。
  final Color? bg;
  final Color? fg;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: bg ?? t.badgeBg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: fg ?? t.badgeText),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w800,
                color: fg ?? t.badgeText,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class QChevron extends StatelessWidget {
  const QChevron({super.key});
  @override
  Widget build(BuildContext context) => Icon(
    QIcons.chevronRight,
    size: 18,
    color: QTokens.of(context).muted.withValues(alpha: 0.7),
  );
}

/// 拖拽排序代理（播放队列/音源优先级共用同款参数）：
/// 固定缩放 1.02 与阴影，不逐帧动画 elevation/缩放。
Widget qReorderProxyDecorator(
  BuildContext context,
  Widget child,
  int index,
  Animation<double> animation,
) {
  final t = QTokens.of(context);
  return Transform.scale(
    scale: 1.02,
    child: Material(
      color: t.card,
      elevation: 8,
      shadowColor: Colors.black.withValues(alpha: t.dark ? 0.4 : 0.18),
      borderRadius: BorderRadius.circular(QTokens.rowRadius),
      child: child,
    ),
  );
}

/// 拖拽排序手柄（播放队列/音源优先级共用同款）：
/// 长按手柄拖动排序，手柄区 40 宽与行同高。
class QDragHandle extends StatelessWidget {
  const QDragHandle({super.key, required this.index, required this.height});
  final int index;
  final double height;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return ReorderableDelayedDragStartListener(
      index: index,
      child: Semantics(
        label: '长按拖动排序',
        child: SizedBox(
          width: 40,
          height: height,
          child: Icon(QIcons.dragHandle, size: 20, color: t.muted),
        ),
      ),
    );
  }
}

class QSwitch extends StatelessWidget {
  const QSwitch({super.key, required this.value, required this.onChanged});
  final bool value;
  final ValueChanged<bool>? onChanged;
  @override
  Widget build(BuildContext context) =>
      prism.Switch(value: value, onChanged: onChanged);
}

class QCheckbox extends StatelessWidget {
  const QCheckbox({
    super.key,
    required this.checked,
    required this.onTap,
    this.color,
  });
  final bool checked;
  final VoidCallback onTap;

  /// 标注色：给定则画同色圆圈（未选描边、已选实心），
  /// 如扫描结果页确定组蓝、需确认组黄；为空走 prism 默认。
  final Color? color;
  @override
  Widget build(BuildContext context) {
    final c = color;
    if (c == null) {
      return prism.Checkbox(
        value: checked,
        isCircle: true,
        onChanged: (_) => onTap(),
      );
    }
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        width: 27,
        height: 27,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: checked ? c : QTokens.of(context).card,
          border: Border.all(color: c, width: 2.5),
        ),
        child: checked
            ? const Icon(QIcons.check, size: 14, color: Colors.white)
            : null,
      ),
    );
  }
}

/// 圆形白底图标钮（mock .roundbtn）；plain 时无底。
/// bg 可覆盖圆底色（如重复行试听钮浅高亮底），为空走卡面色。
class QIconButton extends StatelessWidget {
  const QIconButton({
    super.key,
    required this.icon,
    required this.onTap,
    this.tooltip,
    this.color,
    this.bg,
    this.plain = false,
  });
  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final Color? color;
  final Color? bg;
  final bool plain;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final btn = prism.ElasticPress(
      maxPull: 0,
      enabled: onTap != null,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          width: 42,
          height: 42,
          decoration: plain
              ? null
              : BoxDecoration(
                  color: bg ?? t.card,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(
                        alpha: t.dark ? 0.25 : 0.07,
                      ),
                      blurRadius: 22,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
          child: Icon(
            icon,
            size: 20,
            color: (color ?? t.text).withValues(
              alpha: onTap == null ? 0.35 : 1,
            ),
          ),
        ),
      ),
    );
    return tooltip == null ? btn : Tooltip(message: tooltip!, child: btn);
  }
}

/// 胶囊按钮：主=高亮色白字，次=浅高亮底高亮字（mock .actions）。
class QButton extends StatelessWidget {
  const QButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.iconSize = 18,
    this.expand = false,
    this.secondary = false,
    this.danger = false,
    this.bgOverride,
    this.fgOverride,
    this.compact = false,
    this.iconPopActive,
  });
  final String label;
  final VoidCallback? onTap;
  final IconData? icon;

  /// 图标尺寸，默认与同类按钮一致；主按钮可放大一号。
  final double iconSize;

  /// 撑满父级宽度，图标与文字作为整体居中。
  final bool expand;
  final bool secondary;
  final bool danger;

  /// 仪表盘皮肤（夜空/黑胶）按钮配色覆盖。
  final Color? bgOverride;
  final Color? fgOverride;

  /// 行尾小胶囊档（设置行「设置/查看/清除」）。
  final bool compact;

  /// 非 null 时图标随该状态翻转膨大/轻缩（收藏心形）。
  final bool? iconPopActive;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final bg =
        bgOverride ??
        (danger
            ? t.danger
            : secondary
            ? t.accentSoft
            : t.primary);
    final fg = fgOverride ?? (secondary && !danger ? t.primary : Colors.white);
    return prism.ElasticPress(
      maxPull: 0,
      enabled: onTap != null,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 14 : 16,
            vertical: compact ? 8 : 15,
          ),
          decoration: BoxDecoration(
            color: onTap == null ? bg.withValues(alpha: 0.45) : bg,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (icon != null) ...[
                iconPopActive == null
                    ? Icon(icon, size: iconSize, color: fg)
                    : QPopOnChange(
                        active: iconPopActive!,
                        child: Icon(icon, size: iconSize, color: fg),
                      ),
                SizedBox(width: iconSize > 18 ? 9 : 7),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: compact ? 12 : null,
                    fontWeight: FontWeight.w800,
                    color: fg,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 胶囊标签：选中浅高亮底 + 高亮字，未选中页面灰底（mock .modes）。
class QChip extends StatelessWidget {
  const QChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.enabled = true,
    this.icon,
  });
  final String label;
  final IconData? icon;
  final bool selected;
  final VoidCallback onTap;
  final bool enabled;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: prism.ElasticPress(
        maxPull: 0,
        enabled: enabled,
        child: GestureDetector(
          onTap: enabled ? onTap : null,
          behavior: HitTestBehavior.opaque,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 300),
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
            decoration: BoxDecoration(
              color: selected ? t.accentSoft : t.page,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 16, color: selected ? t.primary : t.text),
                  const SizedBox(width: 5),
                ],
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                      color: selected ? t.primary : t.text,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class QSegmented<T> extends StatelessWidget {
  const QSegmented({
    super.key,
    required this.segments,
    required this.value,
    required this.onChanged,
  });
  final List<(T, String)> segments;
  final T value;
  final ValueChanged<T> onChanged;
  @override
  Widget build(BuildContext context) {
    if (segments.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        final wanted = segments.length * 56.0;
        final width = constraints.maxWidth.isFinite
            ? wanted.clamp(0.0, constraints.maxWidth)
            : wanted;
        return SizedBox(
          width: width,
          child: prism.SegmentedControl<T>(
            segments: segments,
            value: value,
            onChanged: onChanged,
          ),
        );
      },
    );
  }
}

class QEmpty extends StatelessWidget {
  const QEmpty(
    this.text, {
    super.key,
    this.icon,
    this.title,
    this.actionLabel,
    this.onAction,
    this.compact = false,
    this.height,
  });
  final String text;
  final IconData? icon;

  /// 大标题（重复页无重复等整页空状态）；为空只显示说明文案。
  final String? title;
  final String? actionLabel;
  final VoidCallback? onAction;

  /// 轻提示变体：卡片内空状态，图标与文字一行居中对齐。
  final bool compact;

  /// compact 时的最小高度（回收站等卡片加高用）；默认 88。
  final double? height;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    if (compact) {
      return SizedBox(
        width: double.infinity,
        height: height ?? 88,
        child: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 20, color: t.neutralBadgeText),
                const SizedBox(width: 8),
              ],
              Flexible(
                child: Text(
                  text,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 14, height: 1.35, color: t.muted),
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            // 空状态各自图标，灰色简单风（与无封面 A 同色对）。
            Container(
              width: title == null ? 64 : 72,
              height: title == null ? 64 : 72,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: t.neutralBadgeBg,
                borderRadius: BorderRadius.circular(
                  (title == null ? 64 : 72) * 0.35,
                ),
              ),
              child: Icon(
                icon ?? QIcons.music,
                color: t.neutralBadgeText,
                size: (title == null ? 64 : 72) * 0.42,
              ),
            ),
            const SizedBox(height: 16),
            if (title != null) ...[
              Text(title!, textAlign: TextAlign.center, style: t.titleLg),
              const SizedBox(height: 8),
            ],
            Text(
              text,
              textAlign: TextAlign.center,
              style: TextStyle(color: t.muted, height: 1.5),
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 18),
              QButton(label: actionLabel!, onTap: onAction),
            ],
          ],
        ),
      ),
    );
  }
}

/// 统一加载：整页/区块转圈一律此组件，按钮内小转圈用 small。
class QLoading extends StatelessWidget {
  const QLoading({super.key, this.text, this.small = false, this.color});
  final String? text;
  final bool small;
  final Color? color;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final spinner = SizedBox(
      width: small ? 18 : 32,
      height: small ? 18 : 32,
      child: CircularProgressIndicator(
        strokeWidth: small ? 2 : 3,
        color: color ?? t.primary,
      ),
    );
    if (text == null) return Center(child: spinner);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          spinner,
          const SizedBox(height: 14),
          Text(text!, style: TextStyle(color: t.muted)),
        ],
      ),
    );
  }
}

/// 统一进度条：高 8、圆角裁剪、高亮色（扫描/下载/试听共用）。
class QProgress extends StatelessWidget {
  const QProgress({super.key, required this.value, this.color});
  final double? value;
  final Color? color;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: LinearProgressIndicator(
        value: value == null || !value!.isFinite
            ? null
            : value!.clamp(0.0, 1.0),
        minHeight: QTokens.progressHeight,
        color: color ?? t.primary,
        backgroundColor: t.accentSofter,
      ),
    );
  }
}

/// 正在播放均衡器三柱（mock .eq）。
class QEqBars extends StatefulWidget {
  const QEqBars({super.key});
  @override
  State<QEqBars> createState() => _QEqBarsState();
}

class _QEqBarsState extends State<QEqBars> with SingleTickerProviderStateMixin {
  late final _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 720),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    const heights = [7.0, 16.0, 10.0];
    return SizedBox(
      height: 18,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < 3; i++) ...[
            if (i > 0) const SizedBox(width: 3),
            AnimatedBuilder(
              animation: _c,
              builder: (context, _) {
                final phase = ((_c.value + i * 0.19) % 1.0);
                final scale =
                    1 - 0.62 * (phase < 0.5 ? phase * 2 : 2 - phase * 2);
                return Container(
                  width: 3,
                  height: heights[i] * scale,
                  decoration: BoxDecoration(
                    color: t.primary,
                    borderRadius: BorderRadius.circular(99),
                  ),
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}

/// 标签栏胶囊运动，底栏直接套用同一套：
/// 行进时加速且不变形、不拉长尾巴；到达后只过冲一次，
/// 像水撞到边界那样前缘停住、横向收窄、纵向膨大，
/// 随后恢复落位，不反复抖动。
class _CapsuleMotion {
  _CapsuleMotion(this.from, this.to);
  final double from;
  final double to;
  double get dir => (to - from).sign;

  Animatable<double> animatable(AnimationController controller) {
    // 标签栏速度，距离越远运动越快：1 格 500ms、
    // 2 格 600ms、3 格 700ms，不按距离等比拉长。
    // 曲线前段加速、末段只过冲一次，惯性只出现在急停时。
    final dist = (to - from).abs();
    controller.duration = Duration(milliseconds: (400 + 100 * dist).round());
    return Tween<double>(
      begin: from,
      end: to,
    ).chain(CurveTween(curve: const Cubic(0.55, 0, 0.25, 1.3)));
  }

  /// 已越过目标的距离（格）：未到达为 0，急停过冲时为正，
  /// 回落到目标后归零。形变只由它驱动，行进中不变形。
  double overshoot(double pos) {
    if (dir > 0) return math.max(0, pos - to);
    if (dir < 0) return math.max(0, to - pos);
    return 0;
  }
}

/// 标签栏胶囊：底栏 QFloatingNav 直接共用这一套运动。
/// 加速行进不变形，急停时一次惯性压缩；撞到左右边界时
/// 前缘钉住边界、两头向中间收并纵向膨大，不穿透轮廓。
/// 曲库顶部、搜索顶部与底栏共用；点按走 ElasticPress 膨大。
class QElasticTabs extends StatefulWidget {
  const QElasticTabs({
    super.key,
    required this.labels,
    required this.index,
    required this.onChanged,
    required this.capsuleColor,
    this.height = 38,
    this.fontSize = 14,
    this.capsuleVerticalInset = 0,
    this.itemBuilder,
  });
  final List<String> labels;
  final int index;
  final ValueChanged<int> onChanged;
  final Color capsuleColor;
  final double height;
  final double fontSize;

  /// 胶囊上下内缩（底栏胶囊不占满选项卡行高时用）。
  final double capsuleVerticalInset;

  /// 自定义每项内容（底栏图标加文字）；空则纯文字标签。
  /// 底栏直接套标签栏同一套胶囊运动，不另做一套。
  final Widget Function(BuildContext context, int index, bool selected)?
  itemBuilder;

  @override
  State<QElasticTabs> createState() => _QElasticTabsState();
}

class _QElasticTabsState extends State<QElasticTabs>
    with SingleTickerProviderStateMixin {
  late final AnimationController _capsule = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 760),
  );
  late Animation<double> _pos = AlwaysStoppedAnimation(widget.index.toDouble());
  late _CapsuleMotion _motion = _CapsuleMotion(
    widget.index.toDouble(),
    widget.index.toDouble(),
  );

  @override
  void didUpdateWidget(QElasticTabs oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index == widget.index) return;
    final target = widget.labels.isEmpty
        ? 0.0
        : widget.index.clamp(0, widget.labels.length - 1).toDouble();
    _motion = _CapsuleMotion(_pos.value, target);
    _pos = _motion.animatable(_capsule).animate(_capsule);
    _capsule.forward(from: 0);
  }

  @override
  void dispose() {
    _capsule.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    if (widget.labels.isEmpty) return SizedBox(height: widget.height);
    final effectiveIndex = widget.index.clamp(0, widget.labels.length - 1);
    return SizedBox(
      height: widget.height,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final itemW = constraints.maxWidth / widget.labels.length;
          return Stack(
            clipBehavior: Clip.none,
            children: [
              AnimatedBuilder(
                animation: _pos,
                builder: (context, _) {
                  final pos = _pos.value;
                  // 行进中保持一格宽，不拉尾巴；只有急停
                  // 过冲后才压缩一次。压缩时前缘钉在目标
                  // 前缘——目标在最左/最右时即钉住边界，
                  // 尾端向中间收，纵向膨大，前缘略压平，
                  // 像水撞到边界；回落即恢复，不再抖动。
                  final overshoot = _motion.overshoot(pos);
                  final shrink = math.min(0.18, overshoot * 2.6);
                  final width = itemW * (1 - shrink);
                  final left = overshoot == 0
                      ? itemW * pos
                      : _motion.dir > 0
                      ? itemW * (_motion.to + 1) - width
                      : itemW * _motion.to;
                  final capsuleH =
                      widget.height - widget.capsuleVerticalInset * 2;
                  final bulge = capsuleH * 0.10 * (shrink / 0.18);
                  final frontRadius = 999 - 985 * (shrink / 0.18);
                  final leftRadius = _motion.dir < 0 ? frontRadius : 999.0;
                  final rightRadius = _motion.dir > 0 ? frontRadius : 999.0;
                  return Positioned(
                    left: left,
                    top: widget.capsuleVerticalInset - bulge,
                    bottom: widget.capsuleVerticalInset - bulge,
                    width: width,
                    child: Container(
                      decoration: BoxDecoration(
                        color: widget.capsuleColor,
                        borderRadius: BorderRadius.horizontal(
                          left: Radius.circular(leftRadius.clamp(10.0, 999.0)),
                          right: Radius.circular(
                            rightRadius.clamp(10.0, 999.0),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
              Row(
                children: [
                  for (var i = 0; i < widget.labels.length; i++)
                    Expanded(
                      child: prism.ElasticPress(
                        maxPull: 0,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => widget.onChanged(i),
                          child: Container(
                            height: widget.height,
                            alignment: Alignment.center,
                            child:
                                widget.itemBuilder?.call(
                                  context,
                                  i,
                                  i == effectiveIndex,
                                ) ??
                                Text(
                                  widget.labels[i],
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: widget.fontSize,
                                    fontWeight: FontWeight.w800,
                                    color: i == effectiveIndex
                                        ? t.primary
                                        : t.muted,
                                  ),
                                ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 标签内容切换动画：新内容按标签顺序方向滑入并淡入
/// （向右切从右侧来、向左切从左侧来），只动新内容，
/// 不保留旧内容，避免双列表共用滚动控制器等问题。
/// 整表动画压在底栏玻璃模糊上：时长 340 收至 240，
/// 内容套 RepaintBoundary 栅格缓存，动画期只做透明与
/// 平移合成、不逐帧重绘整表，底栏模糊负担随之减轻。
class QTabContentTransition extends StatefulWidget {
  const QTabContentTransition({
    super.key,
    required this.switchKey,
    required this.direction,
    required this.child,
  });
  final Object switchKey;

  /// 1 向右切（新内容从右侧滑入），-1 向左切。
  final int direction;
  final Widget child;

  @override
  State<QTabContentTransition> createState() => _QTabContentTransitionState();
}

class _QTabContentTransitionState extends State<QTabContentTransition>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 240),
    value: 1,
  );

  @override
  void didUpdateWidget(QTabContentTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.switchKey != widget.switchKey) {
      _c.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, child) {
        final v = Curves.easeOutCubic.transform(_c.value);
        return Opacity(
          opacity: v,
          child: FractionalTranslation(
            translation: Offset((1 - v) * 0.055 * widget.direction, 0),
            child: child,
          ),
        );
      },
      child: RepaintBoundary(child: widget.child),
    );
  }
}

/// 一体底栏（Poweramp 式 A）：播放行（[header]）与曲库/整理/我的
/// 选项卡共用一张玻璃卡，播放行在上、选项卡在下；播放行底部的
/// 胶囊分割条即歌曲进度条（见 QDockPlayRow）。无播放时播放行
/// 常驻占位。选中态弹性滑动指示器保留，图标 MingCute 实心，
/// 未选中中性灰、选中高亮色。
class QFloatingNav extends StatelessWidget {
  const QFloatingNav({
    super.key,
    required this.index,
    required this.onChanged,
    this.header,
    this.headerTint,
  });
  final int index;
  final ValueChanged<int> onChanged;

  /// 整卡染色：播放页收回前先给底栏着上衔接色（mock A），
  /// 落位后长尾退回原色；透明度由调用方逐帧驱动，这里
  /// 直接应用，不再叠一层快切动画。
  final Color? headerTint;

  /// 卡内上半部分（播放行，含底部胶囊进度分割条）；常驻显示，
  /// 无播放时传占位播放行。
  final Widget? header;

  static const _items = [
    (QIcons.library, '曲库'),
    (QIcons.organize, '整理'),
    (QIcons.mine, '我的'),
  ];

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    // 高斯模糊样式：BackdropFilter 真模糊身后列表，半透卡面。
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(QTokens.dockRadius),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: t.dark ? 0.28 : 0.10),
            blurRadius: 24,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(QTokens.dockRadius),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: ColoredBox(
            color: t.card.withValues(alpha: t.dark ? 0.72 : 0.78),
            child: Stack(
              children: [
                // 整卡染色层：收回落位前底栏已着衔接色，
                // 与缩回整页同色交接，落位后长尾退回。
                if (headerTint != null)
                  Positioned.fill(child: ColoredBox(color: headerTint!)),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ?header,
                    // 底栏直接套标签栏 QElasticTabs，同一套运动。
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: QElasticTabs(
                        labels: [for (final item in _items) item.$2],
                        index: index,
                        onChanged: onChanged,
                        capsuleColor: t.accentSoft,
                        height: QTokens.dockTabHeight,
                        capsuleVerticalInset: 7,
                        itemBuilder: (context, i, selected) => Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              _items[i].$1,
                              size: 23,
                              color: selected ? t.primary : t.muted,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              _items[i].$2,
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.15,
                                fontWeight: FontWeight.w800,
                                color: selected ? t.primary : t.muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 统一提示条入口：全应用提示一律走这里，不直调 SnackBar。
void qSnack(BuildContext context, String text, {Duration? duration}) {
  ScaffoldMessenger.of(context).clearSnackBars();
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(text),
      duration: duration ?? const Duration(seconds: 4),
    ),
  );
}

/// 无 BuildContext 时的统一提示（播放层全失败提示用）：
/// 样式与 [qSnack] 同一出口，不另写一份 SnackBar 参数。
void qSnackMessenger(ScaffoldMessengerState messenger, String text) {
  messenger.clearSnackBars();
  messenger.showSnackBar(
    SnackBar(content: Text(text), duration: const Duration(seconds: 4)),
  );
}

/// 底部升起搜索框（曲库与在线共用同一组件，不另写近似版）：
/// 外层圆角卡 + 搜索图标 + 裸输入框 + 清空 + 文字取消；
/// [leading] 给曲库的范围切换胶囊，在线不传。
/// 位置公式同源：静止位紧贴简约播放器上边缘 10
/// （安全区 + 底栏边距 + 播放行高 + 10），键盘升起后
/// 贴键盘上方 10，收回先回静止位；升起/收回 260ms
/// easeOutCubic。调用方 Scaffold 必须
/// resizeToAvoidBottomInset: false，否则键盘先压缩
/// Stack 再叠加键盘偏移，搜索框会被顶到页面顶部。
class QBottomSearchBar extends StatelessWidget {
  const QBottomSearchBar({
    super.key,
    required this.hint,
    required this.controller,
    required this.focusNode,
    required this.closing,
    required this.onChanged,
    required this.onCancel,
    this.onSubmitted,
    this.leading,
    this.restBottom,
  });

  final String hint;
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool closing;
  final ValueChanged<String> onChanged;
  final VoidCallback onCancel;
  final ValueChanged<String>? onSubmitted;
  final Widget? leading;

  /// 静止位底距覆盖：曲库底栏搜索时下沉裁切、无安全区
  /// 偏移，传它自己的公式；在线不传走默认（含安全区）。
  final double? restBottom;

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final rest =
        restBottom ??
        MediaQuery.paddingOf(context).bottom +
            QTokens.dockBottomMargin +
            QTokens.dockPlayHeight +
            10;
    final bottom = closing
        ? rest
        : (keyboard + 10 > rest ? keyboard + 10 : rest);
    final query = controller.text;
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
      left: 12,
      right: 12,
      bottom: bottom,
      child: Container(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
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
            if (leading != null) leading!,
            const SizedBox(width: 4),
            Icon(QIcons.search, size: 22, color: t.muted),
            const SizedBox(width: 6),
            Expanded(
              child: TextField(
                controller: controller,
                focusNode: focusNode,
                autofocus: true,
                textInputAction: TextInputAction.search,
                onChanged: onChanged,
                onSubmitted: onSubmitted,
                style: TextStyle(fontSize: 16, color: t.text),
                decoration: InputDecoration(
                  hintText: hint,
                  hintStyle: TextStyle(fontSize: 15, color: t.muted),
                  border: InputBorder.none,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(vertical: 10),
                ),
              ),
            ),
            if (query.isNotEmpty)
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  controller.clear();
                  onChanged('');
                  focusNode.requestFocus();
                },
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Icon(QIcons.delete, size: 20, color: t.muted),
                ),
              ),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onCancel,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                child: Text(
                  '取消',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    color: t.primary,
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

/// 统一弹窗：Q 卡片圆角与配色，替代系统 AlertDialog。
/// 弹窗总高默认不超过屏高 85%（[maxHeightFraction] 可调，如更新弹窗
/// 70%）：标题与底部按钮固定在弹窗背景内，中间内容区收缩，不被长
/// 内容挤出。纯文本内容自动可滚动（长路径等）；自带滚动/列表的
/// 内容原样放入、靠 Flexible 收缩。
class QDialog extends StatelessWidget {
  const QDialog({
    super.key,
    this.title,
    this.content,
    this.actions = const [],
    this.maxHeightFraction = 0.85,
  });
  final Widget? title;
  final Widget? content;
  final List<Widget> actions;
  final double maxHeightFraction;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return Dialog(
      backgroundColor: t.card,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(QTokens.dialogRadius),
      ),
      insetPadding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight:
              MediaQuery.sizeOf(context).height *
              (maxHeightFraction.isFinite
                  ? maxHeightFraction.clamp(0.0, 1.0)
                  : 0.85),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 22, 22, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (title != null)
                DefaultTextStyle(
                  style: t.dialogTitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  child: title!,
                ),
              if (content != null) ...[
                const SizedBox(height: 12),
                Flexible(
                  child: DefaultTextStyle(
                    style: TextStyle(
                      fontSize: 14,
                      height: 1.45,
                      color: t.muted,
                    ),
                    child: content is Text
                        ? SingleChildScrollView(child: content)
                        : content!,
                  ),
                ),
              ],
              if (actions.isNotEmpty) ...[
                const SizedBox(height: 18),
                SizedBox(
                  width: double.infinity,
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 8,
                    runSpacing: 8,
                    children: actions,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 统一确认弹窗：30 圆角卡片式。
Future<bool> qConfirm(
  BuildContext context, {
  required String title,
  required String content,
  String confirm = '确定',
  bool danger = false,
}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => QDialog(
      title: Text(title),
      content: Text(content),
      actions: [
        QButton(
          label: '取消',
          secondary: true,
          onTap: () => Navigator.pop(c, false),
        ),
        QButton(
          label: confirm,
          danger: danger,
          onTap: () => Navigator.pop(c, true),
        ),
      ],
    ),
  );
  return ok ?? false;
}

String qFmtBytes(int b) {
  if (b < 1024) return '$b B';
  if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
  if (b < 1024 * 1024 * 1024) {
    return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}

/// 玻璃菜单项：下拉框与菜单共用同一浮层长相。
class QMenuItem<T> {
  const QMenuItem(
    this.value,
    this.label, {
    this.selected = false,
    this.danger = false,
  });
  final T value;
  final String label;
  final bool selected;
  final bool danger;
}

/// 菜单定位纯逻辑（可单测）：右缘对齐锚点、优先锚点
/// 下方弹出，放不下翻到锚点上方；左右各留 12，顶部
/// 避状态栏、底部避手势条，高度限屏高 70% 且不超
/// 可用高度（项多时菜单内滚动）。
({double left, double top, double height}) qMenuPosition({
  required Rect anchor,
  required Size overlaySize,
  required double width,
  required int itemCount,
  required double topInset,
  required double bottomInset,
}) {
  final left = (anchor.right - width).clamp(
    12.0,
    (overlaySize.width - width - 12).clamp(12.0, double.infinity),
  );
  final minTop = topInset + 12;
  final maxBottom = overlaySize.height - bottomInset - 12;
  final rawHeight = itemCount * 48.0 + 12;
  final capHeight = (overlaySize.height * 0.7).clamp(
    0.0,
    (maxBottom - minTop).clamp(0.0, double.infinity),
  );
  final height = rawHeight > capHeight ? capHeight : rawHeight;
  var top = anchor.bottom + 8;
  if (top + height > maxBottom) top = anchor.top - height - 8;
  top = top.clamp(minTop, (maxBottom - height).clamp(minTop, double.infinity));
  return (left: left, top: top, height: height);
}

/// 统一玻璃菜单：锚定触发控件弹出，与 QDropdown 同款模糊浮层。
///
/// 锚点规矩（防回归）：[context] 必须是触发条目/按钮
/// 自身的 Builder context，如
/// `Builder(builder: (rowContext) => QRow(..., onLongPress:
/// () => qShowMenu(rowContext, ...)))`。传整页/整层
/// context 时锚点是整屏，菜单位置全错（边栏长按曾犯）。
Future<T?> qShowMenu<T>(
  BuildContext context, {
  required List<QMenuItem<T>> items,
  double width = 196,
}) async {
  if (items.isEmpty || !context.mounted) return null;
  final buttonObject = context.findRenderObject();
  final overlayObject = Navigator.of(
    context,
  ).overlay?.context.findRenderObject();
  if (buttonObject is! RenderBox || overlayObject is! RenderBox) {
    return null;
  }
  final button = buttonObject;
  final overlay = overlayObject;
  if (!button.hasSize || !overlay.hasSize) return null;
  final effectiveWidth = width.isFinite
      ? width.clamp(0.0, (overlay.size.width - 24).clamp(0.0, double.infinity))
      : 196.0;
  final rect = Rect.fromPoints(
    button.localToGlobal(Offset.zero, ancestor: overlay),
    button.localToGlobal(
      button.size.bottomRight(Offset.zero),
      ancestor: overlay,
    ),
  );
  assert(
    rect.width < overlay.size.width * 0.98 ||
        rect.height < overlay.size.height * 0.5,
    'qShowMenu 锚点接近整屏：context 必须是触发条目/按钮自身的 Builder context',
  );
  final t = QTokens.of(context);
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '关闭菜单',
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (dialogContext, _, _) {
      final padding = MediaQuery.paddingOf(dialogContext);
      final pos = qMenuPosition(
        anchor: rect,
        overlaySize: overlay.size,
        width: effectiveWidth,
        itemCount: items.length,
        topInset: padding.top,
        bottomInset: padding.bottom,
      );
      final left = pos.left;
      final top = pos.top;
      final menuHeight = pos.height;
      return Stack(
        children: [
          Positioned(
            left: left,
            top: top,
            width: effectiveWidth,
            child: Material(
              color: Colors.transparent,
              // 边框与阴影画在模糊裁切外层：此前边框在 BackdropFilter
              // 内侧，与 ClipRRect 抗锯齿边缘叠加，右缘会出现竖向细线。
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(QTokens.menuRadius),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: t.dark ? 0.12 : 0.7),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.16),
                      blurRadius: 36,
                      offset: const Offset(0, 14),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(QTokens.menuRadius),
                  clipBehavior: Clip.antiAliasWithSaveLayer,
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                    child: Container(
                      constraints: BoxConstraints(maxHeight: menuHeight),
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: t.card.withValues(alpha: t.dark ? 0.86 : 0.82),
                        borderRadius: BorderRadius.circular(QTokens.menuRadius),
                      ),
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (final e in items)
                              // 菜单内边距只有 6：默认 1.04 放大会让行缘
                              // 贴到菜单边缘、阴影被裁成竖线，故缩小且关阴影。
                              QPress(
                                scale: 1.02,
                                shadow: false,
                                child: InkWell(
                                  onTap: () =>
                                      Navigator.pop(dialogContext, e.value),
                                  borderRadius: BorderRadius.circular(
                                    QTokens.menuItemRadius,
                                  ),
                                  child: Container(
                                    height: 48,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                    ),
                                    decoration: BoxDecoration(
                                      color: e.selected
                                          ? t.accentSofter
                                          : Colors.transparent,
                                      borderRadius: BorderRadius.circular(
                                        QTokens.menuItemRadius,
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            e.label,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 14,
                                              fontWeight: FontWeight.w800,
                                              color: e.danger
                                                  ? t.danger
                                                  : e.selected
                                                  ? t.primary
                                                  : t.text,
                                            ),
                                          ),
                                        ),
                                        if (e.selected)
                                          Icon(
                                            QIcons.check,
                                            size: 16,
                                            color: t.primary,
                                          ),
                                      ],
                                    ),
                                  ),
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
          ),
        ],
      );
    },
    transitionBuilder: (_, anim, _, child) => FadeTransition(
      opacity: anim,
      child: ScaleTransition(
        scale: anim.drive(
          Tween(
            begin: 0.96,
            end: 1.0,
          ).chain(CurveTween(curve: Curves.easeOutCubic)),
        ),
        alignment: Alignment.topRight,
        child: child,
      ),
    ),
  );
}

/// 统一底部弹层壳：拖拽柄、30 顶圆角、统一内边距与标题档。
class QSheet extends StatelessWidget {
  const QSheet({
    super.key,
    this.title,
    required this.child,
    this.scrollable = false,
  });
  final String? title;
  final Widget child;
  final bool scrollable;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    // 限高屏高 85%：标题固定，内容区 Flexible 收缩；
    // scrollable 时内容在标题下滑动，自带列表/按钮列的内容靠
    // Flexible 拿到有界高度、内部列表滚动、底部按钮不被挤出。
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.85,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (title != null) ...[
                Text(
                  title!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: t.titleMd,
                ),
                const SizedBox(height: 12),
              ],
              Flexible(
                child: scrollable ? SingleChildScrollView(child: child) : child,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 统一底部弹层入口：顶圆角、拖拽柄、表面色全走 token。
Future<T?> showQSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  bool draggable = false,
}) {
  final t = QTokens.of(context);
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: isScrollControlled || draggable,
    showDragHandle: true,
    backgroundColor: t.card,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(QTokens.sheetRadius),
      ),
    ),
    builder: builder,
  );
}

/// 玻璃下拉框（mock）：胶囊按钮显示当前值，点开半透明模糊圆角浮层，
/// 选中项高亮色 + 对勾。全应用下拉统一此样式，不用系统默认下拉。
class QDropdown<T> extends StatefulWidget {
  const QDropdown({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
  });
  final T value;
  final Map<T, String> options;
  final ValueChanged<T> onChanged;

  @override
  State<QDropdown<T>> createState() => _QDropdownState<T>();
}

class _QDropdownState<T> extends State<QDropdown<T>> {
  bool _open = false;

  Future<void> _openMenu(BuildContext context) async {
    if (_open || widget.options.isEmpty) return;
    _open = true;
    try {
      final result = await qShowMenu<T>(
        context,
        width: 176,
        items: [
          for (final e in widget.options.entries)
            QMenuItem(e.key, e.value, selected: e.key == widget.value),
        ],
      );
      if (!mounted || result == null) return;
      widget.onChanged(result);
    } finally {
      _open = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    // value 不在 options 时显示首项文案，不空白不崩。
    final label =
        widget.options[widget.value] ??
        (widget.options.isEmpty ? '' : widget.options.values.first);
    return Builder(
      builder: (btnContext) => prism.ElasticPress(
        maxPull: 0,
        child: GestureDetector(
          onTap: () => _openMenu(btnContext),
          behavior: HitTestBehavior.opaque,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
            decoration: BoxDecoration(
              color: t.dark
                  ? Colors.white.withValues(alpha: 0.08)
                  : const Color(0xFFEEF3F8),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                      color: t.text,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(QIcons.arrowDown, size: 16, color: t.muted),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 高亮色色点行（mock .dots）：选中色点外圈高亮描边。
class QAccentDots extends StatelessWidget {
  const QAccentDots({super.key});
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return ValueListenableBuilder<Color>(
      valueListenable: SettingsService.accentColorNotifier,
      builder: (context, current, _) => Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          for (final c in QTokens.accentChoices)
            prism.ElasticPress(
              maxPull: 0,
              child: GestureDetector(
                onTap: () => SettingsService.accentColorNotifier.value = c,
                behavior: HitTestBehavior.opaque,
                child: Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: c,
                    shape: BoxShape.circle,
                    border: Border.all(color: t.card, width: 4),
                    boxShadow: [
                      BoxShadow(
                        color: c.toARGB32() == current.toARGB32()
                            ? c
                            : (t.dark
                                  ? Colors.white.withValues(alpha: 0.18)
                                  : const Color(0xFFDBE5EE)),
                        blurRadius: 0,
                        spreadRadius: c.toARGB32() == current.toARGB32()
                            ? 3
                            : 2,
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 整理页仪表盘几何图案（dashboard-dynamic mock 定版）：
/// 右上实心圆贴右上角只露四分之一，扫描时收缩到最小时同步释放
/// 一圈波纹扩散（同一 3.2s 周期）；底部空心渐变圆环圆心在
/// 底部按钮区往右偏位置正下方、卡片底边外，只露顶部小段，
/// 扫描时旋转靠渐变深浅流动看出来、不砍断。
/// 扫完两路动画减速走完当前周期，停回静态原样。
class QDashboardGeo extends StatefulWidget {
  const QDashboardGeo({
    super.key,
    required this.scanning,
    this.style = 'geometry',
  });
  final bool scanning;

  /// 'geometry' 默认几何、'night' 深蓝夜空、'vinyl' 黑胶唱片。
  final String style;
  @override
  State<QDashboardGeo> createState() => _QDashboardGeoState();
}

class _QDashboardGeoState extends State<QDashboardGeo>
    with TickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 3200),
  );
  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 7),
  );

  @override
  void initState() {
    super.initState();
    if (widget.scanning) _start();
  }

  @override
  void didUpdateWidget(QDashboardGeo old) {
    super.didUpdateWidget(old);
    if (widget.scanning && !old.scanning) _start();
    if (!widget.scanning && old.scanning) _settle();
  }

  void _start() {
    _pulse.repeat();
    _spin.repeat();
  }

  /// 减速停回静态：走完当前周期（波纹散尽、圆环转满一圈回原朝向）。
  void _settle() {
    for (final c in [_pulse, _spin]) {
      if (!c.isAnimating) continue;
      final remain = (1 - c.value) * c.duration!.inMilliseconds;
      c
          .animateTo(
            1,
            duration: Duration(milliseconds: remain.round().clamp(240, 3200)),
            curve: Curves.easeOutCubic,
          )
          .whenComplete(() {
            if (mounted && !widget.scanning) c.reset();
          });
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    _spin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return IgnorePointer(
      child: AnimatedBuilder(
        animation: Listenable.merge([_pulse, _spin]),
        builder: (context, _) => CustomPaint(
          painter: _DashboardGeoPainter(
            style: widget.style,
            pulse: _pulse.value,
            spin: _spin.value,
            solid: t.accentSoft,
            primary: t.primary,
          ),
          size: Size.infinite,
        ),
      ),
    );
  }
}

class _DashboardGeoPainter extends CustomPainter {
  const _DashboardGeoPainter({
    required this.style,
    required this.pulse,
    required this.spin,
    required this.solid,
    required this.primary,
  });
  final String style;
  final double pulse;
  final double spin;
  final Color solid;
  final Color primary;

  @override
  void paint(Canvas canvas, Size size) {
    if (style == 'night') return _paintNight(canvas, size);
    if (style == 'vinyl') return _paintVinyl(canvas, size);
    final w = size.width;
    final h = size.height;
    // 右上实心圆：圆心贴右上角，半径卡片宽四分之一。
    final corner = Offset(w, 0);
    final r = w / 4;
    // 收缩：0→18% 缩到 0.72，18%→32% 回弹 1.04，其后 settle 回 1。
    double scale;
    if (pulse <= 0.18) {
      scale = 1 - 0.28 * Curves.easeInOut.transform(pulse / 0.18);
    } else if (pulse <= 0.32) {
      scale = 0.72 + 0.32 * Curves.easeOut.transform((pulse - 0.18) / 0.14);
    } else {
      scale = 1.04 - 0.04 * Curves.easeOut.transform((pulse - 0.32) / 0.68);
    }
    if (pulse == 0) scale = 1;
    canvas.drawCircle(corner, r * scale, Paint()..color = solid);
    // 波纹：收缩到最小时（18%）同步释放一圈，扩散到周期末散尽。
    if (pulse > 0.18) {
      final k = (pulse - 0.18) / 0.82;
      final rr = r * (0.72 + (1.65 - 0.72) * Curves.easeOut.transform(k));
      canvas.drawCircle(
        corner,
        rr,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 15 * w / 400
          ..color = primary.withValues(alpha: 0.55 * (1 - k)),
      );
    }
    // 底部空心渐变圆环：圆心保持往右偏定版位置
    // （原双按钮右钮中心），底边外只露顶部小段。
    final buttonW = (w - 40 - 10) / 2;
    final cx = 20 + buttonW + 10 + buttonW / 2;
    final ringR = 54 * w / 400;
    final center = Offset(cx, h + ringR - 6);
    final rect = Rect.fromCircle(center: center, radius: ringR);
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(spin * 6.283185307179586);
    canvas.translate(-center.dx, -center.dy);
    canvas.drawCircle(
      center,
      ringR,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 20 * w / 400
        ..shader = SweepGradient(
          colors: [
            primary.withValues(alpha: 0.85),
            primary.withValues(alpha: 0.35),
            solid.withValues(alpha: 0.05),
            primary.withValues(alpha: 0.85),
          ],
          stops: const [0, 0.55, 0.85, 1],
        ).createShader(rect),
    );
    canvas.restore();
  }

  /// 深蓝夜空：整卡深蓝渐变、右上月亮、星点；扫描时星点闪烁、
  /// 月亮光晕呼吸，静态星月成立。
  void _paintNight(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF0B2A4A), Color(0xFF0E4D8F), Color(0xFF1687FF)],
          stops: [0, 0.6, 1],
        ).createShader(rect),
    );
    final moon = Offset(size.width - 40, 40);
    final breathe = pulse == 0
        ? 1.0
        : 1 + 0.08 * (0.5 - (pulse - 0.5).abs()) * 2;
    canvas.drawCircle(
      moon,
      92 * breathe,
      Paint()..color = Colors.white.withValues(alpha: 0.10),
    );
    canvas.drawCircle(
      moon,
      62,
      Paint()
        ..shader = const RadialGradient(
          center: Alignment(-0.3, -0.3),
          colors: [Colors.white, Color(0xFFCFE7FF), Color(0xFF8FC6F5)],
          stops: [0, 0.55, 1],
        ).createShader(Rect.fromCircle(center: moon, radius: 62)),
    );
    const stars = [
      (40.0, 50.0, 2.0),
      (300.0, 40.0, 2.0),
      (340.0, 120.0, 3.0),
      (90.0, 150.0, 2.0),
      (200.0, 70.0, 1.6),
      (140.0, 110.0, 1.6),
      (60.0, 250.0, 1.8),
      (330.0, 230.0, 1.8),
    ];
    for (var i = 0; i < stars.length; i++) {
      final (x, y, r) = stars[i];
      final tw = pulse == 0 ? 0.65 : 0.35 + 0.6 * ((pulse * 3 + i * 0.37) % 1);
      canvas.drawCircle(
        Offset(x * size.width / 400, y),
        r,
        Paint()
          ..color = (i == 2 ? const Color(0xFFFDC44A) : Colors.white)
              .withValues(alpha: tw.clamp(0.0, 1.0)),
      );
    }
  }

  /// 黑胶唱片：右上大唱片纹路 + 金色标贴；扫描时旋转、扫完停。
  void _paintVinyl(Canvas canvas, Size size) {
    final center = Offset(size.width - 45, 45);
    final radius = 102.0 * size.width / 400;
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(spin * 6.283185307179586);
    canvas.translate(-center.dx, -center.dy);
    canvas.drawCircle(center, radius, Paint()..color = const Color(0xFF17212B));
    for (var r = radius - 8; r > radius * 0.42; r -= 7) {
      canvas.drawCircle(
        center,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.4
          ..color = const Color(0xFF26313C),
      );
    }
    // 高光弧让旋转看得出来
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius * 0.78),
      -0.6,
      1.1,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 7
        ..strokeCap = StrokeCap.round
        ..color = Colors.white.withValues(alpha: 0.16),
    );
    canvas.drawCircle(
      center,
      radius * 0.36,
      Paint()..color = const Color(0xFFFDC44A),
    );
    canvas.drawCircle(
      center,
      radius * 0.36,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 8
        ..color = Colors.white,
    );
    canvas.drawCircle(center, 5, Paint()..color = Colors.white);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DashboardGeoPainter old) =>
      old.style != style ||
      old.pulse != pulse ||
      old.spin != spin ||
      old.solid != solid ||
      old.primary != primary;
}
