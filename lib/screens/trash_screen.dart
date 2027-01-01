import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../models/duplicate_group.dart';
import '../services/export_list_service.dart';
import '../services/media_tags_service.dart';
import '../services/share_service.dart';
import '../services/trash_service.dart';
import 'export_list_detail_screen.dart';
import '../ui/qingling_ui.dart';

/// 回收站：回收站文件 + 删除记录（原导出清单并入此处，
/// 整理页不再有独立入口）。导出当前清单分享也在本页。
class TrashScreen extends StatefulWidget {
  const TrashScreen({super.key, this.groups = const [], this.onRestored});

  /// 当前重复分组，用于导出当前清单分享。
  final List<DuplicateGroup> groups;

  /// 恢复成功后回填曲库：调用方触发增量扫描并返回是否
  /// 已启动刷新；未提供或返回 false 时界面明示下拉刷新，
  /// 不让恢复的歌在曲库里无声缺席。
  final bool Function()? onRestored;
  @override
  State<TrashScreen> createState() => _TrashScreenState();
}

class _TrashScreenState extends State<TrashScreen> {
  List<TrashRecord> records = [];
  List<ExportList> lists = [];
  bool loading = true;
  bool _acting = false;

  // 两区各自的读取失败标记：失败显示错误态+重试，
  // 不渲染空状态冒充真空，一区失败不拖垮另一区。
  bool _recordsFailed = false;
  bool _listsFailed = false;

