import 'dart:async';

import 'package:flutter/material.dart';

import '../models/song_file.dart';
import '../services/app_log.dart';
import '../services/lyrico_service.dart';
import '../services/pending_fix_service.dart';
import '../services/scan_coordinator.dart';
import '../services/settings_service.dart';
import '../ui/qingling_ui.dart';

/// 待完善队列二级页：无封面/无歌词/标签不全/假无损四类分组，
/// 点组头展开歌曲列表，点一首跳 Lyrico 编辑；保存回来自动重扫，
/// 已修好的从队列划掉。数据口径见 [computePendingFix]：
/// 封面/歌词用现有检测结果（未检测的显示待检测，不假装 0），
/// 标签用扫描元数据推导，假无损只在检测开启且有结果时列。
class PendingFixScreen extends StatefulWidget {
  const PendingFixScreen({
    super.key,
    required this.coordinator,
    this.initialKind,
  });

  final ScanCoordinator coordinator;

  /// 指定落点组（如整理页假无损行跳进来）：该组置顶并
  /// 默认展开，其余组保持原序；该组无歌时按默认首组展开。
  final PendingFixKind? initialKind;

  @override
  State<PendingFixScreen> createState() => _PendingFixScreenState();
}

class _PendingFixScreenState extends State<PendingFixScreen> {
  /// 已展开的组；默认展开第一个有歌的组，进来就能点歌编辑。
  final Set<PendingFixKind> _expanded = {};

  /// Lyrico 编辑防重入：一首没回来不许再点下一首。
  bool _editing = false;

  ScanCoordinator get _coordinator => widget.coordinator;

  @override
  void initState() {
    super.initState();
    _coordinator.addListener(_changed);
    SettingsService.spectralEnabledNotifier.addListener(_changed);
    final pending = _coordinator.pendingFix;
    final initial = widget.initialKind;
    if (initial != null && pending.countOf(initial) > 0) {
      _expanded.add(initial);
    } else {
      for (final kind in PendingFixKind.values) {
        if (pending.countOf(kind) > 0) {
          _expanded.add(kind);
          break;
        }
      }
    }
    // 进页面就补封面/歌词检测：没查完的接着查，待检测数实时减少。
    _coordinator.ensureMediaTagsChecked();
  }

