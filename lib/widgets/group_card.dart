import 'package:flutter/material.dart';

import '../models/duplicate_group.dart';
import '../models/song_file.dart';
import '../ui/qingling_ui.dart';

/// 重复组（扫描结果页 C3 样式）：
/// 组头在白卡外：歌名 + 带色原因徽章；白底列表统一不整段染色，
/// 确定组勾选圈与徽章走高亮色（蓝），需确认组（noAutoSelect）走黄色。
/// 无组别说明句；可释放只在页面顶部汇总统计总数，本卡不显示。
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
  final int freeBytes;
  final Map<String, bool> hasCover;
  final Map<String, bool> hasLyrics;

  /// 多选模式：卡片描边加深，点歌曲行直接切换勾选
  final bool multiSelectMode;
  final VoidCallback onEnterMultiSelect;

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
    required this.freeBytes,
    this.hasCover = const {},
    this.hasLyrics = const {},
    this.multiSelectMode = false,
    required this.onEnterMultiSelect,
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

    return GestureDetector(
      onLongPress: widget.onEnterMultiSelect,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 组头：歌名 + 带色原因徽章（确定蓝 / 需确认黄），无说明句
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 0, 9),
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      group.displayTitle,
                      style: TextStyle(
                        fontWeight: FontWeight.w900,
                        fontSize: 17,
                        color: t.text,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  QBadge(
                    group.reason,
                    bg: group.noAutoSelect ? _amberBg : null,
                    fg: group.noAutoSelect ? _amberText : null,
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
            ),
            QCard(
              fill: widget.multiSelectMode ? t.selected : null,
              padding: const EdgeInsets.fromLTRB(16, 4, 12, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < songs.length; i++) ...[
                    if (i > 0)
                      Divider(height: 1, thickness: 1, color: t.divider),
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
      ),
    );
  }

  Widget _buildSongRow(BuildContext context, ColorScheme scheme, SongFile s) {
    final t = QTokens.of(context);
    final checked = widget.selectedPaths.contains(s.path);
    final isBest = s.path == widget.group.best.path;
    final playing = widget.playingPath == s.path;
    // C3：勾选圈颜色分档，确定组高亮色、需确认组黄
    final tierColor = widget.group.noAutoSelect ? _amber : t.primary;

    void toggle() => widget.onToggle(s, !checked);

    return GestureDetector(
      onLongPress: () {
        widget.onEnterMultiSelect();
        if (!checked) widget.onToggle(s, true);
      },
      onTap: toggle,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 14),
        color: Colors.transparent,
        child: Row(
          children: [
            QCheckbox(checked: checked, onTap: toggle, color: tierColor),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${s.displayName} · ${s.extension.toUpperCase()}',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: t.text,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    [
                      if (s.artist.isNotEmpty) s.artist,
                      s.formattedBitrate,
                      s.formattedDuration,
                    ].join(' · '),
                    style: TextStyle(fontSize: 13, color: t.muted),
                    maxLines: 1,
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
                  if (s.isFakeLossless ||
                      widget.hasCover[s.path] == true ||
                      widget.hasLyrics[s.path] == true)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (s.isFakeLossless)
                            _TagBadge(icon: QIcons.warning, label: '疑似假无损'),
                          if (widget.hasCover[s.path] == true)
                            Padding(
                              padding: const EdgeInsets.only(left: 6),
                              child: _TagBadge(icon: QIcons.image, label: '封面'),
                            ),
                          if (widget.hasLyrics[s.path] == true)
                            Padding(
                              padding: const EdgeInsets.only(left: 6),
                              child: _TagBadge(
                                icon: QIcons.lyrics,
                                label: '歌词',
                              ),
                            ),
                        ],
                      ),
                    ),
                  if (playing)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: ValueListenableBuilder<double>(
                        valueListenable: widget.playProgress,
                        builder: (_, p, _) => LinearProgressIndicator(
                          value: p,
                          minHeight: 2,
                          backgroundColor: scheme.surfaceContainerHighest,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (isBest)
              const QBadge('建议保留')
            else if (checked)
              QBadge(
                '已选删除',
                bg: t.danger.withValues(alpha: 0.12),
                fg: t.danger,
              ),
            const SizedBox(width: 8),
            Text(
              s.formattedSize,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w800,
                color: t.text.withValues(alpha: 0.8),
              ),
            ),
            // 试听
            QIconButton(
              icon: playing ? QIcons.stop : QIcons.play,
              onTap: () => widget.onPreview(s),
              tooltip: playing ? '停止试听' : '试听 10 秒',
            ),
          ],
        ),
      ),
    );
  }
}

/// 分组卡右上角"..."菜单：极简风 showMenu，与排序菜单/设置下拉框统一。
/// 白卡 + 1px 细边框 + 14px 圆角，选项 12px 灰字，细分隔线，无灰底高亮。
/// 四个选项均为动作项（无选中态，不显示对勾）。
class _CardMenuButton extends StatelessWidget {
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

  Future<void> _showMenu(BuildContext context) async {
    final scheme = Theme.of(context).colorScheme;
    final button = context.findRenderObject() as RenderBox?;
    final overlay =
        Navigator.of(context).overlay?.context.findRenderObject() as RenderBox?;
    if (button == null || overlay == null) return;
    final position = RelativeRect.fromRect(
      Rect.fromPoints(
        button.localToGlobal(Offset.zero, ancestor: overlay),
        button.localToGlobal(
          button.size.bottomRight(Offset.zero),
          ancestor: overlay,
        ),
      ),
      Offset.zero & overlay.size,
    );
    final result = await showMenu<String>(
      context: context,
      position: position,
      color: QTokens.of(context).card,
      elevation: 8,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      items: [
        for (var i = 0; i < _options.length; i++) ...[
          if (i > 0) const PopupMenuDivider(height: 1),
          PopupMenuItem<String>(
            value: _options[i].$1,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Text(
              _options[i].$2,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ),
        ],
      ],
    );
    if (result == null) return;
    switch (result) {
      case 'worst':
        onSelectWorst();
      case 'invert':
        onInvert();
      case 'ignore':
        onIgnore();
      case 'compare':
        onCompare();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: '批量操作',
      child: InkWell(
        onTap: () => _showMenu(context),
        customBorder: const CircleBorder(),
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Icon(QIcons.more, color: scheme.onSurfaceVariant),
        ),
      ),
    );
  }
}

/// 小标签：封面 / 歌词，中性配色。
class _TagBadge extends StatelessWidget {
  final IconData icon;
  final String label;
  const _TagBadge({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme.onSurfaceVariant;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 10, color: c),
        const SizedBox(width: 2),
        Text(label, style: TextStyle(fontSize: 10, color: c)),
      ],
    );
  }
}