  /// 清空范围实际文件计数（含无记录孤儿），与清空口径一致。
  ({int total, int orphan, bool logOk})? _counts;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (mounted) setState(() => loading = true);
    try {
      final loaded = await TrashService.loadLogStrict();
      loaded.sort((a, b) => b.time.compareTo(a.time));
      records = loaded;
      _recordsFailed = false;
    } catch (_) {
      records = [];
      _recordsFailed = true;
    }
    try {
      lists = await ExportListService.loadAllStrict();
      _listsFailed = false;
    } catch (_) {
      lists = [];
      _listsFailed = true;
    }
    try {
      _counts = await TrashService.fileCounts();
    } catch (_) {
      _counts = null;
    }
    if (mounted) setState(() => loading = false);
  }

  /// 区块读取失败态：说明+重试，与真空状态明确区分。
  Widget _errorState(String text) {
    return QEmpty(
      text,
      icon: QIcons.warning,
      actionLabel: '重试',
      onAction: _load,
    );
  }

  Future<void> _guarded(Future<void> Function() action) async {
    if (_acting) return;
    _acting = true;
    try {
      await action();
    } catch (_) {
      if (mounted) qSnack(context, '操作失败，请重试');
    } finally {
      _acting = false;
    }
  }

  Future<void> _restore(TrashRecord r) => _guarded(() => _restoreInner(r));

  Future<void> _restoreInner(TrashRecord r) async {
    final result = await TrashService.restoreOneDetailed(r);
    if (!mounted) return;
    final refreshStarted = result.ok && (widget.onRestored?.call() ?? false);
    qSnack(
      context,
      result.ok
          ? '${result.renamed ? '原位置已有文件，已恢复为 ${result.restoredPath}' : '已恢复 ${r.name}'}'
                '${refreshStarted ? '，正在刷新曲库' : '，回曲库下拉刷新后可见'}'
          : '恢复失败',
    );
    if (result.ok) _load();
  }

  Future<void> _deletePermanent(TrashRecord r) =>
      _guarded(() => _deletePermanentInner(r));

  Future<void> _deletePermanentInner(TrashRecord r) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => QDialog(
        title: const Text('永久删除'),
        content: Text('将永久删除 ${r.name}\n${r.originalPath}\n此操作不可撤销'),
        actions: [
          QButton(
            label: '取消',
            secondary: true,
            onTap: () => Navigator.pop(c, false),
          ),
          QButton(
            label: '永久删除',
            danger: true,
            onTap: () => Navigator.pop(c, true),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final res = await TrashService.deletePermanentDetailed(r);
    if (!mounted) return;
    qSnack(
      context,
      res.fileGone && res.logUpdated
          ? '已永久删除'
          : res.fileGone
          ? '文件已删除，但记录更新失败'
          : '删除失败，文件仍在回收站',
    );
    if (res.fileGone) _load();
  }

  Future<void> _clearAll() => _guarded(() => _clearAllInner());

  Future<void> _clearAllInner() async {
    // 按实际文件计数确认（含无记录孤儿），不按记录数。
    final counts = _counts ?? await TrashService.fileCounts();
    if (!mounted || counts.total == 0) return;
    final orphanNote = !counts.logOk
        ? '（记录读取失败，其中可能有无记录文件）'
        : counts.orphan > 0
        ? '（含 ${counts.orphan} 个无记录文件）'
        : '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => QDialog(
        title: const Text('清空回收站'),
        content: Text('将永久删除回收站内 ${counts.total} 个文件$orphanNote，不可恢复'),
        actions: [
          QButton(
            label: '取消',
            secondary: true,
            onTap: () => Navigator.pop(c, false),
          ),
          QButton(
            label: '清空',
            danger: true,
            onTap: () => Navigator.pop(c, true),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final cleared = await TrashService.clearAllDetailed();
    if (!mounted) return;
    qSnack(
      context,
      cleared.failed == 0 && cleared.logUpdated
          ? '回收站已清空（${cleared.deleted} 个文件）'
          : '已删除 ${cleared.deleted} 个，${cleared.failed} 个未能删除，记录已保留',
    );
    _load();
  }

  /// 导出当前清单：选格式分享，同时存一条删除记录快照。
  Future<void> _exportCurrent() => _guarded(() => _exportCurrentInner());

  Future<void> _exportCurrentInner() async {
    if (widget.groups.isEmpty) {
      qSnack(context, '暂无重复清单，请先扫描');
      return;
    }
    final fmt = await showDialog<String>(
      context: context,
      builder: (c) => QDialog(
        title: const Text('导出重复清单'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            QRow(title: '文本格式（.txt）', onTap: () => Navigator.pop(c, 'text')),
            QRow(title: '播放列表（.m3u）', onTap: () => Navigator.pop(c, 'm3u')),
          ],
        ),
      ),
    );
    if (fmt == null || !mounted) return;
    final content = fmt == 'm3u'
        ? ExportListService.buildM3u(widget.groups)
        : ExportListService.buildText(widget.groups);
    // 先分享、成功后再存记录：分享没拉起就不产生记录，
    // 重试不会堆重复记录；同内容已有手动记录时去重复用。
    final shared = await ShareService.shareText(
      content,
      title: fmt == 'm3u' ? '分享重复清单（M3U）' : '分享重复清单',
    );
    if (!mounted) return;
    if (!shared) {
      qSnack(context, '分享未完成，未保存导出记录，可重试');
      return;
    }
    try {
      final saved = await ExportListService.saveManualOnce(widget.groups);
      if (mounted) {
        qSnack(context, saved.created ? '已分享，导出记录已保存' : '已分享，已有相同导出记录，未重复保存');
      }
    } catch (_) {
      if (mounted) qSnack(context, '已分享，但导出记录保存失败（历史清单可能损坏）');
    }
    if (mounted) _load();
  }

  Future<void> _deleteList(ExportList list) =>
      _guarded(() => _deleteListInner(list));

  Future<void> _deleteListInner(ExportList list) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => QDialog(
        title: const Text('删除记录'),
        content: Text(
          '将删除 ${_fmtTime(list.savedAt)} 的删除记录（${list.songs.length} 首），不影响曲库与回收站里的文件',
        ),
        actions: [
          QButton(
            label: '取消',
            secondary: true,
            onTap: () => Navigator.pop(c, false),
          ),
          QButton(
            label: '删除',
            danger: true,
            onTap: () => Navigator.pop(c, true),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await ExportListService.delete(list.id);
    } catch (_) {
      if (mounted) qSnack(context, '删除记录失败，详情见诊断导出');
      return;
    }
    if (mounted) _load();
  }

  String _fmtBytes(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }

  String _fmtTime(DateTime t) =>
      '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} '
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    return QPage(
      title: '回收站',
      actions: [
        if ((_counts?.total ?? records.length) > 0)
          QIconButton(
            icon: QIcons.deleteSweep,
            tooltip: '清空回收站',
            plain: true,
            color: QTokens.of(context).danger,
            onTap: _clearAll,
          ),
      ],
      child: loading
          ? const QLoading()
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              children: [
                QCard(
                  child: QRow(
                    leading: const QIconTile(QIcons.share),
                    title: '导出当前清单',
                    subtitle: widget.groups.isEmpty
                        ? '暂无重复清单，请先扫描'
                        : '${widget.groups.length} 组 · ${widget.groups.fold(0, (p, g) => p + g.songs.length)} 首，导出为文本或播放列表并分享，分享成功后保存一条手动导出记录',
                    trailing: const QChevron(),
                    onTap: _exportCurrent,
                  ),
                ),
                const SizedBox(height: 14),
                QCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const QSection('回收站文件'),
                      if (_recordsFailed)
                        _errorState('回收站记录读取失败，文件可能还在。\n点重试重新读取。')
                      else if (records.isEmpty && (_counts?.orphan ?? 0) > 0)
                        QRow(
                          leading: const QIconTile(QIcons.warning),
                          title: '有 ${_counts!.orphan} 个无记录文件',
                          subtitle: '没有恢复记录，无法逐个恢复，可清空回收站一并删除',
                          trailing: QButton(
                            label: '清空',
                            compact: true,
                            secondary: true,
                            onTap: _clearAll,
                          ),
                        )
                      else if (records.isEmpty)
                        const QEmpty(
                          '回收站为空',
                          icon: QIcons.box,
                          compact: true,
                          height: 116,
                        )
                      else
                        for (final r in records)
                          QRow(
                            leading: _TrashCover(record: r),
                            title: r.name,
                            subtitle:
                                '${TrashService.formatSize(r.size)} · ${_fmtTime(r.time)}\n${r.originalPath}',
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                QIconButton(
                                  icon: QIcons.restore,
                                  tooltip: '恢复',
                                  onTap: () => _restore(r),
                                ),
                                QIconButton(
                                  icon: QIcons.delete,
                                  tooltip: '永久删除',
                                  plain: true,
                                  color: QTokens.of(context).danger,
                                  onTap: () => _deletePermanent(r),
                                ),
                              ],
                            ),
                          ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                QCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const QSection('删除记录'),
                      if (_listsFailed)
                        _errorState('删除记录读取失败，记录可能还在。\n点重试重新读取。')
                      else if (lists.isEmpty)
                        const QEmpty(
                          '暂无删除记录',
                          icon: QIcons.list,
                          compact: true,
                          height: 116,
                        )
                      else
                        for (final list in lists)
                          QRow(
                            leading: const QIconTile(QIcons.list),
                            title: _fmtTime(list.savedAt),
                            subtitle:
                                '${switch (list.source) {
                                  'delete' => '删除备份 · ',
                                  'delete-pending' => '删除待确认 · ',
                                  _ => '手动导出 · ',
                                }}${list.songs.length} 首 · 占用 ${_fmtBytes(list.totalSize)}',
                            trailing: QIconButton(
                              icon: QIcons.delete,
                              tooltip: '删除记录',
                              onTap: () => _deleteList(list),
                            ),
                            onTap: () => Navigator.push(
                              context,
                              QSlidePageRoute(
                                builder: (_) => ExportListDetailScreen(
                                  list: list,
                                  onRestored: widget.onRestored,
                                ),
                              ),
                            ).then((_) => _load()),
                          ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}

/// 回收站封面：读回收站文件内嵌图，走封面限流与磁盘缩略图缓存，
/// 无图回退占位。
class _TrashCover extends StatefulWidget {
  const _TrashCover({required this.record});
  final TrashRecord record;
  @override
  State<_TrashCover> createState() => _TrashCoverState();
}

class _TrashCoverState extends State<_TrashCover> {
  Uint8List? _bytes;
  bool _resolved = false;

  String get _cacheKey => '${widget.record.trashName}|${widget.record.size}';

  void _resolve() {
    // 同步命中首帧出真图，不先闪占位（与曲库 QSongCover 同口径）。
    final (hit, bytes) = CoverArtService.peekTrashSync(_cacheKey);
    if (hit) {
      _bytes = bytes;
      _resolved = true;
      return;
    }
    _bytes = null;
    _resolved = false;
    final key = _cacheKey;
    () async {
      final source = await TrashService.coverSource(widget.record);
      return CoverArtService.loadTrash(source, key);
    }().then((bytes) {
      if (!mounted || _cacheKey != key) return;
      setState(() {
        _bytes = bytes;
        _resolved = true;
      });
    });
  }

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(_TrashCover old) {
    super.didUpdateWidget(old);
    if (old.record.trashName != widget.record.trashName) {
      _resolve();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_resolved) return const SizedBox(width: 54, height: 54);
    return QCover(seed: widget.record.originalPath.hashCode, bytes: _bytes);
  }
}
