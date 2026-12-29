import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/duplicate_group.dart';
import '../models/song_file.dart';
import '../services/audio_details_service.dart';
import '../services/delete_service.dart';
import '../services/lyrico_service.dart';
import '../services/player_service.dart';
import '../services/playlist_service.dart';
import '../services/scan_coordinator.dart';
import '../services/similarity_service.dart';
import '../services/trash_service.dart';
import '../ui/qingling_ui.dart';
import 'add_to_playlist_sheet.dart';

/// 歌曲详情底部弹层（C 小图定版）：72dp 封面、右上 Lyrico 编辑胶囊与
/// 红色回收站圆钮、格式徽章、收藏/加入歌单、重复检查卡、信息卡、
/// 底栏复制路径+播放。长按曲库歌曲仍进详情，加入歌单从这里走。
/// 试听已从详情页删除。
Future<void> showSongDetailsSheet(
  BuildContext context,
  SongFile s, {
  required VoidCallback onPlay,
  ScanCoordinator? coordinator,
  ValueChanged<String>? onOpenDecision,
  VoidCallback? onLyricoSaved,
  VoidCallback? onTrashed,
}) {
  return showQSheet(
    context,
    draggable: true,
    builder: (_) => DraggableScrollableSheet(
      initialChildSize: 0.72,
      minChildSize: 0.45,
      maxChildSize: 0.92,
      expand: false,
      builder: (context, scrollController) => _SongDetailsSheet(
        song: s,
        onPlay: onPlay,
        coordinator: coordinator,
        onOpenDecision: onOpenDecision,
        onLyricoSaved: onLyricoSaved,
        onTrashed: onTrashed,
        scrollController: scrollController,
      ),
    ),
  );
}

class _SongDetailsSheet extends StatefulWidget {
  final SongFile song;
  final VoidCallback onPlay;
  final ScanCoordinator? coordinator;
  final ValueChanged<String>? onOpenDecision;
  final VoidCallback? onLyricoSaved;
  final VoidCallback? onTrashed;
  final ScrollController scrollController;
  const _SongDetailsSheet({
    required this.song,
    required this.onPlay,
    required this.coordinator,
    required this.onOpenDecision,
    required this.onLyricoSaved,
    required this.onTrashed,
    required this.scrollController,
  });

  @override
  State<_SongDetailsSheet> createState() => _SongDetailsSheetState();
}

class _SongDetailsSheetState extends State<_SongDetailsSheet> {
  ({int sampleRate, int channels})? _details;
  bool _copiedTip = false;
  Timer? _copiedTimer;
  bool _checking = true;
  DuplicateGroup? _dupGroup;

  @override
  void initState() {
    super.initState();
    _loadDetails();
    _checkDuplicate();
  }

  Future<void> _loadDetails() async {
    final d = await AudioDetailsService.getDetails(
      widget.song.id,
      widget.song.path,
    );
    if (mounted) setState(() => _details = d);
  }

  /// 单曲重复检查：先查现有分组；没有则只拿候选子集（时长接近/同名/同大小）
  /// 跑现有识别逻辑即时比对，不触发整体扫描。
  Future<void> _checkDuplicate() async {
    final c = widget.coordinator;
    if (c == null) {
      if (mounted) setState(() => _checking = false);
      return;
    }
    for (final g in c.groups) {
      if (g.songs.any((e) => e.path == widget.song.path)) {
        if (mounted) {
          setState(() {
            _dupGroup = g;
            _checking = false;
          });
        }
        return;
      }
    }
    final s = widget.song;
    final candidates = c.allSongs.where((e) {
      if (e.path == s.path) return true;
      final durClose = (e.durationMs - s.durationMs).abs() <= 5000;
      final sameTitle =
          e.title.toLowerCase() == s.title.toLowerCase() && s.title.isNotEmpty;
      return durClose || sameTitle || e.sizeBytes == s.sizeBytes;
    }).toList();
    DuplicateGroup? found;
    if (candidates.length > 1) {
      final groups = await SimilarityService.groupSimilarSongsWithFingerprint(
        candidates,
      );
      for (final g in groups) {
        if (g.songs.any((e) => e.path == s.path)) {
          found = g;
          break;
        }
      }
    }
    if (mounted) {
      setState(() {
        _dupGroup = found;
        _checking = false;
      });
    }
  }

