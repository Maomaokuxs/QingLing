import 'package:flutter/material.dart';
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
  static const restore = MingCuteFilledConst.restore;
  static const edit = MingCuteFilledConst.edit;
  static const more = MingCuteFilledConst.more_1;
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
}

/// 清聆设计令牌：唯一定义处，逐项对照当前 mock
/// ui-mock/flclash-motion-optimized.html。
/// 白色表面 + 单一摄取高亮色：accent 为当前高亮色，
/// soft/softer/selected/iconTile/badge 全部由它派生，不再有蓝金双色。
class QTokens {
  const QTokens._(this.dark);
  final bool dark;
  factory QTokens.forBrightness(bool dark) => QTokens._(dark);
  static QTokens of(BuildContext context) => QTokens._(
    prism.Theme.of(context).colorScheme.brightness == Brightness.dark,
  );

  /// 摄取高亮色（mock 默认蓝）。全界面只跟随这一个颜色。
  static const accent = Color(0xFF1687FF);
  static const accentDark = Color(0xFF4DA3FF);

  Color get primary => dark ? accentDark : accent;
  Color get primaryText => Colors.white;
  Color get page => dark ? const Color(0xFF101114) : const Color(0xFFF5F6F8);
  Color get card => dark ? const Color(0xFF1C1E22) : Colors.white;
  Color get text => dark ? const Color(0xFFF2F3F5) : const Color(0xFF15181C);
  Color get muted => dark ? const Color(0xFF9AA3AD) : const Color(0xFF7B8490);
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

  /// 底部操作条（深色块）：浅色模式墨黑、深色模式白，与迷你播放条无关。
  Color get mini => dark ? const Color(0xFFF2F3F5) : const Color(0xFF15181C);
  Color get miniText => dark ? const Color(0xFF15181C) : Colors.white;
  Color get miniMuted =>
      dark ? const Color(0xFF5B6672) : const Color(0xFF9AA3AD);
  Color get divider => text.withValues(alpha: dark ? 0.08 : 0.06);
  Color get danger => const Color(0xFFD93A2B);

  static const pagePadding = 16.0;
  static const cardRadius = 30.0;
  static const rowRadius = 22.0;
  static const coverRadius = 19.0;
  static const miniRadius = 28.0;
  static const heroRadius = 34.0;
  static const statRadius = 24.0;
  static const albumRadius = 38.0;

  TextStyle get pageTitle => TextStyle(
    fontSize: 34,
    fontWeight: FontWeight.w800,
    letterSpacing: -0.7,
    color: text,
  );
  TextStyle get sectionLabel =>
      TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: section);
  TextStyle get rowTitle =>
      TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: text);
  TextStyle get rowSub => TextStyle(fontSize: 12, color: muted, height: 1.35);
  TextStyle get body => TextStyle(fontSize: 14, color: text, height: 1.5);
  TextStyle get caption => TextStyle(fontSize: 12, color: muted);
}

/// mock 弹性曲线 cubic-bezier(.2,1.35,.28,1) 的 Flutter 等价。
const qSpring = Cubic(0.2, 1.35, 0.28, 1);

/// 页面壳：mock 页面底色 + 16 边距；子页带返回与标题。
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
                padding: const EdgeInsets.fromLTRB(8, 8, 16, 6),
                child: Row(
                  children: [
                    if (Navigator.canPop(context))
                      QIconButton(
                        icon: QIcons.arrowBack,
                        onTap: () => Navigator.pop(context),
                      ),
                    const SizedBox(width: 4),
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
            Expanded(child: child),
          ],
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
      padding: const EdgeInsets.fromLTRB(2, 10, 2, 24),
      child: Row(
        children: [
          Text(title, style: t.pageTitle),
          const Spacer(),
          if (trailing != null) trailing!,
        ],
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
  });
  final String hint;
  final ValueChanged<String>? onChanged;
  final TextEditingController? controller;
  @override
  State<QSearch> createState() => _QSearchState();
}