  @override
  void dispose() {
    _coordinator.removeListener(_changed);
    SettingsService.spectralEnabledNotifier.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// 跳 Lyrico 编辑一首；保存回来失效旧检测结果并自动重扫，
  /// 重扫后封面/歌词重查、标签刷新，修好的自动划掉。
  Future<void> _editSong(SongFile song) async {
    if (_editing) return;
    _editing = true;
    try {
      final result = await LyricoService.editSong(song);
      if (!mounted) return;
      switch (result) {
        case LyricoEditResult.saved:
          await _coordinator.invalidateMediaTags(song.path);
          if (!mounted) return;
          qSnack(context, '已保存，正在重新扫描');
          unawaited(_coordinator.scan());
        case LyricoEditResult.cancelled:
          break;
        case LyricoEditResult.notInstalled:
          final go = await showDialog<bool>(
            context: context,
            builder: (c) => QDialog(
              title: const Text('未安装 Lyrico'),
              content: const Text('编辑标签、歌词需要安装 Lyrico（开源免费），去 GitHub 下载吗？'),
              actions: [
                QButton(
                  label: '取消',
                  secondary: true,
                  onTap: () => Navigator.pop(c, false),
                ),
                QButton(label: '去下载', onTap: () => Navigator.pop(c, true)),
              ],
            ),
          );
          if (go == true && mounted) {
            await LyricoService.openUrl(LyricoService.releaseUrl);
          }
      }
    } catch (e) {
      AppLog.error('pending fix edit failed', e);
      if (mounted) {
        qSnack(context, '打开编辑失败，原因不明，详情见诊断导出');
      }
    } finally {
      _editing = false;
    }
  }

  static const _meta = <PendingFixKind, (IconData, QTileShape, String, String)>{
    PendingFixKind.noCover: (QIcons.image, QTileShape.arch, '无封面', '没有内嵌封面图'),
    PendingFixKind.noLyrics: (
      QIcons.lyrics,
      QTileShape.leaf,
      '无歌词',
      '没有同名歌词文件',
    ),
    PendingFixKind.incompleteTags: (
      QIcons.tag,
      QTileShape.circle,
      '标签不全',
      '歌手或专辑缺失',
    ),
    PendingFixKind.fakeLossless: (
      QIcons.waveform,
      QTileShape.squircle,
      '假无损',
      '疑似转制无损，改标签不会消除',
    ),
  };

  String _songSubtitle(PendingFixKind kind, SongFile song) {
    final parts = <String>[
      if (kind == PendingFixKind.incompleteTags) missingTagLabel(song),
      if (!isMissingTagValue(song.artist)) song.artist,
      if (!isMissingTagValue(song.album)) song.album,
      song.extension.toUpperCase(),
      if (kind == PendingFixKind.fakeLossless && song.bitrateKbps > 0)
        '${song.bitrateKbps}kbps',
    ];
    return parts.where((p) => p.isNotEmpty).join(' · ');
  }

  /// 一段卡面：组头/歌曲行拼成一张卡（首段上圆角、末段下圆角），
  /// 列表用 builder 懒构建，几千首展开也不整表建行。
  Widget _segment(
    BuildContext context,
    Widget child, {
    bool top = false,
    bool bottom = false,
  }) {
    final t = QTokens.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Container(
        decoration: BoxDecoration(
          color: t.card,
          borderRadius: BorderRadius.vertical(
            top: top ? const Radius.circular(QTokens.cardRadius) : Radius.zero,
            bottom: bottom
                ? const Radius.circular(QTokens.cardRadius)
                : Radius.zero,
          ),
        ),
        padding: EdgeInsets.fromLTRB(5, top ? 5 : 0, 5, bottom ? 5 : 0),
        child: child,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final pending = _coordinator.pendingFix;
    final scanning = _coordinator.scanning;

    Widget body;
    if (_coordinator.allSongs.isEmpty) {
      body = QEmpty(
        '先扫描曲库',
        title: '还没有扫描',
        icon: QIcons.radar,
        actionLabel: '去整理',
        onAction: () => Navigator.pop(context),
      );
    } else if (pending.isEmpty) {
      body = pending.uncheckedCount > 0
          ? QEmpty(
              '还有 ${pending.uncheckedCount} 首待检测',
              title: '还在检测',
              icon: QIcons.radar,
            )
          : const QEmpty('没有待完善的歌曲', title: '都齐全了', icon: QIcons.check);
    } else {
      final items = <Widget Function(BuildContext)>[];
      final caption = StringBuffer(
        scanning
            ? '正在重新扫描，修好的会自动划掉'
            : '共 ${pending.totalSongs} 首待完善，点一首去 Lyrico 编辑'
                  '（假无损改标签不会消除，点行看说明）',
      );
      if (pending.uncheckedCount > 0) {
        caption.write(
          '\n封面歌词${_coordinator.mediaTagsChecking ? '检测中' : '待检测'}，'
          '还有 ${pending.uncheckedCount} 首待检测',
        );
      }
      items.add(
        (c) => Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
          child: Text(caption.toString(), style: t.caption),
        ),
      );
      // 指定落点组置顶（进来第一眼就是要看的那组），
      // 其余保持原序；无指定或该组无歌时原序不变。
      final initial = widget.initialKind;
      final kinds = <PendingFixKind>[
        if (initial != null && pending.countOf(initial) > 0) initial,
        for (final k in PendingFixKind.values)
          if (k != initial) k,
      ];
      for (final kind in kinds) {
        final songs = pending.of(kind);
        if (songs.isEmpty) continue;
        final (icon, shape, title, hint) = _meta[kind]!;
        final expanded = _expanded.contains(kind);
        items.add(
          (c) => _segment(
            c,
            QRow(
              leading: QIconTile(icon, shape: shape),
              title: title,
              subtitle: '${songs.length} 首 · $hint',
              trailing: Icon(
                expanded ? QIcons.expandLess : QIcons.expandMore,
                size: 20,
                color: t.muted,
              ),
              onTap: () => setState(() {
                expanded ? _expanded.remove(kind) : _expanded.add(kind);
              }),
            ),
            top: true,
            bottom: !expanded,
          ),
        );
        if (expanded) {
          for (var i = 0; i < songs.length; i++) {
            final song = songs[i];
            items.add(
              (c) => _segment(
                c,
                QRow(
                  leading: QSongCover(song: song, size: 46),
                  title: song.title.isEmpty ? song.displayName : song.title,
                  subtitle: _songSubtitle(kind, song),
                  trailing: Icon(
                    kind == PendingFixKind.fakeLossless
                        ? QIcons.info
                        : QIcons.edit,
                    size: 20,
                    color: t.primary,
                  ),
                  // 假无损不是标签问题（#28）：不再引导去
                  // Lyrico 编辑（改完回来还在队列的死循环），
                  // 点行给出路说明。
                  onTap: kind == PendingFixKind.fakeLossless
                      ? () => qSnack(
                          context,
                          '疑似转制无损，改标签不会消除；'
                          '可删除后换真无损文件，或在设置里关闭假无损检测',
                          duration: const Duration(seconds: 6),
                        )
                      : () => _editSong(song),
                ),
                bottom: i == songs.length - 1,
              ),
            );
          }
        }
        items.add((c) => const SizedBox(height: 14));
      }
      body = ListView.builder(
        padding: const EdgeInsets.only(top: 8, bottom: 24),
        itemCount: items.length,
        itemBuilder: (c, i) => items[i](c),
      );
    }

    return QPage(
      title: '待完善',
      actions: [
        QIconButton(
          icon: QIcons.refresh,
          tooltip: '重新扫描',
          onTap: scanning ? null : () => unawaited(_coordinator.scan()),
        ),
      ],
      child: body,
    );
  }
}
