import 'package:flutter/material.dart';

import '../models/song_file.dart';
import '../services/pinyin_initial.dart';
import '../services/playlist_service.dart';
import '../services/search_service.dart';
import '../ui/qingling_ui.dart';

/// 歌单添加歌曲选歌弹层（仅自建歌单用：「全部歌曲」没有
/// 添加功能，「我喜欢」走收藏逻辑）：从全曲库多选加入，
/// 可按歌名/歌手/专辑/拼音首字母过滤，已在歌单里的
/// 显示已加入且不可再选。返回实际新加首数，取消返回 null。
Future<int?> showAddSongsToPlaylistSheet(
  BuildContext context, {
  required Playlist playlist,
  required List<SongFile> allSongs,
}) {
  return showQSheet<int>(
    context,
    isScrollControlled: true,
    draggable: true,
    builder: (_) => _AddSongsSheet(playlist: playlist, allSongs: allSongs),
  );
}

class _AddSongsSheet extends StatefulWidget {
  const _AddSongsSheet({required this.playlist, required this.allSongs});
  final Playlist playlist;
  final List<SongFile> allSongs;

  @override
  State<_AddSongsSheet> createState() => _AddSongsSheetState();
}

class _AddSongsSheetState extends State<_AddSongsSheet> {
  final _searchController = TextEditingController();
  String _query = '';
  final Set<String> _selected = {};
  bool _saving = false;

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  String _nameOf(SongFile s) => s.title.isEmpty ? s.displayName : s.title;

  // 按名称排序（分类序 0、A-Z、#，同分类名称序），与曲库
  // 一致；只排一次并缓存，搜索结果也按名称排。
  late final List<SongFile> _sorted = _sortByName(widget.allSongs);
  String? _visibleQuery;
  List<SongFile>? _visibleCache;

  List<SongFile> _sortByName(List<SongFile> songs) {
    final keys = {
      for (final s in songs)
        s: (nameInitialRank(nameInitial(_nameOf(s))), _nameOf(s).toLowerCase()),
    };
    return [...songs]..sort((a, b) {
      final ka = keys[a]!;
      final kb = keys[b]!;
      final byInitial = ka.$1.compareTo(kb.$1);
      if (byInitial != 0) return byInitial;
      final byName = ka.$2.compareTo(kb.$2);
      return byName != 0 ? byName : a.path.compareTo(b.path);
    });
  }

  List<SongFile> get _visible {
    final q = _query.trim();
    if (q.isEmpty) return _sorted;
    if (_visibleQuery == q && _visibleCache != null) return _visibleCache!;
    _visibleQuery = q;
    return _visibleCache = _sortByName(
      SearchService.search(widget.allSongs, q).songs,
    );
  }

