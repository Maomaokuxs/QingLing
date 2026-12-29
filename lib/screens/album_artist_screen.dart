import 'package:flutter/material.dart';

import '../models/song_file.dart';
import '../services/pinyin_initial.dart';
import '../services/player_service.dart';
import '../services/search_service.dart';
import '../ui/qingling_ui.dart';

/// 专辑/艺术家集成浏览（按 mock）：歌单栏入口进整页列表，
/// 按名称首字母排序，点专辑/艺术家进其歌曲页（堆叠滑入），
/// 可播放全部、点歌以该组为队列播放。
class AlbumArtistScreen extends StatelessWidget {
  const AlbumArtistScreen({
    super.key,
    required this.isAlbum,
    required this.songs,
  });
  final bool isAlbum;
  final List<SongFile> songs;

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final groups = SearchService.allGroups(songs, isAlbum: isAlbum)
      ..sort((a, b) {
        final byInitial = nameInitial(a.name).compareTo(nameInitial(b.name));
        return byInitial != 0
            ? byInitial
            : a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    return QPage(
      title: isAlbum ? '专辑' : '艺术家',
      child: groups.isEmpty
          ? QEmpty(
              isAlbum ? '还没有专辑信息' : '还没有艺术家信息',
              icon: isAlbum ? QIcons.album : QIcons.artist,
            )
          : ListView.builder(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
              itemCount: groups.length,
              itemBuilder: (ctx, i) {
                final g = groups[i];
                final subtitle = isAlbum
                    ? [
                        if (g.songs.first.artist.isNotEmpty)
                          g.songs.first.artist,
                        '${g.songs.length} 首',
                      ].join(' · ')
                    : '${g.songs.length} 首';
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => Navigator.push(
                    ctx,
                    QSlidePageRoute(
                      builder: (_) => _GroupSongsScreen(group: g),
                    ),
                  ),
                  child: Container(
                    height: 68,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        if (isAlbum)
                          QSongCover(song: g.songs.first, size: 52)
                        else
                          Container(
                            width: 52,
                            height: 52,
                            decoration: BoxDecoration(
                              color: t.accentSofter,
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              QIcons.artist,
                              size: 26,
                              color: t.primary,
                            ),
                          ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                g.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w700,
                                  color: t.text,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 13, color: t.muted),
                              ),
                            ],
                          ),
                        ),
                        Icon(QIcons.chevronRight, size: 20, color: t.muted),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }
}

class _GroupSongsScreen extends StatelessWidget {
  const _GroupSongsScreen({required this.group});
  final SearchGroup group;

  String _nameOf(SongFile s) => s.title.isEmpty ? s.displayName : s.title;

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final songs = [...group.songs]
      ..sort(
        (a, b) => _nameOf(a).toLowerCase().compareTo(_nameOf(b).toLowerCase()),
      );
    final player = PlayerService.instance;
    return QPage(
      title: group.name,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
            child: Row(
              children: [
                Text(
                  '${group.isAlbum ? '专辑' : '艺术家'} · ${songs.length} 首',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: t.muted,
                  ),
                ),
                const Spacer(),
                if (songs.isNotEmpty)
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () async {
                      try {
                        await player.playQueue(songs, 0);
                      } catch (_) {
                        if (context.mounted) qSnack(context, '无法播放');
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 9,
                      ),
                      decoration: BoxDecoration(
                        color: t.accentSofter,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(QIcons.play, size: 16, color: t.primary),
                          const SizedBox(width: 4),
                          Text(
                            '播放全部',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                              color: t.primary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: ListenableBuilder(
              listenable: player,
              builder: (context, _) => ListView.builder(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 32),
                itemCount: songs.length,
                itemBuilder: (ctx, i) {
                  final s = songs[i];
                  final isCurrent = player.current?.path == s.path;
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () async {
                      try {
                        await player.playQueue(songs, i);
                      } catch (_) {
                        if (ctx.mounted) qSnack(ctx, '无法播放这首歌');
                      }
                    },
                    child: Container(
                      height: 60,
                      padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
                      decoration: BoxDecoration(
                        color: isCurrent ? t.accentSofter : Colors.transparent,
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
                                    fontSize: 17,
                                    fontWeight: FontWeight.w700,
                                    color: isCurrent ? t.primary : t.text,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  [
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
                          if (isCurrent && player.playing) const QEqBars(),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}
