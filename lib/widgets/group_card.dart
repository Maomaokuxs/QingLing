import 'package:flutter/material.dart';

import '../models/duplicate_group.dart';
import '../models/song_file.dart';
import '../ui/qingling_ui.dart';

/// 重复组（扫描结果页 v7 V1 样式）：
/// 组头在白卡外：组名两行完整可读，下行带色原因徽章 + 首数徽章；
/// 白底列表统一不整段染色，选中行不染底，左侧复选框即多选。
/// 确定组勾选圈与徽章走高亮色（蓝），需确认组（noAutoSelect）走黄色。
/// 无组别说明句，本卡不显示可释放数。
/// 试听按钮固定行右侧垂直居中；底部标签全显示自然换行，卡片自适应长高。
/// 组内歌曲多时默认收起只显示前 3 首，避免长组把页面拉得过长。
class GroupCard extends StatefulWidget {
  final DuplicateGroup group;
  final Set<String> selectedPaths;
  final void Function(SongFile, bool) onToggle;
  final VoidCallback onSelectWorst;
  final VoidCallback onInvert;
  final VoidCallback onIgnore;
  final void Function(SongFile) onShowDetails;
  final String? playingPath;
  final ValueNotifier<double> playProgress;
  final void Function(SongFile) onPreview;
  final VoidCallback onCompare;
  final Map<String, bool> hasCover;
  final Map<String, bool> hasLyrics;

  const GroupCard({
    super.key,
    required this.group,
    required this.selectedPaths,
    required this.onToggle,
    required this.onSelectWorst,
    required this.onInvert,
    required this.onIgnore,
    required this.onShowDetails,
    required this.playingPath,
    required this.playProgress,
    required this.onPreview,
    required this.onCompare,
    this.hasCover = const {},
    this.hasLyrics = const {},
  });

  @override
  State<GroupCard> createState() => _GroupCardState();
}

class _GroupCardState extends State<GroupCard> {
  static const _collapsedCount = 3;
  bool _expanded = false;

  /// 需确认组标注黄（mock C3 #E8A812）；确定组走高亮色。
  static const _amber = Color(0xFFE8A812);
  static const _amberBg = Color(0xFFFFF1D6);
  static const _amberText = Color(0xFFA96A00);

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final t = QTokens.of(context);
    final group = widget.group;
    final songs = _expanded || group.songs.length <= _collapsedCount
        ? group.songs
        : group.songs.take(_collapsedCount).toList();
    final selectedInGroup = group.songs
        .where((s) => widget.selectedPaths.contains(s.path))
        .length;