class _QSearchState extends State<QSearch> {
  final _focus = FocusNode();
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() => setState(() => _focused = _focus.hasFocus));
  }

  @override
  void dispose() {
    _focus.dispose();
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
            hintText: widget.hint,
            hintStyle: TextStyle(fontSize: 14, color: t.muted),
            prefixIcon: Padding(
              padding: const EdgeInsets.only(left: 17, right: 10),
              child: Icon(QIcons.search, size: 20, color: t.muted),
            ),
            prefixIconConstraints: const BoxConstraints(
              minWidth: 0,
              minHeight: 0,
            ),
            border: InputBorder.none,
            contentPadding: const EdgeInsets.symmetric(vertical: 14),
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

/// 列表行：mock .row，padding 11/10，gap 13，圆角 22；
/// 选中浅高亮底 + 高亮标题，按压走 prism ElasticPress 弹性。
class QRow extends StatelessWidget {
  const QRow({
    super.key,
    this.leading,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.selected = false,
    this.titleColor,
  });
  final Widget? leading;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool selected;
  final Color? titleColor;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final row = AnimatedContainer(
      duration: const Duration(milliseconds: 300),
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
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: t.rowTitle.copyWith(
                    color: titleColor ?? (selected ? t.primary : t.text),
                  ),
                ),
                if (subtitle != null && subtitle!.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    subtitle!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: t.rowSub,
                  ),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 8), trailing!],
        ],
      ),
    );
    if (onTap == null) return row;
    return prism.ElasticPress(
      child: GestureDetector(
        onTap: onTap,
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

/// 封面：只用大圆角方形 squircle（列表/迷你条/全屏统一），
/// 高亮色底 + 白色 Q 环几何 + 实心音符，不再蓝金渐变随机换色。
class QCover extends StatelessWidget {
  const QCover({super.key, this.seed = 0, this.size = 54});
  final int seed;
  final double size;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(size * 0.35),
      child: Container(
        width: size,
        height: size,
        color: t.primary,
        child: Stack(
          children: [
            Positioned(
              right: -size * 0.28,
              top: -size * 0.28,
              child: Container(
                width: size * 0.74,
                height: size * 0.74,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.82),
                    width: size * 0.13,
                  ),
                ),
              ),
            ),
            Positioned(
              left: -size * 0.15,
              bottom: -size * 0.17,
              child: Container(
                width: size * 0.41,
                height: size * 0.41,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white.withValues(alpha: 0.24),
                ),
              ),
            ),
            Center(
              child: Icon(QIcons.music, color: Colors.white, size: size * 0.42),
            ),
          ],
        ),
      ),
    );
  }
}

class QBadge extends StatelessWidget {
  const QBadge(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: t.badgeBg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w800,
          color: t.badgeText,
        ),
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

class QSwitch extends StatelessWidget {
  const QSwitch({super.key, required this.value, required this.onChanged});
  final bool value;
  final ValueChanged<bool>? onChanged;
  @override
  Widget build(BuildContext context) =>
      prism.Switch(value: value, onChanged: onChanged);
}

class QCheckbox extends StatelessWidget {
  const QCheckbox({super.key, required this.checked, required this.onTap});
  final bool checked;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) =>
      prism.Checkbox(value: checked, isCircle: true, onChanged: (_) => onTap());
}

