import 'package:flutter/material.dart';

import '../models/song_file.dart';
import '../services/playlist_service.dart';
import '../ui/qingling_ui.dart';

/// 歌单命名弹窗（新建/重命名共用）：返回输入的名字，
/// 取消或名字为空返回 null。QDialog + 胶囊输入框，与搜索框同款。
Future<String?> showPlaylistNameDialog(
  BuildContext context, {
  required String title,
  String initial = '',
  String confirm = '确定',
}) async {
  final controller = TextEditingController(text: initial);
  final t = QTokens.of(context);
  final result = await showDialog<String>(
    context: context,
    builder: (c) => QDialog(
      title: Text(title),
      content: Container(
        decoration: BoxDecoration(
          color: t.page,
          borderRadius: BorderRadius.circular(999),
        ),
        child: TextField(
          controller: controller,
          autofocus: true,
          maxLength: PlaylistService.maxNameLength,
          textInputAction: TextInputAction.done,
          style: TextStyle(fontSize: 15, color: t.text),
          decoration: InputDecoration(
            hintText: '歌单名称',
            hintStyle: TextStyle(fontSize: 15, color: t.muted),
            border: InputBorder.none,
            counterText: '',
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 18,
              vertical: 14,
            ),
          ),
          onSubmitted: (v) => Navigator.pop(c, v),
        ),
      ),
      actions: [
        QButton(label: '取消', secondary: true, onTap: () => Navigator.pop(c)),
        QButton(label: confirm, onTap: () => Navigator.pop(c, controller.text)),
      ],
    ),
  );
  // 退出动画结束后再释放输入控制器。
  Future<void>.delayed(const Duration(milliseconds: 350), controller.dispose);
  final clean = result?.trim();
  return (clean == null || clean.isEmpty) ? null : clean;
}

/// 加入歌单底部弹层：列出我喜欢与全部自建歌单，
/// 点行加入/移出切换（已在歌单里的打勾），底部可新建歌单并直接加入。
/// 长按歌曲仍进详情（不破坏现有手感），从详情的「加入歌单」进这里。
Future<void> showAddToPlaylistSheet(BuildContext context, SongFile song) {
  return showQSheet<void>(
    context,
    isScrollControlled: true,
    draggable: true,
    builder: (_) => _AddToPlaylistSheet(song: song),
  );
}

class _AddToPlaylistSheet extends StatefulWidget {
  const _AddToPlaylistSheet({required this.song});
  final SongFile song;

  @override
  State<_AddToPlaylistSheet> createState() => _AddToPlaylistSheetState();
}

class _AddToPlaylistSheetState extends State<_AddToPlaylistSheet> {
  bool _creating = false;
  final _toggling = <String>{};

  SongFile get song => widget.song;

  Future<void> _createAndAdd(BuildContext context) async {
    if (_creating) return;
    _creating = true;
    try {
      await _createAndAddInner(context);
    } catch (_) {
      if (context.mounted) qSnack(context, '新建歌单失败');
    } finally {
      _creating = false;
    }
  }

  Future<void> _createAndAddInner(BuildContext context) async {
    final name = await showPlaylistNameDialog(
      context,
      title: '新建歌单',
      confirm: '新建并加入',
    );
    if (name == null || !context.mounted) return;
    final created = await PlaylistService.create(name);
    if (!context.mounted) return;
    if (created == null) {
      qSnack(context, '新建歌单失败，未保存，请重试');
      return;
    }
    final added = await PlaylistService.addSong(created.id, song);
    if (!context.mounted) return;
    if (added) {
      qSnack(context, '已加入「${created.name}」');
      Navigator.pop(context);
    } else {
      // 歌单已建但歌没加进去：留在弹层，用户可点新歌单重试。
      qSnack(context, '歌单已新建，但歌曲未加入，请重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return QSheet(
      title: '加入歌单',
      child: ValueListenableBuilder<List<Playlist>>(
        valueListenable: PlaylistService.playlists,
        builder: (context, playlists, _) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                song.title.isEmpty ? song.displayName : song.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: t.caption,
              ),
              const SizedBox(height: 10),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final p in playlists)
                      QRow(
                        leading: QIconTile(
                          p.isFavorites ? QIcons.heart : QIcons.playlist,
                        ),
                        title: p.name,
                        subtitle: '${p.entries.length} 首',
                        selected: p.contains(song.path),
                        trailing: p.contains(song.path)
                            ? Icon(QIcons.check, size: 20, color: t.primary)
                            : null,
                        onTap: () async {
                          if (!_toggling.add(p.id)) return;
                          try {
                            final result = await PlaylistService.toggleSong(
                              p.id,
                              song,
                            );
                            if (context.mounted) {
                              qSnack(
                                context,
                                switch (result) {
                                  PlaylistToggleResult.added =>
                                    '已加入「${p.name}」',
                                  PlaylistToggleResult.removed =>
                                    '已从「${p.name}」移出',
                                  PlaylistToggleResult.failed =>
                                    '操作失败，未保存，请重试',
                                },
                              );
                            }
                          } catch (_) {
                            if (context.mounted) {
                              qSnack(context, '操作失败，请重试');
                            }
                          } finally {
                            _toggling.remove(p.id);
                          }
                        },
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: QButton(
                  label: '新建歌单',
                  icon: QIcons.add,
                  secondary: true,
                  expand: true,
                  onTap: () => _createAndAdd(context),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