  Future<void> _copyPath(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _copiedTip = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedTip = false);
    });
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final s = widget.song;
    final c = widget.coordinator;
    return SafeArea(
      child: Column(
        children: [
          Expanded(
            child: ListView(
              controller: widget.scrollController,
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    QSongCover(song: s, size: 72, radius: 12),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            s.displayName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 21,
                              fontWeight: FontWeight.w800,
                              color: t.text,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            [
                              if (s.artist.isNotEmpty) s.artist,
                              if (s.album.isNotEmpty) s.album,
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 14, color: t.muted),
                          ),
                        ],
                      ),
                    ),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        QButton(
                          label: 'Lyrico 编辑',
                          secondary: true,
                          onTap: _openLyrico,
                        ),
                        const SizedBox(height: 8),
                        GestureDetector(
                          onTap: _confirmTrash,
                          child: Container(
                            width: 42,
                            height: 42,
                            decoration: BoxDecoration(
                              color: t.danger.withValues(alpha: 0.12),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              QIcons.delete,
                              size: 20,
                              color: t.danger,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    QBadge(s.extension.toUpperCase()),
                    QBadge(s.effectiveQualityLabel),
                    if (s.isFakeLossless) const QBadge('疑似假无损'),
                    if (c?.hasCoverMap[s.path] == true) const QBadge('有封面'),
                    if (c?.hasLyricsMap[s.path] == true) const QBadge('有歌词'),
                  ],
                ),
                const SizedBox(height: 14),
                ValueListenableBuilder<List<Playlist>>(
                  valueListenable: PlaylistService.playlists,
                  builder: (context, _, _) {
                    final fav = PlaylistService.isFavorite(s.path);
                    return Row(
                      children: [
                        Expanded(
                          child: QButton(
                            label: fav ? '已收藏' : '收藏',
                            icon: QIcons.heart,
                            secondary: !fav,
                            bgOverride: fav ? t.danger : null,
                            iconPopActive: fav,
                            fgOverride: fav ? Colors.white : null,
                            expand: true,
                            onTap: () async {
                              final nowFav =
                                  await PlaylistService.toggleFavorite(s);
                              if (context.mounted) {
                                qSnack(context, nowFav ? '已收藏到「我喜欢」' : '已取消收藏');
                              }
                            },
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: QButton(
                            label: '加入歌单',
                            icon: QIcons.playlist,
                            secondary: true,
                            expand: true,
                            onTap: () => showAddToPlaylistSheet(context, s),
                          ),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 14),
                _dupCard(t),
                const SizedBox(height: 14),
                QCard(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 6,
                  ),
                  child: Column(
                    children: [
                      _row(
                        t,
                        '时长 / 大小',
                        '${s.formattedDuration} · ${s.formattedSize}',
                      ),
                      _row(t, '码率', s.formattedBitrate),
                      _row(
                        t,
                        '采样率 / 声道',
                        _details == null
                            ? '读取中…'
                            : '${AudioDetailsService.formatSampleRate(_details!.sampleRate)} · ${AudioDetailsService.formatChannels(_details!.channels)}',
                      ),
                      _row(t, '路径', s.path),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (_copiedTip)
            Container(
              margin: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 10),
              decoration: BoxDecoration(
                color: t.mini,
                border: Border.all(color: t.miniBorder),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Text(
                '路径已复制',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: t.miniText,
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 6, 20, 16),
            child: Row(
              children: [
                Expanded(
                  child: QButton(
                    label: '复制路径',
                    icon: QIcons.copy,
                    secondary: true,
                    onTap: () => _copyPath(s.path),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: QButton(
                    label: '播放',
                    icon: QIcons.play,
                    onTap: () {
                      Navigator.pop(context);
                      widget.onPlay();
                    },
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _dupCard(QTokens t) {
    final g = _dupGroup;
    final String desc;
    if (_checking) {
      desc = '正在即时比对，不整扫…';
    } else if (g == null) {
      desc = '没有发现重复，这首是唯一一份。';
    } else {
      final others = g.songs.where((e) => e.path != widget.song.path).toList();
      final free = others.fold(0, (p, e) => p + e.sizeBytes);
      desc = '发现 ${others.length} 首重复 · 可释放 ${qFmtBytes(free)}，不整扫';
    }
    return QCard(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('重复检查', style: t.titleMd),
          const SizedBox(height: 5),
          Text(desc, style: TextStyle(fontSize: 14, color: t.muted)),
          if (!_checking && g != null && widget.onOpenDecision != null) ...[
            const SizedBox(height: 11),
            SizedBox(
              width: double.infinity,
              child: QButton(
                label: '去处理这一组',
                onTap: () {
                  Navigator.pop(context);
                  widget.onOpenDecision!(g.key);
                },
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _row(QTokens t, String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 11),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 96,
            child: Text(label, style: TextStyle(color: t.muted)),
          ),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmTrash() async {
    final ok = await qConfirm(
      context,
      title: '移入回收站',
      content: '将「${widget.song.displayName}」移入回收站，可在回收站恢复。',
      confirm: '移入回收站',
      danger: true,
    );
    if (!ok || !mounted) return;
    final records = await TrashService.moveToTrash([widget.song.path]);
    if (records.isEmpty) {
      if (mounted) qSnack(context, '移入回收站失败，文件未动');
      return;
    }
    final deleted = await DeleteService.deleteFiles(
      [widget.song.path],
      [widget.song.id],
    );
    if (deleted.isEmpty) {
      await TrashService.discardRecords(records);
      if (mounted) qSnack(context, '已取消，文件未动');
      return;
    }
    // 列表立马消失：同步曲库/分组/计数与播放队列，不等重扫。
    widget.coordinator?.applyDeletion({widget.song.path}, 1);
    await PlayerService.instance.removePaths({widget.song.path});
    if (!mounted) return;
    Navigator.pop(context);
    widget.onTrashed?.call();
  }

  Future<void> _openLyrico() async {
    late final LyricoEditResult result;
    try {
      result = await LyricoService.editSong(widget.song);
    } catch (e) {
      if (!mounted) return;
      qSnack(context, '打开 Lyrico 失败：$e');
      return;
    }
    if (!mounted) return;
    switch (result) {
      case LyricoEditResult.saved:
        if (mounted) Navigator.pop(context);
        widget.onLyricoSaved?.call();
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
  }
}