    return Padding(
      padding: const EdgeInsets.only(bottom: 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 组头：组名两行可读，下行原因徽章 + 首数，菜单靠右
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 0, 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  group.displayTitle,
                  style: t.titleLg.copyWith(
                    fontWeight: FontWeight.w900,
                    height: 1.35,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    QBadge(
                      group.reason,
                      bg: group.noAutoSelect ? _amberBg : null,
                      fg: group.noAutoSelect ? _amberText : null,
                    ),
                    const SizedBox(width: 6),
                    QBadge(
                      '${group.songs.length} 首',
                      bg: t.neutralBadgeBg,
                      fg: t.neutralBadgeText,
                    ),
                    const Spacer(),
                    _CardMenuButton(
                      onSelectWorst: widget.onSelectWorst,
                      onInvert: widget.onInvert,
                      onIgnore: widget.onIgnore,
                      onCompare: widget.onCompare,
                    ),
                  ],
                ),
              ],
            ),
          ),
          QCard(
            padding: const EdgeInsets.fromLTRB(16, 4, 12, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < songs.length; i++) ...[
                  if (i > 0) Divider(height: 1, thickness: 1, color: t.divider),
                  _buildSongRow(context, scheme, songs[i]),
                ],
                if (!_expanded && group.songs.length > _collapsedCount)
                  Center(
                    child: QButton(
                      label:
                          '展开全部 ${group.songs.length} 首（已选 $selectedInGroup）',
                      icon: QIcons.expandMore,
                      secondary: true,
                      onTap: () => setState(() => _expanded = true),
                    ),
                  )
                else if (_expanded && group.songs.length > _collapsedCount)
                  Center(
                    child: QButton(
                      label: '收起',
                      icon: QIcons.expandLess,
                      secondary: true,
                      onTap: () => setState(() => _expanded = false),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSongRow(BuildContext context, ColorScheme scheme, SongFile s) {
    final t = QTokens.of(context);
    final checked = widget.selectedPaths.contains(s.path);
    final isBest = s.path == widget.group.best.path;
    final playing = widget.playingPath == s.path;
    // 勾选圈颜色分档，确定组高亮色、需确认组黄；选中行不染底
    final tierColor = widget.group.noAutoSelect ? _amber : t.primary;

    void toggle() => widget.onToggle(s, !checked);

    return QPress(
      child: GestureDetector(
        onTap: toggle,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 14),
          color: Colors.transparent,
          // IntrinsicHeight + stretch：勾选圈贴顶、试听钮在整行高度内垂直居中
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Align(
                  alignment: Alignment.topCenter,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: QCheckbox(
                      checked: checked,
                      onTap: toggle,
                      color: tierColor,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 歌名两行完整可读，徽章与大小下移不占名字宽度
                      Text(
                        s.displayName,
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w700,
                          height: 1.4,
                          color: t.text,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 3),
                      Text(
                        [
                          if (s.artist.isNotEmpty) s.artist,
                          if (s.album.isNotEmpty) s.album,
                          '${s.extension.toUpperCase()} ${s.formattedBitrate}',
                          s.formattedDuration,
                        ].join(' · '),
                        style: TextStyle(
                          fontSize: 12.5,
                          color: t.muted,
                          height: 1.4,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        s.path,
                        style: TextStyle(
                          fontSize: 12,
                          color: t.muted.withValues(alpha: 0.75),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 6),
                      // 底部标签全显示自然换行（不收 +N），卡片随之长高
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (isBest)
                            const QBadge('建议保留')
                          else if (checked)
                            QBadge(
                              '已选删除',
                              bg: t.danger.withValues(alpha: 0.12),
                              fg: t.danger,
                            ),
                          if (s.isFakeLossless)
                            QBadge('疑似假无损', icon: QIcons.warning),
                          if (widget.hasCover[s.path] == true)
                            QBadge('封面', icon: QIcons.image),
                          if (widget.hasLyrics[s.path] == true)
                            QBadge('歌词', icon: QIcons.lyrics),
                          Text(
                            s.formattedSize,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                              color: t.text.withValues(alpha: 0.8),
                            ),
                          ),
                        ],
                      ),
                      if (playing)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: ValueListenableBuilder<double>(
                            valueListenable: widget.playProgress,
                            builder: (_, p, _) => QProgress(value: p),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                // 试听固定行右侧、垂直居中，不随标签换行移位
                Center(
                  child: QIconButton(
                    icon: playing ? QIcons.stop : QIcons.play,
                    color: t.primary,
                    bg: t.accentSoft,
                    onTap: () => widget.onPreview(s),
                    tooltip: playing ? '停止试听' : '试听 10 秒',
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

/// 分组卡右上角"..."菜单：统一玻璃菜单 QMenu，与下拉框同款浮层。
/// 四个选项均为动作项（无选中态，不显示对勾）。
class _CardMenuButton extends StatefulWidget {
  final VoidCallback onSelectWorst;
  final VoidCallback onInvert;
  final VoidCallback onIgnore;
  final VoidCallback onCompare;

  const _CardMenuButton({
    required this.onSelectWorst,
    required this.onInvert,
    required this.onIgnore,
    required this.onCompare,
  });

  static const _options = [
    ('worst', '仅选最差'),
    ('invert', '反选'),
    ('ignore', '忽略本组'),
    ('compare', 'AB 对比试听'),
  ];

  @override
  State<_CardMenuButton> createState() => _CardMenuButtonState();
}

class _CardMenuButtonState extends State<_CardMenuButton> {
  bool _open = false;

  Future<void> _showMenu(BuildContext context) async {
    if (_open) return;
    _open = true;
    try {
      final result = await qShowMenu<String>(
        context,
        items: [
          for (final o in _CardMenuButton._options) QMenuItem(o.$1, o.$2),
        ],
      );
      if (!mounted || result == null) return;
      switch (result) {
        case 'worst':
          widget.onSelectWorst();
        case 'invert':
          widget.onInvert();
        case 'ignore':
          widget.onIgnore();
        case 'compare':
          widget.onCompare();
      }
    } finally {
      _open = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    // 菜单锚点用按钮自身的 Builder context。
    return Builder(
      builder: (btnContext) => Tooltip(
        message: '批量操作',
        child: InkWell(
          onTap: () => _showMenu(btnContext),
          customBorder: const CircleBorder(),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            child: Icon(QIcons.moreVertical, color: scheme.onSurfaceVariant),
          ),
        ),
      ),
    );
  }
}
