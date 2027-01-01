import 'package:flutter/material.dart';

import '../models/song_file.dart';
import '../services/app_log.dart';
import '../services/delete_service.dart';
import '../services/export_list_service.dart';
import '../services/lrc_scanner.dart';
import '../services/trash_service.dart';
import '../ui/qingling_ui.dart';

/// LRC 歌词去重页：按内容哈希找重复的 .lrc 文件（极简风 UI）。
class LrcDedupScreen extends StatefulWidget {
  const LrcDedupScreen({super.key, this.songPaths = const []});

  /// 已知曲库歌曲路径，用于判定哪份 .lrc 与歌曲同目录同名。
  final List<String> songPaths;

  @override
  State<LrcDedupScreen> createState() => _LrcDedupScreenState();
}

class _LrcDedupScreenState extends State<LrcDedupScreen> {
  bool scanning = true;
  String status = '正在扫描歌词文件...';
  List<List<LrcFile>> groups = [];
  final Map<int, Set<String>> selections = {}; // groupIndex -> paths
  bool _deleting = false; // 删除防重入（D2）

  @override
  void initState() {
    super.initState();
    _scan();
  }

  Future<void> _scan() async {
    setState(() {
      scanning = true;
      groups = [];
      selections.clear();
    });
    try {
      final g = await LrcScanner.findDuplicates(
        songPaths: widget.songPaths,
        onProgress: (done, total) {
          if (mounted) setState(() => status = '比对中 $done/$total');
        },
      );
      if (!mounted) return;
      setState(() {
        groups = g;
        scanning = false;
        // 默认优先保留与歌曲同目录同名的 .lrc，其余勾选
        for (var i = 0; i < g.length; i++) {
          selections[i] = LrcScanner.defaultSelection(g[i]);
        }
        status = g.isEmpty ? '未发现重复歌词' : '发现 ${g.length} 组重复歌词';
      });
    } catch (e) {
      AppLog.error('lrc scan failed', e);
      if (!mounted) return;
      setState(() {
        scanning = false;
        status = '扫描失败，原因不明，详情见诊断导出';
      });
    }
  }

  int get totalSelected => selections.values.fold(0, (p, e) => p + e.length);

  int get totalFiles => groups.fold(0, (p, g) => p + g.length);

  Future<void> _confirmDelete() async {
    if (_deleting || totalSelected == 0) return;
    _deleting = true;
    try {
      await _confirmDeleteInner();
    } finally {
      _deleting = false;
    }
  }

  /// 整组全勾、一个不保留的组数（#26）。
  int get _zeroRetentionGroups {
    var count = 0;
    for (var i = 0; i < groups.length; i++) {
      final sel = selections[i] ?? const <String>{};
      if (groups[i].isNotEmpty &&
          groups[i].every((f) => sel.contains(f.path))) {
        count++;
      }
    }
    return count;
  }

