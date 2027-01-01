import 'dart:io';

import 'package:flutter/material.dart';

import '../models/song_file.dart';
import '../services/export_list_service.dart';
import '../services/trash_service.dart';
import '../ui/qingling_ui.dart';

/// 清单里一首歌的当前状态。
enum ExportSongStatus {
  /// 原路径文件还在 → 仍在曲库，不用恢复。
  inLibrary,

  /// 原路径没了、回收站有记录且回收站文件还在 → 可恢复。
  inTrash,

  /// 原路径没了、回收站也没有 → 无法恢复。
  gone,
}

/// 判定一首记录里的歌的当前状态。[trashByPath] 为原路径 -> 回收站记录
/// （同一原路径多条时取最新一条）；[exists] 判定原路径文件是否存在，
/// [trashExists] 判定回收站副本是否存在（数据目录内按文件名），便于测试注入。
ExportSongStatus songStatus(
  SongFile s,
  Map<String, TrashRecord> trashByPath,
  bool Function(String path) exists, {
  bool Function(TrashRecord r)? trashExists,
}) {
  if (exists(s.path)) return ExportSongStatus.inLibrary;
  final r = trashByPath[s.path];
  if (r != null && (trashExists?.call(r) ?? exists(r.trashPath))) {
    return ExportSongStatus.inTrash;
  }
  return ExportSongStatus.gone;
}

/// 清单详情页：一条导出记录里的全部歌曲，按状态排。
///
/// 在回收站的排前面、带「恢复」按钮；仍在曲库的只显示状态；
/// 已不在回收站的点一下会提示无法恢复。
class ExportListDetailScreen extends StatefulWidget {
  final ExportList list;

  /// 恢复成功后回填曲库（同回收站页口径）：返回是否已
  /// 启动刷新，未启动时明示下拉刷新。
  final bool Function()? onRestored;

  const ExportListDetailScreen({
    super.key,
    required this.list,
    this.onRestored,
  });

  @override
  State<ExportListDetailScreen> createState() => _ExportListDetailScreenState();
}

class _ExportListDetailScreenState extends State<ExportListDetailScreen> {
  /// 歌 -> 状态（恢复后重新计算）。
  Map<String, ExportSongStatus> statuses = {};
  bool loading = true;
  bool _restoring = false;

  // 状态读取失败标记：失败显示错误态+重试，
  // 不把整单歌误判为无法恢复。
  bool _loadFailed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (mounted) setState(() => loading = true);
    try {
      await _loadInner();
      _loadFailed = false;
    } catch (_) {
      statuses = {};
      _loadFailed = true;
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> _loadInner() async {
    final trash = await TrashService.loadLogStrict();
    // 同一原路径多条记录时取最新一条
    final trashByPath = <String, TrashRecord>{};
    for (final r in trash) {
      trashByPath[r.originalPath] = r;
    }
    final trashNames = await TrashService.existingTrashNames();
    final m = <String, ExportSongStatus>{};
    for (final s in widget.list.songs) {
      m[s.path] = songStatus(
        s,
        trashByPath,
        (p) => File(p).existsSync(),
        trashExists: (r) => trashNames.contains(r.trashName),
      );
    }
    if (mounted) {
      setState(() {
        statuses = m;
      });
    }
  }

  /// 恢复一首在回收站的歌。
  Future<void> _restore(SongFile s) async {
    if (_restoring) return;
    _restoring = true;
    try {
      await _restoreInner(s);
    } catch (_) {
      if (mounted) qSnack(context, '恢复失败');
    } finally {
      _restoring = false;
    }
  }

  Future<void> _restoreInner(SongFile s) async {
    // 严格读：日志损坏抛错走恢复失败提示，
    // 不误报该歌曲已不在回收站。
    final trash = await TrashService.loadLogStrict();
    TrashRecord? record;
    for (final r in trash) {
      if (r.originalPath == s.path) record = r;
    }
    if (record == null) {
      if (!mounted) return;
      qSnack(context, '该歌曲已不在回收站，无法恢复');
      return;
    }
    final result = await TrashService.restoreOneDetailed(record);
    if (!mounted) return;
    final refreshStarted = result.ok && (widget.onRestored?.call() ?? false);
    qSnack(
      context,
      result.ok
          ? '${result.renamed ? '原位置已有文件，已恢复为 ${result.restoredPath}' : '已恢复 ${s.displayName}'}'
                '${refreshStarted ? '，正在刷新曲库' : '，回曲库下拉刷新后可见'}'
          : '恢复失败',
    );
    if (result.ok) _load();
  }

  void _onTapGone(SongFile s) {
    qSnack(context, '${s.displayName} 已不在回收站，无法恢复');
  }

  String _fmtTime(DateTime t) =>
      '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} '
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  String _fmtBytes(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final songs = [...widget.list.songs]
      ..sort((a, b) {
        int rank(ExportSongStatus? s) => switch (s) {
          ExportSongStatus.inTrash => 0,
          ExportSongStatus.inLibrary => 1,
          _ => 2,
        };
        return rank(statuses[a.path]).compareTo(rank(statuses[b.path]));
      });
    final restorable = songs.where(
      (s) => statuses[s.path] == ExportSongStatus.inTrash,
    );
    return QPage(
      title: _fmtTime(widget.list.savedAt),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
              child: Text(
                '${widget.list.songs.length} 首 · 占用 ${_fmtBytes(widget.list.totalSize)}'
                '${!_loadFailed && restorable.isNotEmpty ? ' · 其中 ${restorable.length} 首可在回收站恢复' : ''}',
                style: TextStyle(fontSize: 12, color: t.muted),
              ),
            ),
            Expanded(
              child: QCard(
                child: loading
                    ? const QLoading()
                    : _loadFailed
                    ? QEmpty(
                        '清单状态读取失败，歌曲可能还在回收站。\n点重试重新读取。',
                        icon: QIcons.warning,
                        actionLabel: '重试',
                        onAction: _load,
                      )
                    : songs.isEmpty
                    ? const QEmpty('清单为空', icon: QIcons.list)
                    : ListView.builder(
                        itemCount: songs.length,
                        itemBuilder: (c, i) {
                          final s = songs[i];
                          final st = statuses[s.path];
                          return QRow(
                            leading: QCover(seed: s.path.hashCode),
                            title: s.displayName,
                            subtitle:
                                '${s.artist.isNotEmpty ? s.artist : '未知歌手'} · ${_fmtBytes(s.sizeBytes)} · ${s.formattedBitrate}',
                            trailing: switch (st) {
                              ExportSongStatus.inTrash => QButton(
                                label: '恢复',
                                onTap: () => _restore(s),
                              ),
                              ExportSongStatus.inLibrary => const QBadge(
                                '已在曲库',
                              ),
                              _ => Text('无法恢复', style: t.caption),
                            },
                            onTap: st == ExportSongStatus.gone
                                ? () => _onTapGone(s)
                                : null,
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
