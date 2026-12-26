import 'package:flutter/material.dart';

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
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(ok ? '已恢复 ${r.name}' : '恢复失败')));
    if (ok) _load();
  }

  Future<void> _deletePermanent(TrashRecord r) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('永久删除'),
        content: Text('将永久删除 ${r.name}\n${r.originalPath}\n此操作不可撤销'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('永久删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final res = await TrashService.deletePermanentOne(r);
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(res ? '已永久删除' : '删除失败')));
    if (res) _load();
  }

  Future<void> _clearAll() async {
    if (records.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('清空回收站'),
        content: Text('将永久删除回收站内 ${records.length} 个文件，不可恢复'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await TrashService.clearAll();
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('回收站已清空')));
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
          ? const Center(child: CircularProgressIndicator())
          : records.isEmpty
          ? const QEmpty('回收站为空\n删除的歌曲将移至此处，可恢复或永久删除', icon: QIcons.recycle)
          : Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
              child: QCard(
                child: ListView.builder(
                  itemCount: records.length,
                  itemBuilder: (c, i) {
                    final r = records[i];
                    return QRow(
                      leading: QCover(seed: r.originalPath.hashCode),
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