  Future<void> _confirmDeleteInner() async {
    final zeroGroups = _zeroRetentionGroups;
    final ok = await qConfirm(
      context,
      title: '移入回收站',
      content:
          '将把 $totalSelected 个重复的 .lrc 文件移入清聆回收站，可在回收站恢复（系统会弹出确认框）。'
          '${zeroGroups > 0 ? '\n注意：有 $zeroGroups 组已勾选全部副本，删除后这些组一份不保留。' : ''}',
      confirm: '移入回收站',
    );
    if (ok != true || !mounted) return;
    // 确认时快照，不重收集勾选。
    final toDel = <LrcFile>[];
    for (var i = 0; i < groups.length; i++) {
      final sel = selections[i] ?? {};
      toDel.addAll(groups[i].where((f) => sel.contains(f.path)));
    }
    if (toDel.isEmpty) return;
    // 删除清单先行保存并验证（D7），与歌曲删除同一入口。
    final ExportList pending;
    try {
      pending = await ExportListService.savePendingDelete([
        for (final f in toDel)
          SongFile(
            id: f.id,
            path: f.path,
            displayName: f.displayName,
            title: f.displayName,
            artist: '',
            album: '',
            durationMs: 0,
            sizeBytes: f.sizeBytes,
            extension: 'lrc',
          ),
      ]);
    } catch (e) {
      AppLog.error('lrc pending delete list failed', e);
      if (mounted) qSnack(context, '删除清单保存失败，未删除任何文件');
      return;
    }
    var backupCount = 0;
    int? deletedCount;
    try {
      // 先备份进回收站，只有成功备份的才删原文件。
      final records = await TrashService.moveToTrash(
        toDel.map((f) => f.path).toList(),
      );
      backupCount = records.length;
      final idByPath = {for (final f in toDel) f.path: f.id};
      final result = await LrcScanner.deleteTargets([
        for (final r in records)
          DeleteTarget(
            path: r.originalPath,
            id: idByPath[r.originalPath] ?? 0,
            size: r.size,
            mtimeMs: r.mtimeMs,
          ),
      ]);
      deletedCount = result.deleted.length;
      // 只回滚确认没删掉的；异常/未知绝不删备份（D4）。
      await TrashService.discardRecords([
        for (final r in records)
          if (result.rollbackSafe.contains(r.originalPath)) r,
      ]);
      await ExportListService.finalizePendingDelete(pending.id, {
        ...result.deleted,
        ...result.unknown,
      });
      if (!mounted) return;
      final notBackedUp = toDel.length - records.length;
      qSnack(
        context,
        result.deleted.isEmpty
            ? result.unknown.isNotEmpty
                  ? '删除结果无法确认，回收站备份已保留'
                  : '未删除（已取消或备份失败）'
            : '已移入回收站 ${result.deleted.length} 个，可恢复'
                  '${notBackedUp > 0 ? '，$notBackedUp 个备份失败未删' : ''}'
                  '${result.unknown.isNotEmpty ? '，${result.unknown.length} 个结果无法确认、备份已保留' : ''}',
      );
      if (result.deleted.isNotEmpty) _scan();
    } catch (e) {
      AppLog.error('lrc delete failed', e);
      if (mounted) {
        qSnack(
          context,
          (deletedCount ?? 0) > 0
              ? '已移入回收站 $deletedCount 个，后续处理没完成，请到回收站查看'
              : backupCount > 0
              ? '删除没完成，结果无法确认，请到回收站查看'
              : '删除没完成，文件未动，请重试',
        );
      }
    }
  }

  Widget _groupCard(int index) {
    final g = groups[index];
    final sel = selections[index] ?? {};
    return QCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          QSection('内容完全相同 · ${g.length} 个相同 · 已选中 ${sel.length} 个待清理'),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
            child: Text(
              g.first.displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: QTokens.of(context).rowTitle,
            ),
          ),
          for (final f in g)
            QRow(
              leading: QCheckbox(
                checked: sel.contains(f.path),
                onTap: () => setState(() {
                  final set = selections.putIfAbsent(index, () => <String>{});
                  sel.contains(f.path) ? set.remove(f.path) : set.add(f.path);
                }),
              ),
              title: f.path,
              subtitle: f.hasSameNameSong
                  ? '${f.formattedSize} · 与歌曲同名，优先保留'
                  : f.formattedSize,
              selected: sel.contains(f.path),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return QPage(
      title: '歌词去重',
      actions: [
        QIconButton(
          icon: QIcons.refresh,
          tooltip: '重新扫描',
          onTap: scanning ? null : _scan,
        ),
      ],
      bottom: (totalSelected == 0 || scanning)
          ? null
          : SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(18, 10, 10, 10),
                  decoration: BoxDecoration(
                    color: t.mini,
                    border: Border.all(color: t.miniBorder),
                    borderRadius: BorderRadius.circular(24),
                  ),
                  child: Row(
                    children: [
                      Text(
                        '已选 $totalSelected 个',
                        style: TextStyle(
                          color: t.miniText,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const Spacer(),
                      QButton(
                        label: '移入回收站',
                        secondary: true,
                        icon: QIcons.delete,
                        onTap: _confirmDelete,
                      ),
                    ],
                  ),
                ),
              ),
            ),
      child: scanning
          ? QLoading(text: status)
          : groups.isEmpty
          ? QEmpty(status, icon: QIcons.lyrics)
          : ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              itemCount: groups.length + 1,
              itemBuilder: (ctx, i) => i == 0
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
                      child: Text(
                        '${groups.length} 组重复 · $totalFiles 个文件',
                        style: t.caption,
                      ),
                    )
                  : Padding(
                      padding: const EdgeInsets.only(bottom: 14),
                      child: _groupCard(i - 1),
                    ),
            ),
    );
  }
}
