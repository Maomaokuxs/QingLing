import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/duplicate_group.dart';
import '../models/song_file.dart';
import '../services/audio_details_service.dart';
import '../services/app_log.dart';
import '../services/delete_service.dart';
import '../services/export_list_service.dart';
import '../services/lyrico_service.dart';
import '../services/online/online_models.dart';
import '../services/online/online_service.dart';
import '../services/player_service.dart';
import '../services/playlist_service.dart';
import '../services/scan_coordinator.dart';
import '../services/similarity_service.dart';
import '../services/trash_service.dart';
import '../ui/qingling_ui.dart';
import 'add_to_playlist_sheet.dart';

/// 歌曲一级菜单 + 二级详情底部弹层（v12 定版）：本地一级歌名行
/// 右上只保留删除，收藏/加入歌单压扁格，底部列表进详情与
/// Lyrico 编辑，发现重复才出黄提示行；二级无叉、返回一级，
/// 重复常驻三态，信息逐行点按复制。在线歌同版式适配：一级
/// 收藏/加入歌单/下载/查看来源，二级只显真实信息，不显假
/// 路径/大小/Lyrico/回收站/重复。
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
    builder: (_) => _SongDetailsSheet(
      song: s,
      onPlay: onPlay,
      coordinator: coordinator,
      onOpenDecision: onOpenDecision,
      onLyricoSaved: onLyricoSaved,
      onTrashed: onTrashed,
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
  const _SongDetailsSheet({
    required this.song,
    required this.onPlay,
    required this.coordinator,
    required this.onOpenDecision,
    required this.onLyricoSaved,
    required this.onTrashed,
  });

  @override
  State<_SongDetailsSheet> createState() => _SongDetailsSheetState();
}

class _SongDetailsSheetState extends State<_SongDetailsSheet> {
  AudioDetails? _details;
  String? _copiedLabel;
  String? _copiedValue;
  Timer? _copiedTimer;
  bool _checking = true;
  bool _dupCheckFailed = false;
  bool _detailsFailed = false;
  int _loadSeq = 0;
  bool _downloading = false;
  bool _openingLyrico = false;
  bool _addingToPlaylist = false;
  bool _togglingFavorite = false;
  bool _trashing = false; // 删除防重入（D2）
  DuplicateGroup? _dupGroup;

  bool _showDetail = false;

