import 'package:flutter/material.dart';

import '../models/song_file.dart';
import '../widgets/minimal_ui.dart';

/// 全部歌曲页：全库歌曲列表，可按标题/歌手/专辑搜索。
///
/// 主屏只列重复组，这里补一个全库入口。列表按歌手再按标题排序，
/// 点一首进详情页（与主屏同一个详情页，含试听/复制路径/Lyrico 编辑）。
class AllSongsScreen extends StatefulWidget {
  final List<SongFile> songs;
  final void Function(SongFile song) onTapSong;

  const AllSongsScreen({
    super.key,
    required this.songs,
    required this.onTapSong,
  });

  @override
  State<AllSongsScreen> createState() => _AllSongsScreenState();
}

class _AllSongsScreenState extends State<AllSongsScreen> {
  final _searchController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  /// 过滤后的列表：标题/歌手/专辑含查询词（不区分大小写），按歌手再按标题排。
  List<SongFile> _filtered() {
    final q = _query.trim().toLowerCase();
    final list = q.isEmpty
        ? widget.songs.toList()
        : widget.songs.where((s) {
            return s.title.toLowerCase().contains(q) ||
                s.artist.toLowerCase().contains(q) ||
                s.album.toLowerCase().contains(q);
          }).toList();
    list.sort((a, b) {
      final byArtist =
          a.artist.toLowerCase().compareTo(b.artist.toLowerCase());
      if (byArtist != 0) return byArtist;
      return a.title.toLowerCase().compareTo(b.title.toLowerCase());
    });
    return list;
  }

  String _fmtDuration(int ms) {
    final totalSec = (ms / 1000).round();
    final m = totalSec ~/ 60;
    final s = totalSec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final filtered = _filtered();
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            // 顶栏：返回 + 全部歌曲（与目录统计页同款）
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 16, 4),
              child: Row(
                children: [
                  MinimalIconButton(
                    icon: Icons.arrow_back_rounded,
                    tooltip: '返回',
                    size: 38,
                    iconSize: 19,
                    onPressed: () => Navigator.pop(context),
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    '全部歌曲',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 4,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    '共 ${widget.songs.length} 首',
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            // 搜索框：标题 / 歌手 / 专辑
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: TextField(
                controller: _searchController,
                decoration: InputDecoration(
                  hintText: '搜索标题 / 歌手 / 专辑',
                  prefixIcon: const Icon(Icons.search_rounded, size: 20),
                  suffixIcon: _query.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.clear_rounded, size: 20),
                          tooltip: '清除',
                          onPressed: () {
                            _searchController.clear();
                            setState(() => _query = '');
                          },
                        ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                ),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
            // 列表
            Expanded(
              child: filtered.isEmpty
                  ? Center(
                      child: Text(
                        _query.isEmpty ? '曲库为空' : '没有匹配的歌曲',
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                    )
                  : ListView.builder(
                      itemCount: filtered.length,
                      itemBuilder: (ctx, i) {
                        final s = filtered[i];
                        return ListTile(
                          title: Text(
                            s.title.isEmpty ? s.displayName : s.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text(
                            [
                              if (s.artist.isNotEmpty) s.artist,
                              if (s.album.isNotEmpty) s.album,
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Text(
                            '${_fmtDuration(s.durationMs)} · ${s.extension.toUpperCase()}',
                            style: TextStyle(
                              fontSize: 12,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                          onTap: () => widget.onTapSong(s),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
