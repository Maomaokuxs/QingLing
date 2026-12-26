import 'package:flutter/material.dart';

import '../models/song_file.dart';
import '../ui/qingling_ui.dart';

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
      final byArtist = a.artist.toLowerCase().compareTo(b.artist.toLowerCase());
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
    final filtered = _filtered();
    return QPage(
      title: '全部歌曲',
      actions: [
        Text('共 ${widget.songs.length} 首', style: QTokens.of(context).caption),
      ],
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
        child: Column(
          children: [
            QSearch(
              hint: '搜索歌曲、歌手、专辑',
              controller: _searchController,
              onChanged: (v) => setState(() => _query = v),
            ),
            const SizedBox(height: 14),
            Expanded(
              child: QCard(
                child: filtered.isEmpty
                    ? QEmpty(_query.isEmpty ? '曲库为空' : '没有匹配的歌曲')
                    : ListView.builder(
                        itemCount: filtered.length,
                        itemBuilder: (ctx, i) {
                          final s = filtered[i];
                          return QRow(
                            leading: QCover(seed: s.path.hashCode),
                            title: s.title.isEmpty ? s.displayName : s.title,
                            subtitle: [
                              if (s.artist.isNotEmpty) s.artist,
                              if (s.album.isNotEmpty) s.album,
                            ].join(' · '),
                            trailing: QBadge(
                              '${_fmtDuration(s.durationMs)} · ${s.extension.toUpperCase()}',
                            ),
                            onTap: () => widget.onTapSong(s),
                          );
                        },
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