  /// 本地弹层自己的滚动控制器：一级收缩贴合内容，
  /// 二级限高滚动，不再用固定屏高比例撑出大留白。
  final _localScrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    if (widget.song.isOnline) {
      _checking = false;
    } else {
      _loadDetails();
      _checkDuplicate();
    }
  }

  Future<void> _loadDetails() async {
    final seq = ++_loadSeq;
    try {
      final d = await AudioDetailsService.getDetails(
        widget.song.id,
        widget.song.path,
      );
      if (mounted && seq == _loadSeq) setState(() => _details = d);
    } catch (e) {
      AppLog.error('details load failed', e);
      // 失败进终态，不永远显示读取中。
      if (mounted && seq == _loadSeq) {
        setState(() => _detailsFailed = true);
      }
    }
  }

  Future<void> _toggleFavorite() async {
    if (_togglingFavorite) return;
    _togglingFavorite = true;
    try {
      final result = await PlaylistService.toggleFavorite(widget.song);
      if (mounted) {
        qSnack(
          context,
          switch (result) {
            PlaylistToggleResult.added => '已收藏到「我喜欢」',
            PlaylistToggleResult.removed => '已取消收藏',
            PlaylistToggleResult.failed => '收藏操作失败，未保存，请重试',
          },
        );
      }
    } catch (_) {
      if (mounted) qSnack(context, '收藏操作失败');
    } finally {
      _togglingFavorite = false;
    }
  }

  Future<void> _addToPlaylist() async {
    if (_addingToPlaylist) return;
    _addingToPlaylist = true;
    try {
      await showAddToPlaylistSheet(context, widget.song);
    } finally {
      _addingToPlaylist = false;
    }
  }

  /// 单曲重复检查：先查现有分组；没有则只拿候选子集（时长接近/同名/同大小）
  /// 跑现有识别逻辑即时比对，不触发整体扫描。
  Future<void> _checkDuplicate() async {
    final seq = _loadSeq;
    try {
      final c = widget.coordinator;
      if (c == null || widget.song.durationMs <= 0) {
        if (mounted) {
          setState(() {
            _checking = false;
            _dupCheckFailed = true;
          });
        }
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
        // 零时长不入候选：时长未知时接近判定无意义。
        if (e.durationMs <= 0) return false;
        final durClose = (e.durationMs - s.durationMs).abs() <= 5000;
        final sameTitle =
            e.title.toLowerCase() == s.title.toLowerCase() &&
            s.title.isNotEmpty;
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
      if (mounted && seq == _loadSeq) {
        setState(() {
          _dupGroup = found;
          _checking = false;
        });
      }
    } catch (e) {
      AppLog.warn('details duplicate check failed', e);
      if (mounted && seq == _loadSeq) {
        setState(() {
          _checking = false;
          _dupCheckFailed = true;
        });
      }
    }
  }

  Future<void> _copyPath(String text) => _copyValue('路径', text);

  /// 逐行点按复制：复制对应内容本身，行内变「已复制」并出底部提示。
  Future<void> _copyValue(String label, String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    setState(() {
      _copiedLabel = label;
      _copiedValue = value;
    });
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) {
        setState(() {
          _copiedLabel = null;
          _copiedValue = null;
        });
      }
    });
  }

  @override
  void dispose() {
    _loadSeq++;
    _copiedTimer?.cancel();
    _localScrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_showDetail,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _showDetail) _setDetail(false);
      },
      // 一级贴合内容+安全区，二级长内容限高 0.92 屏滚动，
      // 一二级切换高度动画过渡；本地在线同容器。
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: (MediaQuery.sizeOf(context).height * 0.92 - 48).clamp(
            0.0,
            double.infinity,
          ),
        ),
        child: AnimatedSize(
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: _buildLocal(context, _localScrollController),
        ),
      ),
    );
  }

  void _setDetail(bool show) {
    setState(() => _showDetail = show);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_localScrollController.hasClients) {
        _localScrollController.jumpTo(0);
      }
    });
  }

  String get _title => widget.song.title.isNotEmpty
      ? widget.song.title
      : widget.song.displayName;

  ({int count, int freeBytes})? get _dupInfo {
    final g = _dupGroup;
    if (_checking || g == null) return null;
    final others = g.songs.where((e) => e.path != widget.song.path).toList();
    if (others.isEmpty) return null;
    return (
      count: others.length,
      freeBytes: others.fold(0, (p, e) => p + e.sizeBytes),
    );
  }

  void _openDupGroup() {
    final g = _dupGroup;
    if (g == null) return;
    if (widget.onOpenDecision == null) {
      _setDetail(true);
      return;
    }
    Navigator.pop(context);
    widget.onOpenDecision!(g.key);
  }

  Widget _buildLocal(BuildContext context, ScrollController scrollController) {
    final t = QTokens.of(context);
    return SafeArea(
      child: Stack(
        children: [
          ListView(
            controller: scrollController,
            // 收缩贴合：一级高度随内容，二级超限高才滚动。
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
            children: widget.song.isOnline
                ? (_showDetail
                      ? _onlineDetailChildren(t)
                      : _onlineMenuChildren(t))
                : (_showDetail ? _detailChildren(t) : _menuChildren(t)),
          ),
          if (_copiedValue != null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 28,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 320),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: t.text.withValues(alpha: 0.92),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '已复制：$_copiedValue',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: t.card,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  List<Widget> _menuChildren(QTokens t) {
    final s = widget.song;
    final dup = _dupInfo;
    return [
      _nameRow(t, showFileLine: true),
      if (dup != null) ...[
        const SizedBox(height: 12),
        _warnRow(
          t,
          '发现 ${dup.count} 首重复 · 可释放 ${qFmtBytes(dup.freeBytes)}',
          trailing: '去处理 ›',
          onTap: _openDupGroup,
        ),
      ],
      const SizedBox(height: 12),
      ValueListenableBuilder<List<Playlist>>(
        valueListenable: PlaylistService.playlists,
        builder: (context, _, _) {
          final fav = PlaylistService.isFavorite(s.path);
          return Row(
            children: [
              Expanded(
                child: _flatButton(
                  t,
                  label: fav ? '已收藏' : '收藏',
                  icon: QIcons.heart,
                  active: fav,
                  onTap: _toggleFavorite,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _flatButton(
                  t,
                  label: '加入歌单',
                  icon: QIcons.add,
                  onTap: _addToPlaylist,
                ),
              ),
            ],
          );
        },
      ),
      const SizedBox(height: 14),
      _menuRow(t, QIcons.info, '歌曲详情', () => _setDetail(true)),
      const SizedBox(height: 8),
      _menuRow(t, QIcons.edit, '使用 Lyrico 编辑', _openLyrico),
    ];
  }

  List<Widget> _onlineMenuChildren(QTokens t) {
    final s = widget.song;
    return [
      _nameRow(t, showFileLine: false, showDelete: false),
      const SizedBox(height: 12),
      ValueListenableBuilder<List<Playlist>>(
        valueListenable: PlaylistService.playlists,
        builder: (context, _, _) {
          final fav = PlaylistService.isFavorite(s.path);
          return Row(
            children: [
              Expanded(
                child: _flatButton(
                  t,
                  label: fav ? '已收藏' : '收藏',
                  icon: QIcons.heart,
                  active: fav,
                  onTap: _toggleFavorite,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _flatButton(
                  t,
                  label: '加入歌单',
                  icon: QIcons.add,
                  onTap: _addToPlaylist,
                ),
              ),
            ],
          );
        },
      ),
      const SizedBox(height: 14),
      _menuRow(t, QIcons.info, '歌曲详情', () => _setDetail(true)),
      const SizedBox(height: 8),
      _menuRow(t, QIcons.download, '下载到本地', _downloadOnline),
      const SizedBox(height: 8),
      _menuRow(t, QIcons.sourcePlugin, '查看来源', () {
        qSnack(context, '来源：${s.sourceName ?? '未知'}');
      }),
    ];
  }

  Future<void> _downloadOnline() async {
    if (_downloading) return;
    _downloading = true;
    final s = widget.song;
    qSnack(context, '开始下载「$_title」');
    var lastPercent = -1;
    try {
      final where = await OnlineService.downloadSong(
        s,
        onProgress: (received, total) {
          if (!mounted) return;
          if (total <= 0) {
            final mb = received ~/ (1024 * 1024);
            if (mb <= lastPercent) return;
            lastPercent = mb;
            qSnack(context, '正在下载「$_title」已下载 $mb MB');
            return;
          }
          final percent = received * 100 ~/ total;
          if (percent < lastPercent + 10 && percent < 100) return;
          lastPercent = percent;
          qSnack(context, '正在下载「$_title」$percent%');
        },
      );
      if (mounted) qSnack(context, '已下载到 $where');
    } catch (e) {
      if (mounted) {
        qSnack(context, e is OnlineException ? e.message : '下载失败');
      }
    } finally {
      _downloading = false;
    }
  }

  List<Widget> _onlineDetailChildren(QTokens t) {
    final s = widget.song;
    return [
      Row(
        children: [
          GestureDetector(
            onTap: () => _setDetail(false),
            behavior: HitTestBehavior.opaque,
            child: Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(color: t.page, shape: BoxShape.circle),
              child: Icon(QIcons.arrowBack, size: 19, color: t.text),
            ),
          ),
          const SizedBox(width: 10),
          Text(
            '歌曲详情',
            style: TextStyle(
              fontSize: 19,
              fontWeight: FontWeight.w800,
              color: t.text,
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      _nameRow(t, showFileLine: false, showDelete: false),
      _group(t, '歌曲信息 · 点按复制', [
        _copyRow(t, '歌名', _title),
        _copyRow(t, '歌手', s.artist.isEmpty ? '未知' : s.artist),
        _copyRow(t, '专辑', s.album.isEmpty ? '未知' : s.album),
        _copyRow(t, '时长', s.formattedDuration),
        _copyRow(t, '来源', s.sourceName ?? '未知'),
      ]),
    ];
  }

  List<Widget> _detailChildren(QTokens t) {
    final s = widget.song;
    final c = widget.coordinator;
    final d = _details;
    String tag(String v) =>
        d == null ? (_detailsFailed ? '读取失败' : '读取中…') : (v.isEmpty ? '未知' : v);
    final format = '${s.extension.toUpperCase()} · ${s.effectiveQualityLabel}';
    final bitrate = s.bitrateKbps > 0 ? '${s.bitrateKbps} kbps' : '未知';
    final sampleRate = d == null
        ? '读取中…'
        : [
            AudioDetailsService.formatSampleRate(d.sampleRate),
            if (d.bitDepth > 0) '${d.bitDepth} bit',
          ].join(' · ');
    final channels = d == null
        ? '读取中…'
        : AudioDetailsService.formatChannels(d.channels);
    String completeness(bool? v) => v == null ? '未检测' : (v ? '有' : '缺失');
    return [
      Row(
        children: [
          GestureDetector(
            onTap: () => _setDetail(false),
            behavior: HitTestBehavior.opaque,
            child: Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(color: t.page, shape: BoxShape.circle),
              child: Icon(QIcons.arrowBack, size: 19, color: t.text),
            ),
          ),
          const SizedBox(width: 10),
          Text(
            '歌曲详情',
            style: TextStyle(
              fontSize: 19,
              fontWeight: FontWeight.w800,
              color: t.text,
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      _nameRow(t, showFileLine: false),
      const SizedBox(height: 12),
      _dupStatusRow(t),
      _group(t, '歌曲信息 · 点按复制', [
        _copyRow(t, '歌名', _title),
        _copyRow(t, '歌手', s.artist.isEmpty ? '未知' : s.artist),
        _copyRow(t, '专辑', s.album.isEmpty ? '未知' : s.album),
        _copyRow(t, '专辑艺术家', tag(d?.albumArtist ?? '')),
        _copyRow(t, '年份', tag(d?.year ?? '')),
        _copyRow(t, '音轨', tag(d?.track ?? '')),
        _copyRow(t, '流派', tag(d?.genre ?? '')),
        if ((d?.composer ?? '').isNotEmpty) _copyRow(t, '作曲', d!.composer),
        if ((d?.disc ?? '').isNotEmpty) _copyRow(t, '碟号', d!.disc),
      ]),
      _group(t, '文件信息 · 点按复制', [
        _copyRow(t, '格式', format),
        _copyRow(t, '时长', s.formattedDuration),
        _copyRow(t, '大小', s.formattedSize),
        _copyRow(t, '码率', bitrate),
        _copyRow(t, '采样率', sampleRate),
        _copyRow(t, '声道', channels),
        _copyRow(t, '路径', s.path),
      ]),
      _group(t, '完整度', [
        _copyRow(t, '封面', completeness(c?.hasCoverMap[s.path])),
        _copyRow(t, '歌词', completeness(c?.hasLyricsMap[s.path])),
        if (s.isFakeLossless) _copyRow(t, '疑似假无损', '是'),
      ]),
      const SizedBox(height: 6),
      _menuRow(t, QIcons.edit, '使用 Lyrico 编辑', _openLyrico),
      const SizedBox(height: 8),
      _menuRow(t, QIcons.copy, '复制路径', () => _copyPath(s.path)),
    ];
  }

  /// 歌名行：封面 + 歌名/歌手专辑，右上角只保留删除。
  Widget _nameRow(
    QTokens t, {
    required bool showFileLine,
    bool showDelete = true,
  }) {
    final s = widget.song;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        QSongCover(song: s, size: 56, radius: 12),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: t.text,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                [
                  if (s.artist.isNotEmpty) s.artist,
                  if (s.album.isNotEmpty) s.album,
                ].join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: t.muted),
              ),
              if (showFileLine)
                Text(
                  '${s.extension.toUpperCase()} · ${s.formattedDuration} · ${s.formattedSize}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: t.muted),
                ),
            ],
          ),
        ),
        if (showDelete) const SizedBox(width: 10),
        if (showDelete)
          GestureDetector(
            onTap: _confirmTrash,
            behavior: HitTestBehavior.opaque,
            child: Container(
              width: 92,
              height: 44,
              decoration: BoxDecoration(
                color: t.danger.withValues(alpha: t.dark ? 0.2 : 0.1),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(QIcons.delete, size: 18, color: t.danger),
                  const SizedBox(width: 6),
                  Text(
                    '删除',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      color: t.danger,
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _flatButton(
    QTokens t, {
    required String label,
    required IconData icon,
    required VoidCallback onTap,
    bool active = false,
  }) {
    final fg = active ? Colors.white : t.text;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 52,
        decoration: BoxDecoration(
          color: active ? t.danger : t.accentSoft,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 20, color: active ? Colors.white : t.primary),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  color: fg,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _menuRow(QTokens t, IconData icon, String label, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 56,
        padding: const EdgeInsets.symmetric(horizontal: 18),
        decoration: BoxDecoration(
          color: t.page,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Row(
          children: [
            SizedBox(width: 26, child: Icon(icon, size: 20, color: t.primary)),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: t.text,
                ),
              ),
            ),
            Icon(QIcons.chevronRight, size: 18, color: t.muted),
          ],
        ),
      ),
    );
  }

  Widget _warnRow(
    QTokens t,
    String text, {
    required String trailing,
    required VoidCallback onTap,
  }) {
    const amber = Color(0xFFF5A623);
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: 52,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        decoration: BoxDecoration(
          color: Color.alphaBlend(
            amber.withValues(alpha: t.dark ? 0.18 : 0.14),
            t.card,
          ),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          children: [
            Container(
              width: 9,
              height: 9,
              decoration: const BoxDecoration(
                color: amber,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: t.text,
                ),
              ),
            ),
            Text(
              trailing,
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w800,
                color: Color(0xFFB97E10),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 二级重复常驻一行：检查中 / 无法判断 / 唯一一份 / 发现重复去处理。
  Widget _dupStatusRow(QTokens t) {
    final dup = _dupInfo;
    if (dup != null) {
      return _warnRow(
        t,
        '发现 ${dup.count} 首重复 · 可释放 ${qFmtBytes(dup.freeBytes)}',
        trailing: '›',
        onTap: _openDupGroup,
      );
    }
    final checking = _checking;
    final failed = _dupCheckFailed;
    const green = Color(0xFF1A9E54);
    return Container(
      height: 52,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: checking || failed
            ? t.page
            : Color.alphaBlend(
                green.withValues(alpha: t.dark ? 0.18 : 0.1),
                t.card,
              ),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: checking || failed ? t.muted : green,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 10),
          Text(
            checking ? '正在检查重复…' : failed ? '无法判断是否有重复' : '唯一一份，无重复',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: t.text,
            ),
          ),
        ],
      ),
    );
  }

  Widget _group(QTokens t, String title, List<Widget> rows) {
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
      decoration: BoxDecoration(
        color: t.page,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 8, top: 8, bottom: 2),
            child: Text(
              title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: t.muted,
              ),
            ),
          ),
          ...rows,
        ],
      ),
    );
  }

  Widget _copyRow(QTokens t, String label, String value) {
    final copied = _copiedLabel == label && _copiedValue == value;
    const green = Color(0xFF1A9E54);
    return GestureDetector(
      onTap: () => _copyValue(label, value),
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.fromLTRB(8, 9, 8, 9),
        decoration: copied
            ? BoxDecoration(
                color: Color.alphaBlend(
                  green.withValues(alpha: t.dark ? 0.2 : 0.1),
                  t.page,
                ),
                borderRadius: BorderRadius.circular(10),
              )
            : null,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 84,
              child: Text(
                label,
                style: TextStyle(fontSize: 14, color: t.muted),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                value,
                textAlign: TextAlign.right,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: t.text,
                ),
              ),
            ),
            const SizedBox(width: 8),
            if (copied)
              const Text(
                '已复制 ✓',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: green,
                ),
              )
            else
              Icon(QIcons.copy, size: 15, color: t.muted),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmTrash() async {
    if (_trashing) return;
    _trashing = true;
    try {
      await _confirmTrashInner();
    } finally {
      _trashing = false;
    }
  }

  Future<void> _confirmTrashInner() async {
    final ok = await qConfirm(
      context,
      title: '移入回收站',
      content: '将「${widget.song.displayName}」移入回收站，可在回收站恢复。',
      confirm: '移入回收站',
      danger: true,
    );
    if (!ok || !mounted) return;
    // 删除清单先行保存并验证（D7），与主页批量删除同一入口。
    final ExportList pending;
    try {
      pending = await ExportListService.savePendingDelete([widget.song]);
    } catch (e) {
      AppLog.error('details pending delete list failed', e);
      if (mounted) qSnack(context, '删除清单保存失败，文件未动');
      return;
    }
    var backupMade = false;
    var deleted = false;
    try {
      final records = await TrashService.moveToTrash([widget.song.path]);
      if (records.isEmpty) {
        await ExportListService.cancelPendingDelete(pending.id);
        if (mounted) qSnack(context, '移入回收站失败，文件未动');
        return;
      }
      backupMade = true;
      final record = records.first;
      final result = await DeleteService.deleteTargets([
        DeleteTarget(
          path: widget.song.path,
          id: widget.song.id,
          size: record.size,
          mtimeMs: record.mtimeMs,
        ),
      ]);
      if (result.deleted.contains(widget.song.path)) {
        deleted = true;
        await ExportListService.finalizePendingDelete(pending.id, {
          widget.song.path,
        });
        // 列表立马消失：同步曲库/分组/计数与播放队列，不等重扫。
        widget.coordinator?.applyDeletion({widget.song.path}, 1);
        await PlayerService.instance.removePaths({widget.song.path});
        if (!mounted) return;
        Navigator.pop(context);
        widget.onTrashed?.call();
        return;
      }
      if (result.unknown.contains(widget.song.path)) {
        // 结果无法确认：备份与清单都保留，绝不回滚（D4）。
        await ExportListService.finalizePendingDelete(pending.id, {
          widget.song.path,
        });
        if (mounted) qSnack(context, '删除结果无法确认，回收站备份已保留');
        return;
      }
      await TrashService.discardRecords(records);
      await ExportListService.cancelPendingDelete(pending.id);
      if (mounted) {
        qSnack(context, result.cancelled.isNotEmpty ? '已取消，文件未动' : '删除失败，文件未动');
      }
    } catch (e) {
      AppLog.error('details trash failed', e);
      if (mounted) {
        qSnack(
          context,
          deleted
              ? '已移入回收站，后续处理没完成，请到回收站查看'
              : backupMade
              ? '删除没完成，结果无法确认，请到回收站查看'
              : '移入回收站失败，文件未动',
        );
      }
    }
  }

  Future<void> _openLyrico() async {
    if (_openingLyrico) return;
    _openingLyrico = true;
    try {
      await _openLyricoInner();
    } finally {
      _openingLyrico = false;
    }
  }

  Future<void> _openLyricoInner() async {
    late final LyricoEditResult result;
    try {
      result = await LyricoService.editSong(widget.song);
    } catch (e) {
      AppLog.error('details open lyrico failed', e);
      if (!mounted) return;
      qSnack(context, '打开 Lyrico 失败，原因不明，详情见诊断导出');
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
          try {
            await LyricoService.openUrl(LyricoService.releaseUrl);
          } catch (_) {
            if (mounted) qSnack(context, '打不开下载页面');
          }
        }
    }
  }
}
