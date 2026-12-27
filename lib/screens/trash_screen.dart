import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../services/media_tags_service.dart';

import '../services/trash_service.dart';
import '../ui/qingling_ui.dart';

class TrashScreen extends StatefulWidget {
  const TrashScreen({super.key});
  @override
  State<TrashScreen> createState() => _TrashScreenState();
}

class _TrashScreenState extends State<TrashScreen> {
  List<TrashRecord> records = [];
  bool loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => loading = true);
    records = await TrashService.loadLog();
    records.sort((a, b) => b.time.compareTo(a.time));
    if (mounted) setState(() => loading = false);
  }

  Future<void> _restore(TrashRecord r) async {
    final ok = await TrashService.restoreOne(r);
    if (!mounted) return;
    qSnack(context, ok ? '已恢复 ${r.name}' : '恢复失败');
    if (ok) _load();
  }

  Future<void> _deletePermanent(TrashRecord r) async {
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
    final res = await TrashService.deletePermanentOne(r);
    if (!mounted) return;
    qSnack(context, res ? '已永久删除' : '删除失败');
    if (res) _load();
  }

  Future<void> _clearAll() async {
    if (records.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => QDialog(
        title: const Text('清空回收站'),
        content: Text('将永久删除回收站内 ${records.length} 个文件，不可恢复'),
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
    await TrashService.clearAll();
    if (!mounted) return;
    qSnack(context, '回收站已清空');
    _load();
  }

  String _fmtTime(DateTime t) =>
      '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')} '
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    return QPage(
      title: '回收站',
      actions: [
        if (records.isNotEmpty)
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
          : records.isEmpty
          ? const QEmpty('回收站为空\n删除的歌曲将移至此处，可恢复或永久删除', icon: QIcons.box)
          : Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
              child: QCard(
                child: ListView.builder(
                  itemCount: records.length,
                  itemBuilder: (c, i) {
                    final r = records[i];
                    return QRow(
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
                            color: QTokens.of(c).danger,
                            onTap: () => _deletePermanent(r),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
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
