import 'package:flutter/material.dart';

import '../models/song_file.dart';
import '../services/player_service.dart';
import '../ui/qingling_ui.dart';

/// 播放队列底部弹层：当前歌高亮且打开时滚到可见处（置顶行），
/// 拖右侧手柄排序、左滑移除、长按设为下一首、点歌跳转播放；
/// 下滑拖拽柄或点空白收回（showQSheet 默认行为）。
/// 全部操作直达 PlayerService，同步作用于 just_audio 队列。
Future<void> showPlayQueueSheet(BuildContext context) {
  return showQSheet<void>(
    context,
    isScrollControlled: true,
    draggable: true,
    builder: (_) => const _PlayQueueSheet(),
  );
}

class _PlayQueueSheet extends StatefulWidget {
  const _PlayQueueSheet();

  @override
  State<_PlayQueueSheet> createState() => _PlayQueueSheetState();
}

class _PlayQueueSheetState extends State<_PlayQueueSheet> {
  static const _rowHeight = 68.0;

  /// 拖拽中冻结列表快照：播放进度每 400ms 通知重建，
  /// 拖拽中途重建会让被拖行脱手提前落位；冻结到松手后
  /// 再同步真实队列。被拖行全程跟手、其余行平滑让位
  /// 由 ReorderableListView 本体动画完成。
  bool _dragging = false;
  List<SongFile>? _frozenSongs;
  int _frozenIndex = -1;

  /// 整表缓存：播放进度每 400ms 通知一次，队列/当前曲/
  /// 播放态/模式没变时直接返回同一棵子树，几千首的列表
  /// 不跟着进度反复重建（展开卡、拖拽卡的主因之一）。
  Object? _sheetKey;
  Widget? _sheetCache;

  late final ScrollController _scroll = ScrollController(
    // 打开即定位当前歌为首行；超出可滚范围时由滚动位置钳制。
    initialScrollOffset:
        PlayerService.instance.index.clamp(0, 1 << 30) * _rowHeight,
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _onTapSong(int i) async {
    await PlayerService.instance.jumpTo(i);
    if (mounted) Navigator.pop(context);
  }

  Future<void> _onLongPressSong(int i) async {
    final player = PlayerService.instance;
    if (i == player.index || i == player.index + 1) return;
    await player.playNextInQueue(i);
    // 反馈靠行移动 +「下一首」徽章，弹层内不叠提示条。
  }

  @override
  Widget build(BuildContext context) {
    final player = PlayerService.instance;
    final t = QTokens.of(context);
    return QSheet(
      child: ListenableBuilder(
        listenable: player,
        builder: (context, _) {
          final songs = _dragging && _frozenSongs != null
              ? _frozenSongs!
              : player.songs;
          final height = MediaQuery.sizeOf(context).height * 0.62;
          final key = (
            identityHashCode(songs),
            songs.length,
            player.index,
            player.playing,
            player.mode,
            _dragging,
            _frozenIndex,
            height,
            t.dark,
            QTokens.accent,
          );
          if (_sheetKey == key && _sheetCache != null) {
            return _sheetCache!;
          }
          final sheet = Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text('播放队列', style: t.titleMd),
                  const SizedBox(width: 8),
                  if (songs.isNotEmpty) QBadge('${songs.length} 首'),
                  const Spacer(),
                  Text(player.mode.label, style: t.caption),
                ],
              ),
              const SizedBox(height: 6),
              Text('拖手柄排序 · 左滑移除 · 长按设为下一首', style: t.caption),
              const SizedBox(height: 10),
              if (songs.isEmpty)
                SizedBox(
                  height: height * 0.5,
                  child: const QEmpty('队列已空', icon: QIcons.queue),
                )
              else
                Flexible(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: height),
                    child: ReorderableListView.builder(
                      scrollController: _scroll,
                      buildDefaultDragHandles: false,
                      itemCount: songs.length,
                      // 定高懒加载：行高固定后定位当前曲是
                      // O(1) 偏移，只建可见行加前后各 4 行；
                      // 此前无 itemExtent，initialScrollOffset
                      // 定位要逐行量高，歌多时展开直接卡住。
                      itemExtent: _rowHeight,
                      scrollCacheExtent: const ScrollCacheExtent.pixels(
                        _rowHeight * 4,
                      ),
                      // onReorderItem 的 newIndex 已按移除旧项调整，
                      // 即移动后的最终索引，与 moveInQueue 口径一致。
                      onReorderStart: (_) {
                        _frozenSongs = player.songs;
                        _frozenIndex = player.index;
                        setState(() => _dragging = true);
                      },
                      onReorderItem: (oldIndex, newIndex) =>
                          player.moveInQueue(oldIndex, newIndex),
                      onReorderEnd: (_) {
                        // 等落位动画与队列同步通知过后再解冻，
                        // 避免松手瞬间列表跳变。
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted) {
                            setState(() {
                              _dragging = false;
                              _frozenSongs = null;
                            });
                          }
                        });
                      },
                      // 拖拽代理固定缩放与阴影，不逐帧动画
                      // elevation/缩放，拖动不卡。
                      proxyDecorator: (child, _, _) => Transform.scale(
                        scale: 1.02,
                        child: Material(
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
                      ),
                      itemBuilder: (context, i) => RepaintBoundary(
                        key: ValueKey('queue-${songs[i].path}'),
                        child: _row(context, songs[i], i, player, t),
                      ),
                    ),
                  ),
                ),
            ],
          );
          _sheetKey = key;
          _sheetCache = sheet;
          return sheet;
        },
      ),
    );
  }

  Widget _row(
    BuildContext context,
    SongFile song,
    int i,
    PlayerService player,
    QTokens t,
  ) {
    final curIndex = _dragging ? _frozenIndex : player.index;
    final isCurrent = i == curIndex;
    final isNext =
        (player.mode == PlayMode.sequential ||
            player.mode == PlayMode.repeatAll) &&
        i == curIndex + 1;
    return Dismissible(
      key: ValueKey('queue-${song.path}'),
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
      onDismissed: (_) => player.removeFromQueue(i),
      // 点按/长按只覆盖内容区，拖手柄在手势区外：此前手柄
      // 嵌在长按手势里，拖动中停顿会触发长按设为下一首，
      // 列表在手下重排、被拖行脱手自动落位。
      child: Container(
        height: _rowHeight,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: isCurrent ? t.accentSofter : Colors.transparent,
          borderRadius: BorderRadius.circular(QTokens.rowRadius),
        ),
        child: Row(
          children: [
            Expanded(
              child: GestureDetector(
                onTap: () => _onTapSong(i),
                onLongPress: () => _onLongPressSong(i),
                behavior: HitTestBehavior.opaque,
                child: Row(
                  children: [
                    QSongCover(song: song, size: 46),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            song.title.isEmpty ? song.displayName : song.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: t.rowTitle.copyWith(
                              color: isCurrent ? t.primary : t.text,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            song.artist.isEmpty ? song.album : song.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: t.rowSub,
                          ),
                        ],
                      ),
                    ),
                    if (isNext) ...[
                      const QBadge('下一首'),
                      const SizedBox(width: 6),
                    ],
                    if (isCurrent) ...[
                      if (player.playing)
                        const QEqBars()
                      else
                        Icon(QIcons.pause, size: 18, color: t.primary),
                      const SizedBox(width: 2),
                    ],
                  ],
                ),
              ),
            ),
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
    );
  }
}
