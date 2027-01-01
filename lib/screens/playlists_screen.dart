import 'dart:io';

import 'package:flutter/material.dart';

import '../models/song_file.dart';
import '../services/player_service.dart';
import '../services/playlist_service.dart';
import '../services/scan_coordinator.dart';
import '../ui/qingling_ui.dart';
import '../widgets/add_to_playlist_sheet.dart';

/// 歌单页：我喜欢置顶 + 自建歌单列表，右上新建。
/// 点歌单进详情（播放全部/拖动排序/左滑移除/重命名/删除）。
class PlaylistsScreen extends StatelessWidget {
  const PlaylistsScreen({super.key, required this.coordinator});
  final ScanCoordinator coordinator;

  Future<void> _create(BuildContext context) async {
    final name = await showPlaylistNameDialog(
      context,
      title: '新建歌单',
      confirm: '新建',
    );
    if (name == null || !context.mounted) return;
    final created = await PlaylistService.create(name);
    if (!context.mounted) return;
    if (created == null) {
      qSnack(context, '新建歌单失败，未保存，请重试');
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlaylistDetailScreen(
          playlistId: created.id,
          coordinator: coordinator,
        ),
      ),
    );
  }

  Future<void> _rename(BuildContext context, Playlist p) async {
    final name = await showPlaylistNameDialog(
      context,
      title: '重命名歌单',
      initial: p.name,
      confirm: '保存',
    );
    if (name == null || name == p.name) return;
    final ok = await PlaylistService.rename(p.id, name);
    if (!ok && context.mounted) {
      qSnack(context, '重命名失败，未保存，请重试');
    }
  }

  Future<void> _delete(BuildContext context, Playlist p) async {
    final ok = await qConfirm(
      context,
      title: '删除歌单',
      content: '删除「${p.name}」？歌单里的歌曲文件不会被删除。',
      confirm: '删除',
      danger: true,
    );
    if (!ok) return;
    final deleted = await PlaylistService.delete(p.id);
    if (context.mounted) {
      qSnack(context, deleted ? '已删除「${p.name}」' : '删除歌单失败，未保存，请重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return QPage(
      title: '歌单',
      actions: [
        QIconButton(
          icon: QIcons.add,
          tooltip: '新建歌单',
          onTap: () => _create(context),
        ),
      ],
      child: ValueListenableBuilder<List<Playlist>>(
        valueListenable: PlaylistService.playlists,
        builder: (context, playlists, _) {
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
            children: [
              QCard(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                child: Column(
                  children: [
                    for (final p in playlists)
                      QRow(
                        // 在线歌单显示落盘封面（缺失借首曲），
                        // 本地歌单无封面 URL 时保持图标块。
                        leading: p.effectiveArtworkUrl != null
                            ? QArtworkCover(
                                artworkUrl: p.effectiveArtworkUrl,
                                size: 44,
                              )
                            : QIconTile(
                                p.isFavorites ? QIcons.heart : QIcons.playlist,
                              ),
                        title: p.name,
                        subtitle: '${p.entries.length} 首',
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (!p.isFavorites)
                              Builder(
                                builder: (btnContext) => GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () async {
                                    final action = await qShowMenu<String>(
                                      btnContext,
                                      items: const [
                                        QMenuItem('rename', '重命名'),
                                        QMenuItem(
                                          'delete',
                                          '删除歌单',
                                          danger: true,
                                        ),
                                      ],
                                    );
                                    if (!context.mounted) return;
                                    if (action == 'rename') {
                                      await _rename(context, p);
                                    } else if (action == 'delete') {
                                      await _delete(context, p);
                                    }
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                      vertical: 8,
                                    ),
                                    child: Icon(
                                      QIcons.moreVertical,
                                      size: 22,
                                      color: t.muted,
                                    ),
                                  ),
                                ),
                              ),
                            const QChevron(),
                          ],
                        ),
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => PlaylistDetailScreen(
                              playlistId: p.id,
                              coordinator: coordinator,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: QButton(
                  label: '新建歌单',
                  icon: QIcons.add,
                  secondary: true,
                  expand: true,
                  onTap: () => _create(context),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '在播放页或歌曲详情点心收藏到「我喜欢」；'
                '长按曲库歌曲进详情，可加入任意歌单。',
                style: t.caption,
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 歌单详情：播放全部、拖手柄排序、左滑移除、点歌播放。
/// 失效项（文件已删：不在曲库且文件不存在）灰显标「已失效」，
/// 不参与播放，可一键清理；曲库还没扫出歌时不判失效，防误删。
class PlaylistDetailScreen extends StatefulWidget {
  const PlaylistDetailScreen({
    super.key,
    required this.playlistId,
    required this.coordinator,
  });
  final String playlistId;
  final ScanCoordinator coordinator;

  @override
  State<PlaylistDetailScreen> createState() => _PlaylistDetailScreenState();
}

/// 纯逻辑：条目是否判失效。exists 为 null 表示异步 stat
/// 尚未确认——未知不判失效、不给清理（M26），确认缺失
/// 且曲库非空才判失效。
bool playlistEntryMissing({
  required bool inLibrary,
  required bool isOnline,
  required bool? exists,
  required bool libraryEmpty,
}) {
  if (inLibrary || isOnline) return false;
  if (exists == null || exists) return false;
  return !libraryEmpty;
}

class _PlaylistDetailScreenState extends State<PlaylistDetailScreen> {
  static const _rowHeight = 68.0;

  // 曲库 map 按 allSongs 身份缓存，不每帧重建全库（M26）
  List<SongFile>? _librarySource;
  Map<String, SongFile> _libraryCache = const {};
  // 文件存在性异步 stat 缓存 + 代次守卫防旧结果覆盖
  final _existsCache = <String, bool>{};
  final _existsPending = <String>{};
  int _existsGeneration = 0;

  Map<String, SongFile> _library() {
    final songs = widget.coordinator.allSongs;
    if (!identical(_librarySource, songs)) {
      _librarySource = songs;
      _libraryCache = {for (final s in songs) s.path: s};
      _existsCache.clear();
      _existsPending.clear();
      _existsGeneration++;
    }
    return _libraryCache;
  }

  void _scheduleExistsCheck(String path) {
    if (_existsCache.containsKey(path) || !_existsPending.add(path)) {
      return;
    }
    final generation = _existsGeneration;
    File(path)
        .exists()
        .then((exists) {
          if (!mounted || generation != _existsGeneration) return;
          _existsPending.remove(path);
          _existsCache[path] = exists;
          setState(() {});
        })
        .catchError((_) {
          if (!mounted || generation != _existsGeneration) return;
          _existsPending.remove(path);
          _existsCache[path] = false;
          setState(() {});
        });
  }

  @override
  void initState() {
    super.initState();
    widget.coordinator.addListener(_changed);
    // 打开旧歌单自愈补封面：借首曲封面 URL 落盘。
    PlaylistService.healArtworkUrl(widget.playlistId);
  }

  @override
  void dispose() {
    widget.coordinator.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// 条目解析结果：能播的歌曲对象（曲库优先、快照兜底）与是否失效。
  ({SongFile? song, bool missing, bool unverifiedMissing}) _resolve(
    PlaylistEntry entry,
    Map<String, SongFile> library,
  ) {
    final inLibrary = library[entry.path];
    if (inLibrary != null) {
      return (song: inLibrary, missing: false, unverifiedMissing: false);
    }
    if (entry.isOnline) {
      return (
        song: entry.toSongFile(),
        missing: false,
        unverifiedMissing: false,
      );
    }
    // 异步 stat（M26）：build 里不再 existsSync 卡帧；
    // 未确认前按快照可播、不判失效，确认缺失后才标失效。
    final exists = _existsCache[entry.path];
    if (exists == null) {
      _scheduleExistsCheck(entry.path);
      return (
        song: entry.toSongFile(),
        missing: false,
        unverifiedMissing: false,
      );
    }
    if (exists) {
      return (
        song: entry.toSongFile(),
        missing: false,
        unverifiedMissing: false,
      );
    }
    // 曲库为空可能只是还没扫完，不判失效、不给清理，免得误删收藏。
    final missing = playlistEntryMissing(
      inLibrary: false,
      isOnline: false,
      exists: exists,
      libraryEmpty: library.isEmpty,
    );
    // 文件确认不在、但曲库为空未判失效：单独标记，文案只说
    // 未扫描待确认，不再提示可清理（此时没有清理入口）。
    return (song: null, missing: missing, unverifiedMissing: !missing);
  }

  Future<void> _playAll(List<SongFile> valid) async {
    if (valid.isEmpty) {
      qSnack(context, '没有可播放的歌曲');
      return;
    }
    try {
      await PlayerService.instance.playQueue(valid, 0);
    } catch (_) {
      if (mounted) qSnack(context, '无法播放');
    }
  }

  Future<void> _playAt(List<SongFile> valid, int index) async {
    try {
      await PlayerService.instance.playQueue(valid, index);
    } catch (_) {
      if (mounted) qSnack(context, '无法播放这首歌');
    }
  }

  Future<void> _prune(Playlist playlist, Set<String> missingPaths) async {
    final ok = await qConfirm(
      context,
      title: '清理失效歌曲',
      content: '从「${playlist.name}」移除 ${missingPaths.length} 首已失效的歌曲？',
      confirm: '清理',
      danger: true,
    );
    if (!ok) return;
    final removed = await PlaylistService.pruneMissing(
      playlist.id,
      (e) => missingPaths.contains(e.path),
    );
    if (mounted) {
      qSnack(context, removed > 0 ? '已清理 $removed 首失效歌曲' : '清理失败，未保存，请重试');
    }
  }

  Future<void> _rename(Playlist p) async {
    final name = await showPlaylistNameDialog(
      context,
      title: '重命名歌单',
      initial: p.name,
      confirm: '保存',
    );
    if (name == null || name == p.name) return;
    final ok = await PlaylistService.rename(p.id, name);
    if (!ok && mounted) qSnack(context, '重命名失败，未保存，请重试');
  }

  Future<void> _delete(Playlist p) async {
    final ok = await qConfirm(
      context,
      title: '删除歌单',
      content: '删除「${p.name}」？歌单里的歌曲文件不会被删除。',
      confirm: '删除',
      danger: true,
    );
    if (!ok || !mounted) return;
    final deleted = await PlaylistService.delete(p.id);
    if (!mounted) return;
    if (deleted) {
      Navigator.pop(context);
    } else {
      qSnack(context, '删除歌单失败，未保存，请重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return ValueListenableBuilder<List<Playlist>>(
      valueListenable: PlaylistService.playlists,
      builder: (context, playlists, _) {
        final playlist = PlaylistService.byId(widget.playlistId);
        if (playlist == null) {
          return const QPage(
            title: '歌单',
            child: QEmpty('歌单已删除', icon: QIcons.playlist),
          );
        }
        final library = _library();
        final resolved = [
          for (final e in playlist.entries) _resolve(e, library),
        ];
        final validSongs = [
          for (final r in resolved)
            if (r.song != null) r.song!,
        ];
        final missingPaths = {
          for (var i = 0; i < playlist.entries.length; i++)
            if (resolved[i].missing) playlist.entries[i].path,
        };
        return QPage(
          title: playlist.name,
          actions: [
            // 无可用菜单项（我喜欢且无失效歌）不显示三点，
            // 不弹空白菜单。
            if (!playlist.isFavorites || missingPaths.isNotEmpty)
              Builder(
                builder: (btnContext) => QIconButton(
                  icon: QIcons.more,
                  tooltip: '歌单操作',
                  onTap: () async {
                    final action = await qShowMenu<String>(
                      btnContext,
                      items: [
                        if (!playlist.isFavorites)
                          const QMenuItem('rename', '重命名'),
                        if (missingPaths.isNotEmpty)
                          QMenuItem('prune', '清理失效歌曲（${missingPaths.length}）'),
                        if (!playlist.isFavorites)
                          const QMenuItem('delete', '删除歌单', danger: true),
                      ],
                    );
                    if (!context.mounted) return;
                    switch (action) {
                      case 'rename':
                        await _rename(playlist);
                      case 'prune':
                        await _prune(playlist, missingPaths);
                      case 'delete':
                        await _delete(playlist);
                    }
                  },
                ),
              ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                child: Row(
                  children: [
                    QIconTile(
                      playlist.isFavorites ? QIcons.heart : QIcons.playlist,
                      size: 52,
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${playlist.entries.length} 首'
                            '${missingPaths.isEmpty ? '' : ' · ${missingPaths.length} 首已失效'}',
                            style: t.rowTitle,
                          ),
                          const SizedBox(height: 3),
                          Text('拖手柄排序 · 左滑移除', style: t.caption),
                        ],
                      ),
                    ),
                    QButton(
                      label: '播放全部',
                      icon: QIcons.play,
                      compact: true,
                      onTap: validSongs.isEmpty
                          ? null
                          : () => _playAll(validSongs),
                    ),
                  ],
                ),
              ),
              if (missingPaths.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                  child: QCard(
                    padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
                    child: Row(
                      children: [
                        Icon(QIcons.warning, size: 20, color: t.danger),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            '${missingPaths.length} 首歌曲文件已不存在',
                            style: t.rowTitle,
                          ),
                        ),
                        QButton(
                          label: '清理',
                          compact: true,
                          secondary: true,
                          onTap: () => _prune(playlist, missingPaths),
                        ),
                      ],
                    ),
                  ),
                ),
              Expanded(
                child: playlist.entries.isEmpty
                    ? QEmpty(
                        playlist.isFavorites ? '还没有收藏' : '歌单是空的',
                        icon: playlist.isFavorites
                            ? QIcons.heart
                            : QIcons.playlist,
                      )
                    : ListenableBuilder(
                        listenable: PlayerService.instance,
                        builder: (context, _) => ReorderableListView.builder(
                          buildDefaultDragHandles: false,
                          padding: const EdgeInsets.fromLTRB(10, 0, 10, 32),
                          itemCount: playlist.entries.length,
                          onReorderItem: (oldIndex, newIndex) async {
                            if (oldIndex == newIndex) return;
                            final ok = await PlaylistService.reorder(
                              playlist.id,
                              oldIndex,
                              newIndex,
                            );
                            if (!ok && context.mounted) {
                              qSnack(context, '排序保存失败，已恢复原顺序');
                            }
                          },
                          proxyDecorator: (child, _, _) => Material(
                            color: t.card,
                            elevation: 8,
                            shadowColor: Colors.black.withValues(
                              alpha: t.dark ? 0.4 : 0.18,
                            ),
                            borderRadius: BorderRadius.circular(
                              QTokens.rowRadius,
                            ),
                            child: child,
                          ),
                          itemBuilder: (context, i) => _row(
                            context,
                            playlist,
                            i,
                            resolved[i],
                            validSongs,
                            t,
                          ),
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _row(
    BuildContext context,
    Playlist playlist,
    int i,
    ({SongFile? song, bool missing, bool unverifiedMissing}) resolved,
    List<SongFile> validSongs,
    QTokens t,
  ) {
    final entry = playlist.entries[i];
    final song = resolved.song;
    final missing = resolved.missing;
    final player = PlayerService.instance;
    final isCurrent = song != null && player.current?.path == song.path;
    return Dismissible(
      key: ValueKey('playlist-${playlist.id}-${entry.path}'),
      direction: DismissDirection.endToStart,
      background: Container(
        height: _rowHeight,
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        decoration: BoxDecoration(
          color: t.danger,
          borderRadius: BorderRadius.circular(QTokens.rowRadius),
        ),
        child: const Icon(QIcons.delete, color: Colors.white, size: 22),
      ),
      // 先落盘移除再放行滑动消失；失败保留该行并提示，
      // 不出现行已消失、重启又回来的假移除。
      confirmDismiss: (_) async {
        final removed = await PlaylistService.removeSong(
          playlist.id,
          entry.path,
        );
        if (context.mounted) {
          qSnack(context, removed ? '已从「${playlist.name}」移出' : '移出失败，未保存，请重试');
        }
        return removed;
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          if (resolved.unverifiedMissing) {
            qSnack(context, '曲库尚未扫描，扫描后才能确认这首歌是否失效');
            return;
          }
          if (missing || song == null) {
            qSnack(context, '这首歌文件已不存在，可清理失效歌曲');
            return;
          }
          _playAt(
            validSongs,
            validSongs.indexWhere((s) => s.path == song.path),
          );
        },
        child: Container(
          height: _rowHeight,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: isCurrent ? t.accentSofter : Colors.transparent,
            borderRadius: BorderRadius.circular(QTokens.rowRadius),
          ),
          child: Row(
            children: [
              Opacity(
                opacity: missing ? 0.45 : 1,
                child: song != null
                    ? QSongCover(song: song, size: 46)
                    : const QCover(size: 46),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.displayTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: t.rowTitle.copyWith(
                        color: missing
                            ? t.muted
                            : isCurrent
                            ? t.primary
                            : t.text,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      missing
                          ? '已失效 · ${entry.path}'
                          : resolved.unverifiedMissing
                          ? '曲库未扫描，暂无法确认 · ${entry.path}'
                          : entry.subtitle.isEmpty
                          ? entry.path
                          : entry.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: t.rowSub,
                    ),
                  ],
                ),
              ),
              if (missing) ...[const QBadge('已失效'), const SizedBox(width: 6)],
              if (resolved.unverifiedMissing) ...[
                const QBadge('待确认'),
                const SizedBox(width: 6),
              ],
              if (isCurrent && player.playing) ...[
                const QEqBars(),
                const SizedBox(width: 2),
              ],
              ReorderableDragStartListener(
                index: i,
                child: Semantics(
                  label: '拖动排序',
                  child: SizedBox(
                    width: 40,
                    height: _rowHeight,
                    child: Icon(QIcons.dragHandle, size: 20, color: t.muted),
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
