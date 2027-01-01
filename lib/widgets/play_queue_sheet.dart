import 'dart:async';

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

  /// 点歌关闭防重入：连点不二次 pop 误关下层。
  bool _closing = false;

  /// 弹层内反馈行（#29）：SnackBar 在弹层下层会被盖住，
  /// 失败/模式切换在标题下内联显示，几秒后自动消失。
  String? _feedback;
  Timer? _feedbackTimer;

  void _showFeedback(String text) {
    if (!mounted) return;
    _feedbackTimer?.cancel();
    setState(() => _feedback = text);
    _feedbackTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _feedback = null);
    });
  }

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
    _feedbackTimer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  /// 按行键在当前队列重定位：构建时捕获的下标在队列
  /// 变化后会指错歌，动作时以行键（路径+出现次序）为准。
  int _indexOfRowKey(String rowKey) {
    final songs = PlayerService.instance.songs;
    final keys = PlayerService.queueRowKeys([for (final s in songs) s.path]);
    return keys.indexOf(rowKey);
  }

  Future<void> _onTapSong(String rowKey) async {
    if (_closing) return;
    final player = PlayerService.instance;
    final i = _indexOfRowKey(rowKey);
    if (i < 0) {
      _showFeedback('这首歌已不在队列里');
      return;
    }
    final tappedPath = player.songs[i].path;
    _closing = true;
    try {
      await player.jumpTo(i);
    } catch (_) {
      _closing = false;
      _showFeedback('无法播放这首歌，已留在队列');
      return;
    }
    // jumpTo 内部吞错（#29）：以实际状态判成败，没播起来
    // 就不关弹层、明确提示，不假装已跳转。起播状态可能
    // 滞后几百毫秒，短暂轮询再判，免得误报失败。
    var started = false;
    for (var attempt = 0; attempt < 7; attempt++) {
      if (player.current?.path == tappedPath &&
          player.playing &&
          player.resolveState != OnlineResolveState.failed) {
        started = true;
        break;
      }
      if (player.current?.path != tappedPath) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (!mounted) return;
    }
    if (!started) {
      _closing = false;
      _showFeedback('无法播放这首歌，已留在队列');
      return;
    }
    if (mounted) Navigator.pop(context);
  }

  Future<void> _onLongPressSong(String rowKey) async {
    if (_closing) return;
    final player = PlayerService.instance;
    final i = _indexOfRowKey(rowKey);
    if (i < 0) {
      _showFeedback('这首歌已不在队列里');
      return;
    }
    if (i == player.index) {
      _showFeedback('这首正在播放');
      return;
    }
    if (i == player.index + 1 &&
        (player.mode == PlayMode.sequential ||
            player.mode == PlayMode.repeatAll)) {
      _showFeedback('这首已是下一首');
      return;
    }
    final tappedPath = player.songs[i].path;
    final switched = await player.playNextInQueue(i);
    if (!mounted) return;
    // 以队列实际落点判成败；模式被切回顺序必须明说（#29）。
    final landed =
        player.index + 1 < player.songs.length &&
        player.songs[player.index + 1].path == tappedPath;
    if (!landed) {
      _showFeedback('没能设为下一首');
    } else if (switched) {
      _showFeedback('已设为下一首，播放模式已切为顺序播放');
    } else {
      _showFeedback('已设为下一首');
    }
  }

  void _onDismissed(String rowKey) {
    final i = _indexOfRowKey(rowKey);
    if (i >= 0) PlayerService.instance.removeFromQueue(i);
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
          // 同 path 重复入队时按出现次序编号，行键不撞。
          final rowKeys = PlayerService.queueRowKeys([
            for (final s in songs) s.path,
          ]);
          final height = MediaQuery.sizeOf(context).height * 0.62;
          final key = (
            identityHashCode(songs),
            songs.length,
            player.index,
            player.playing,
            player.mode,
            _dragging,
            _frozenIndex,
            _feedback,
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
              Text('长按手柄拖动排序 · 左滑移除 · 长按设为下一首', style: t.caption),
              if (_feedback != null) ...[
                const SizedBox(height: 6),
                Text(
                  _feedback!,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: t.primary,
                  ),
                ),
              ],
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
                      onReorderItem: (oldIndex, newIndex) {
                        player.moveInQueue(oldIndex, newIndex).then((switched) {
                          if (switched) {
                            _showFeedback('已按新顺序播放，模式已切为顺序播放');
                          }
                        });
                      },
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
                      // 拖拽代理与音源优先级共用同款参数。
                      proxyDecorator: (child, index, animation) =>
                          qReorderProxyDecorator(
                            context,
                            child,
                            index,
                            animation,
                          ),
                      itemBuilder: (context, i) => RepaintBoundary(
                        key: ValueKey(rowKeys[i]),
                        child: _row(
                          context,
                          songs[i],
                          i,
                          player,
                          t,
                          rowKeys[i],
                        ),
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
    String rowKey,
  ) {
    final curIndex = _dragging ? _frozenIndex : player.index;
    final isCurrent = i == curIndex;
    final isNext =
        (player.mode == PlayMode.sequential ||
            player.mode == PlayMode.repeatAll) &&
        i == curIndex + 1;
    return Dismissible(
      key: ValueKey(rowKey),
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
      onDismissed: (_) => _onDismissed(rowKey),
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
                onTap: () => _onTapSong(rowKey),
                onLongPress: () => _onLongPressSong(rowKey),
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
            QDragHandle(index: i, height: _rowHeight),
          ],
        ),
      ),
    );
  }
}