  Future<void> _confirm() async {
    if (_selected.isEmpty || _saving) return;
    setState(() => _saving = true);
    try {
      final byPath = {for (final s in widget.allSongs) s.path: s};
      final songs = [
        for (final path in _selected)
          if (byPath[path] != null) byPath[path]!,
      ];
      // 先按当前歌单算真正的新歌：addSongs 返回 0 既可能是
      // 全已在歌单里，也可能是落盘失败，两者提示不同。
      final current = PlaylistService.byId(widget.playlist.id);
      final fresh = [
        for (final s in songs)
          if (!(current?.contains(s.path) ?? false)) s,
      ];
      if (fresh.isEmpty) {
        if (!mounted) return;
        qSnack(context, '所选歌曲已在歌单里');
        Navigator.pop(context, 0);
        return;
      }
      final added = await PlaylistService.addSongs(widget.playlist.id, fresh);
      if (!mounted) return;
      if (added == 0) {
        // 有待加歌曲却一首没加：落盘失败或歌单已删，
        // 留在弹层保留选择，不报已添加 0 首。
        qSnack(context, '添加失败，未保存，请重试');
        return;
      }
      qSnack(context, '已添加 $added 首到「${widget.playlist.name}」');
      Navigator.pop(context, added);
    } catch (_) {
      if (mounted) qSnack(context, '添加失败，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final visible = _visible;
    final inPlaylist = {for (final e in widget.playlist.entries) e.path};
    final selectable = [
      for (final s in visible)
        if (!inPlaylist.contains(s.path)) s,
    ];
    final allVisibleSelected =
        selectable.isNotEmpty &&
        selectable.every((s) => _selected.contains(s.path));
    return QSheet(
      title: '添加歌曲到「${widget.playlist.name}」',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            decoration: BoxDecoration(
              color: t.page,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Row(
              children: [
                const SizedBox(width: 14),
                Icon(QIcons.search, size: 20, color: t.muted),
                const SizedBox(width: 6),
                Expanded(
                  child: TextField(
                    controller: _searchController,
                    textInputAction: TextInputAction.search,
                    onChanged: (v) => setState(() => _query = v),
                    style: TextStyle(fontSize: 15, color: t.text),
                    decoration: InputDecoration(
                      hintText: '搜索歌曲、歌手、专辑',
                      hintStyle: TextStyle(fontSize: 14, color: t.muted),
                      border: InputBorder.none,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
                if (_query.isNotEmpty)
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      _searchController.clear();
                      setState(() => _query = '');
                    },
                    child: Padding(
                      padding: const EdgeInsets.all(10),
                      child: Icon(QIcons.delete, size: 18, color: t.muted),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Text(
                '已选 ${_selected.length} 首',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: t.muted,
                ),
              ),
              const Spacer(),
              if (selectable.isNotEmpty)
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() {
                    if (allVisibleSelected) {
                      _selected.removeAll(selectable.map((s) => s.path));
                    } else {
                      _selected.addAll(selectable.map((s) => s.path));
                    }
                  }),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    child: Text(
                      allVisibleSelected ? '取消全选' : '全选当前结果',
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
          const SizedBox(height: 6),
          Flexible(
            child: visible.isEmpty
                ? SizedBox(
                    height: 180,
                    child: QEmpty(
                      widget.allSongs.isEmpty ? '曲库为空' : '没有匹配的歌曲',
                      icon: QIcons.search,
                    ),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: visible.length,
                    itemBuilder: (ctx, i) {
                      final s = visible[i];
                      final already = inPlaylist.contains(s.path);
                      final checked = already || _selected.contains(s.path);
                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: already
                            ? null
                            : () => setState(() {
                                if (!_selected.remove(s.path)) {
                                  _selected.add(s.path);
                                }
                              }),
                        child: Container(
                          height: 60,
                          padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
                          decoration: BoxDecoration(
                            color: checked && !already
                                ? t.accentSofter
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(18),
                          ),
                          child: Row(
                            children: [
                              QSongCover(song: s, size: 44),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      _nameOf(s),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.w700,
                                        color: already ? t.muted : t.text,
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      already
                                          ? '已在歌单里'
                                          : [
                                              if (s.artist.isNotEmpty) s.artist,
                                              if (s.album.isNotEmpty) s.album,
                                            ].join(' · '),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: t.muted,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              Container(
                                width: 26,
                                height: 26,
                                decoration: BoxDecoration(
                                  color: checked
                                      ? (already ? t.muted : t.primary)
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(
                                    color: checked
                                        ? Colors.transparent
                                        : t.divider,
                                    width: 1.6,
                                  ),
                                ),
                                child: checked
                                    ? const Icon(
                                        QIcons.check,
                                        size: 17,
                                        color: Colors.white,
                                      )
                                    : null,
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
          const SizedBox(height: 14),
          QButton(
            label: _selected.isEmpty ? '选择歌曲后添加' : '添加 ${_selected.length} 首',
            icon: QIcons.add,
            expand: true,
            onTap: (_selected.isEmpty || _saving) ? null : _confirm,
          ),
        ],
      ),
    );
  }
}