/// 圆形白底图标钮（mock .roundbtn）；plain 时无底。
class QIconButton extends StatelessWidget {
  const QIconButton({
    super.key,
    required this.icon,
    required this.onTap,
    this.tooltip,
    this.color,
    this.plain = false,
  });
  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final Color? color;
  final bool plain;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final btn = prism.ElasticPress(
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
                  color: t.card,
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
    this.secondary = false,
    this.danger = false,
  });
  final String label;
  final VoidCallback? onTap;
  final IconData? icon;
  final bool secondary;
  final bool danger;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final bg = danger
        ? t.danger
        : secondary
        ? t.accentSoft
        : t.primary;
    final fg = secondary && !danger ? t.primary : Colors.white;
    return prism.ElasticPress(
      enabled: onTap != null,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
          decoration: BoxDecoration(
            color: onTap == null ? bg.withValues(alpha: 0.45) : bg,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 18, color: fg),
                const SizedBox(width: 7),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.w800, color: fg),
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
        enabled: enabled,
        child: GestureDetector(
          onTap: enabled ? onTap : null,
          behavior: HitTestBehavior.opaque,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 300),
            padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 10),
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
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: selected ? t.primary : t.text,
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
  Widget build(BuildContext context) => SizedBox(
    width: segments.length * 56.0,
    child: prism.SegmentedControl<T>(
      segments: segments,
      value: value,
      onChanged: onChanged,
    ),
  );
}

class QEmpty extends StatelessWidget {
  const QEmpty(this.text, {super.key, this.icon = QIcons.music});
  final String text;
  final IconData icon;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const QCover(size: 64),
            const SizedBox(height: 16),
            Text(
              text,
              textAlign: TextAlign.center,
              style: TextStyle(color: t.muted, height: 1.5),
            ),
          ],
        ),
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

/// 悬浮底栏：prism 液态玻璃胶囊 + 弹性滑动指示器（mock .nav）。
/// 图标 MingCute 实心，未选中中性灰、选中高亮色。
class QFloatingNav extends StatelessWidget {
  const QFloatingNav({super.key, required this.index, required this.onChanged});
  final int index;
  final ValueChanged<int> onChanged;
  static const _items = [
    (QIcons.library, '曲库'),
    (QIcons.organize, '整理'),
    (QIcons.mine, '我的'),
  ];
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final scheme = prism.Theme.of(context).colorScheme;
    return prism.LiquidGlass(
      style: prism.LiquidGlassStyle.pill(scheme),
      shadows: [
        BoxShadow(
          color: Colors.black.withValues(alpha: t.dark ? 0.35 : 0.16),
          blurRadius: 42,
          offset: const Offset(0, 18),
        ),
      ],
      child: SizedBox(
        height: 68,
        child: Padding(
          padding: const EdgeInsets.all(7),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final itemW = constraints.maxWidth / _items.length;
              return Stack(
                children: [
                  AnimatedPositioned(
                    duration: const Duration(milliseconds: 580),
                    curve: qSpring,
                    left: itemW * index,
                    top: 0,
                    bottom: 0,
                    width: itemW,
                    child: Container(
                      decoration: BoxDecoration(
                        color: t.accentSoft,
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  ),
                  Row(
                    children: [
                      for (var i = 0; i < _items.length; i++)
                        Expanded(
                          child: prism.ElasticPress(
                            child: GestureDetector(
                              onTap: () => onChanged(i),
                              behavior: HitTestBehavior.opaque,
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    _items[i].$1,
                                    size: 23,
                                    color: i == index ? t.primary : t.muted,
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    _items[i].$2,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w800,
                                      color: i == index ? t.primary : t.muted,
                                    ),
                                  ),
                                ],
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
        ),
      ),
    );
  }
}

void qSnack(BuildContext context, String text) {
  ScaffoldMessenger.of(context).clearSnackBars();
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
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
    builder: (c) => AlertDialog(
      title: Text(title),
      content: Text(content),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c, false),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(c, true),
          child: Text(
            confirm,
            style: danger ? TextStyle(color: QTokens.of(c).danger) : null,
          ),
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

Color qQualityColor(BuildContext context, String label) {
  final t = QTokens.of(context);
  return switch (label) {
    '无损' => t.primary,
    '高音质' => const Color(0xFF00A86B),
    '标准' => t.muted,
    _ => t.danger,
  };
}
