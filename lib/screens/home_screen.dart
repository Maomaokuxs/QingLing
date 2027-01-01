import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';

import '../services/settings_service.dart';
import '../models/duplicate_group.dart';
import '../models/song_file.dart';
import '../services/delete_service.dart';
import '../services/player_service.dart';
import '../services/scan_coordinator.dart';
import '../services/export_list_service.dart';
import '../services/share_service.dart';
import '../services/trash_service.dart';
import '../services/update_service.dart';
import '../widgets/group_card.dart';
import '../ui/qingling_ui.dart';
import '../widgets/song_details_sheet.dart';
import '../widgets/update_prompt.dart';
import 'trash_screen.dart';
import '../services/app_log.dart';
import '../services/native_channels.dart';
import '../widgets/service_error_text.dart';

class HomeScreen extends StatefulWidget {
  /// prism 骨架传入的共享协调器；为空时自建（旧入口）。
  final ScanCoordinator? coordinator;

  /// 页内再次整理时退回整理页扫描、扫完自动重新进本页；为空（旧入口）才本页扫。
  final VoidCallback? onRescanInOrganize;

  /// 要定位到的重复组 key（详情页重复检查跳组）。
  final String? focusGroupKey;
  const HomeScreen({
    super.key,
    this.coordinator,
    this.onRescanInOrganize,
    this.focusGroupKey,
  });
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  /// 扫描编排与扫描状态全在协调器，界面只显示与转发点击。
  late final ScanCoordinator coordinator =
      widget.coordinator ?? ScanCoordinator();
  bool get scanning => coordinator.scanning;
  String get status {
    final error = coordinator.lastScanError;
    if (error == null) return coordinator.status;
    if (error is EmptyScanScopeError) {
      return '未选择扫描目录，请在设置里选择后再扫描';
    }
    return '扫描失败，${errorDisplayText(error)}';
  }

  double get scanProgress => coordinator.scanProgress;
  String get scanPhase => coordinator.scanPhase;
  List<DuplicateGroup> get groups => coordinator.groups;
  Map<String, Set<String>> get selections => coordinator.selections;
  int get totalSongs => coordinator.totalSongs;
  int get totalSelected => coordinator.totalSelected;
  int get totalSelectedBytes => coordinator.totalSelectedBytes;
  String sortBy = 'count'; // count | size | free
  String tierFilter = '全部'; // 全部 | 确定 | 需确认
  final _groupKeys = <String, GlobalKey>{};
  String? _focusedKey;

  // 试听
  final AudioPlayer _player = AudioPlayer();
  final ValueNotifier<double> _playProgress = ValueNotifier(0);
  // 调试触发扫描走 SystemChannel 的 startScan 回调（自动化测试用广播）。
  String? _playingPath;
  Timer? _previewTimer;
  StreamSubscription<void>? _completeSub;
  StreamSubscription<Duration>? _positionSub;

  /// 试听代次：连点/切换时迟到的播放完成与定时器不串扰。
  int _previewSeq = 0;
  bool _deleting = false; // 删除防重入（D2）

  @override
  void initState() {
    super.initState();
    coordinator.addListener(_onCoordinatorChanged);
    // 共享协调器的错误回调只由外壳挂：本页是二级页，卸载后
    // 回调若还指向本页，后续扫描失败会被静默吞掉。自建协调器
    // （旧入口、无外壳）才由本页挂。
    if (widget.coordinator == null) {
      coordinator.onScanError = (e) {
        if (!mounted) return;
        qSnack(context, '扫描失败: ${errorDisplayText(e)}');
      };
      coordinator.loadCachedSongs();
      coordinator.maybeAutoScan();
      _maybeCheckUpdateOnStartup();
    }
    _completeSub = _player.onPlayerComplete.listen((_) {
      if (!mounted) return;
      _previewTimer?.cancel();
      _playProgress.value = 0;
      setState(() => _playingPath = null);
    });
    _positionSub = _player.onPositionChanged.listen((pos) {
      if (!mounted) return;
      var p = pos.inMilliseconds / 10000;
      if (p > 1) p = 1;
      if (p < 0) p = 0;
      _playProgress.value = p;
    });
    SystemChannel.channel.setMethodCallHandler((call) async {
      if (call.method == 'startScan' && !scanning && mounted) {
        await coordinator.scan();
      }
    });
  }

  void _onCoordinatorChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _previewSeq++;
    _completeSub?.cancel();
    _positionSub?.cancel();
    coordinator.removeListener(_onCoordinatorChanged);
    if (widget.coordinator == null) coordinator.dispose();
    _player.dispose();
    _playProgress.dispose();
    _previewTimer?.cancel();
    super.dispose();
  }

  /// 从头播放（10 秒自动停），供试听/对比试听复用。
  Future<void> _playFromStart(SongFile s) async {
    final seq = ++_previewSeq;
    await _player.stop();
    if (seq != _previewSeq) return;
    _previewTimer?.cancel();
    await _player.play(DeviceFileSource(s.path));
    if (seq != _previewSeq || !mounted) return;
    _playProgress.value = 0;
    setState(() => _playingPath = s.path);
    // 10s 自动停止（只停自己这一代，不停后来切换的试听）
    _previewTimer = Timer(const Duration(seconds: 10), () async {
      if (seq != _previewSeq) return;
      await _player.stop();
      if (seq != _previewSeq || !mounted) return;
      _playProgress.value = 0;
      setState(() => _playingPath = null);
    });
  }

  Future<void> _stopPreview() async {
    _previewSeq++;
    _previewTimer?.cancel();
    await _player.stop();
    if (!mounted) return;
    _playProgress.value = 0;
    setState(() => _playingPath = null);
  }

  Future<void> _togglePreview(SongFile s) async {
    try {
      if (_playingPath == s.path) {
        await _stopPreview();
      } else {
        await _playFromStart(s);
      }
    } catch (e) {
      AppLog.error('home preview failed', e);
      if (!mounted) return;
      qSnack(context, '无法试听');
    }
  }

  /// 对比试听专用：每次都从头播放（方便 AB 对比同一乐段），不做播放/停止切换。
  Future<void> _comparePlay(SongFile s) async {
    try {
      await _playFromStart(s);
    } catch (e) {
      AppLog.error('home compare preview failed', e);
      if (!mounted) return;
      qSnack(context, '无法试听');
    }
  }

  /// AB 对比试听：从组内挑 A、B 两个版本，一键来回切换试听，决定保留哪个。
  Future<void> _showCompareSheet(DuplicateGroup g) async {
    final playingBefore = _playingPath;
    SongFile? pickA;
    SongFile? pickB;

    Widget abChip(String label, Color color) => Padding(
      padding: const EdgeInsets.only(left: 4),
      child: QBadge(label, bg: color.withValues(alpha: 0.15), fg: color),
    );

    await showQSheet(
      context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx2, setState) {
          void assign(SongFile s) {
            setState(() {
              if (pickA?.path == s.path) {
                pickA = null;
              } else if (pickB?.path == s.path) {
                pickB = null;
              } else if (pickA == null) {
                pickA = s;
              } else {
                pickB = s;
              }
            });
          }

          Widget playButton(String tag, SongFile? pick, Color color) {
            return Expanded(
              child: QButton(
                label: pick == null ? '未选$tag' : '$tag · ${pick.displayName}',
                icon: QIcons.play,
                bgOverride: color,
                onTap: pick == null ? null : () => _comparePlay(pick),
              ),
            );
          }

          final scheme = Theme.of(ctx2).colorScheme;
          return QSheet(
            title: 'AB 对比试听',
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  g.displayTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 8),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final s in g.songs)
                        QRow(
                          title: s.displayName,
                          subtitle:
                              '${s.extension.toUpperCase()} · ${s.formattedBitrate} · ${s.formattedSize}',
                          selected:
                              pickA?.path == s.path || pickB?.path == s.path,
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (pickA?.path == s.path)
                                abChip('A', scheme.primary),
                              if (pickB?.path == s.path)
                                abChip('B', const Color(0xFF15181C)),
                            ],
                          ),
                          onTap: () => assign(s),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    playButton('A', pickA, scheme.primary),
                    const SizedBox(width: 8),
                    playButton('B', pickB, const Color(0xFF15181C)),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '点歌曲设为 A / B（再点取消），选好后点下方按钮来回试听，每次都从头播放',
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
    // sheet 里开了新的试听才停掉；之前在播的不打断
    if (_playingPath != playingBefore) await _stopPreview();
  }

  /// 启动时检查更新（开关默认开）：首帧后静默查一次，有新版才弹提示，
  /// 已是最新 / 无 release / 检查失败都不打扰。
  void _maybeCheckUpdateOnStartup() {
    if (!SettingsService.updateCheckOnStartupNotifier.value) return;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      try {
        final result = await UpdateService.checkForUpdate();
        if (!mounted) return;
        if (result.status == UpdateStatus.available && result.info != null) {
          showUpdatePrompt(context, result.info!, automatic: true);
        }
      } catch (e) {
        AppLog.info('home_screen ignored error', e);
      }
    });
  }

  /// 清理报告文本：删除清单 + 释放空间，供系统分享。
  String _buildDeleteReport(List<TrashRecord> records) {
    final buf = StringBuffer();
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    buf.writeln('清聆 清理报告');
    buf.writeln(
      '${now.year}-${two(now.month)}-${two(now.day)} ${two(now.hour)}:${two(now.minute)}',
    );
    final freed = records.fold(0, (p, e) => p + e.size);
    buf.writeln('共删除 ${records.length} 个文件，释放 ${_fmt(freed)}');
    buf.writeln('---');
    for (final r in records) {
      buf.writeln('${r.name} | ${_fmt(r.size)} | ${r.originalPath}');
    }
    return buf.toString();
  }

  List<DuplicateGroup> get filtered {
    var list = groups.where(_matchTierFilter).toList();
    if (sortBy == 'size') {
      list.sort((a, b) => b.totalSize.compareTo(a.totalSize));
    } else if (sortBy == 'free') {
      list.sort(
        (a, b) =>
            coordinator.freeBytesOf(b).compareTo(coordinator.freeBytesOf(a)),
      );
    } else {
      list.sort((a, b) => b.songs.length.compareTo(a.songs.length));
    }
    return list;
  }

  /// 筛选 chips 的分档映射，与组卡勾选圈同口径：
  /// 确定=可自动勾选组（蓝圈），需确认=noAutoSelect 组（黄圈）。
  bool _matchTierFilter(DuplicateGroup g) {
    return switch (tierFilter) {
      '确定' => !g.noAutoSelect,
      '需确认' => g.noAutoSelect,
      _ => true,
    };
  }

  void _toggle(SongFile s, String key, bool v) {
    // 左侧复选框即多选，无独立多选模式
    coordinator.toggleSelection(s, key, v);
  }

  Future<void> _ignoreGroup(DuplicateGroup g) async {
    await coordinator.ignoreGroup(g);
    if (!mounted) return;
    qSnack(context, '已忽略该组，可在设置中恢复');
  }

  void _showDetailsSheet(SongFile s) {
    showSongDetailsSheet(
      context,
      s,
      onPlay: () => _togglePreview(s),
      coordinator: coordinator,
      // Lyrico 保存后文件已改（mtime/size 变），增量扫描重读并重新分组
      onLyricoSaved: () {
        if (!mounted || scanning) return;
        if (widget.onRescanInOrganize != null) {
          widget.onRescanInOrganize!();
        } else {
          coordinator.scan();
        }
      },
    );
  }

  String _fmt(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }

  String _keepRuleLabel() {
    return switch (SettingsService.keepRuleNotifier.value) {
      'lossless' => '优先保留无损',
      'dir' => '优先保留指定目录',
      _ => '音质优先',
    };
  }

  /// 删除确认说明（#26/#19）：有整组全勾时单独警告
  /// 「一首不保留」，不再套保留规则；保留期按真实设置
  /// 写，0 天是永不自动清理，不写成 0 天内。
  String _deleteConfirmText(Map<DuplicateGroup, List<SongFile>> toDelete) {
    final days = SettingsService.trashRetentionDaysNotifier.value;
    final retention = days <= 0 ? '回收站永不自动清理，可撤销恢复' : '可在 $days 天内撤销恢复';
    final zeroGroups = ScanCoordinator.zeroRetentionGroupCount(
      toDelete.keys.toList(),
      selections,
    );
    if (zeroGroups > 0) {
      return '文件将移至回收站，$retention。'
          '注意：有 $zeroGroups 组已勾选全部副本，删除后这些组一首不保留。';
    }
    return '文件将移至回收站，$retention。'
        '每组保留规则：${_keepRuleLabel()}，每组保留 '
        '${SettingsService.keepBestNotifier.value} 个。';
  }

  Future<void> _confirmDelete() async {
    if (_deleting) return;
    _deleting = true;
    try {
      await _confirmDeleteInner();
    } finally {
      _deleting = false;
    }
  }

  Future<void> _confirmDeleteInner() async {
    // 收集待删文件（按分组）
    final toDelete = <DuplicateGroup, List<SongFile>>{};
    for (final gg in groups) {
      final sel = selections[gg.key] ?? {};
      final ds = gg.songs.where((x) => sel.contains(x.path)).toList();
      if (ds.isNotEmpty) toDelete[gg] = ds;
    }
    if (toDelete.isEmpty) return;
    final ok = await showQSheet<bool>(
      context,
      draggable: true,
      builder: (c) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.7,
        minChildSize: 0.4,
        maxChildSize: 0.95,
        builder: (c2, scroll) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '待删清单（${toDelete.values.fold(0, (p, e) => p + e.length)} 个，'
                      '释放 ${_fmt(totalSelectedBytes)}）',
                      style: QTokens.of(context).titleSm,
                    ),
                  ),
                  QButton(
                    label: '取消',
                    secondary: true,
                    onTap: () => Navigator.pop(c2, false),
                  ),
                  QButton(
                    label: '移至回收站',
                    danger: true,
                    onTap: () => Navigator.pop(c2, true),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                _deleteConfirmText(toDelete),
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView(
                controller: scroll,
                children: [
                  for (final e in toDelete.entries) ...[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
                      child: Text(
                        e.key.reason,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ),
                    ),
                    for (final f in e.value)
                      QRow(
                        leading: const QIconTile(QIcons.music, size: 40),
                        title: f.displayName,
                        subtitle:
                            '${f.formattedSize} · ${f.formattedBitrate} · ${f.path}',
                      ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    // 只用确认时的快照，不重收集勾选（确认期间勾选可能已变）。
    final snapshot = <String, SongFile>{};
    for (final songs in toDelete.values) {
      for (final song in songs) {
        snapshot[song.path] = song;
      }
    }
    // 删除清单先行保存并验证（D7）：存不下就中止，一个都不删。
    final ExportList pending;
    try {
      pending = await ExportListService.savePendingDelete(
        snapshot.values.toList(),
      );
    } catch (e) {
      AppLog.error('home pending delete list failed', e);
      if (mounted) qSnack(context, '删除清单保存失败，未删除任何文件');
      return;
    }
    var backupCount = 0;
    int? deletedCount;
    try {
      // 安全删除：先备份到回收站再删除。只有成功备份的
      // 文件才删——没进回收站的绝不能动，否则就是丢数据。
      final trashRecords = await TrashService.moveToTrash(
        snapshot.keys.toList(),
      );
      backupCount = trashRecords.length;
      final recordByPath = {for (final r in trashRecords) r.originalPath: r};
      final notBackedUp = snapshot.keys
          .where((path) => !recordByPath.containsKey(path))
          .length;
      final targets = [
        for (final r in trashRecords)
          DeleteTarget(
            path: r.originalPath,
            id: snapshot[r.originalPath]?.id ?? 0,
            size: r.size,
            mtimeMs: r.mtimeMs,
          ),
      ];
      final result = await DeleteService.deleteTargets(targets);
      deletedCount = result.deleted.length;
      // 只回滚确认没删掉的；unknown 绝不回滚（D4），
      // 宁可留一份可恢复副本。
      await TrashService.discardRecords([
        for (final r in trashRecords)
          if (result.rollbackSafe.contains(r.originalPath)) r,
      ]);
      await ExportListService.finalizePendingDelete(pending.id, {
        ...result.deleted,
        ...result.unknown,
      });
      final deleted = result.deleted;
      if (!mounted) return;
      if (deleted.isEmpty) {
        qSnack(
          context,
          result.unknown.isNotEmpty
              ? '删除结果无法确认，回收站备份已保留'
              : result.cancelled.isNotEmpty
              ? '已取消，文件未动'
              : '未删除任何文件',
        );
        return;
      }
      final keptRecords = trashRecords
          .where(
            (r) =>
                deleted.contains(r.originalPath) ||
                result.unknown.contains(r.originalPath),
          )
          .toList();
      // 导出文本失败不挡已完成删除的状态同步与撤销入口。
      String? exportPath;
      try {
        exportPath = await ExportListService.exportDeleteListText([
          for (final r in keptRecords)
            (name: r.name, size: r.size, originalPath: r.originalPath),
        ]);
      } catch (e) {
        AppLog.warn('home delete export text failed', e);
      }
      if (!mounted) return;
      // 先同步曲库状态，再停试听/清队列：后两者失败
      // 不让已删文件还留在界面上。
      coordinator.applyDeletion(deleted, deleted.length);
      _previewSeq++;
      _previewTimer?.cancel();
      try {
        await _player.stop();
      } catch (_) {}
      _playProgress.value = 0;
      if (mounted) setState(() => _playingPath = null);
      try {
        await PlayerService.instance.removePaths(deleted);
      } catch (_) {}
      if (!mounted) return;
      final deletedRecords = trashRecords
          .where((r) => deleted.contains(r.originalPath))
          .toList();
      final freedBytes = deletedRecords.fold(0, (p, e) => p + e.size);
      final partial =
          notBackedUp + result.failed.length + result.cancelled.length;
      if (partial > 0 || result.unknown.isNotEmpty) {
        qSnack(
          context,
          '已删 ${deleted.length} 个'
          '${partial > 0 ? '，$partial 个未删（备份失败/取消/身份变化）' : ''}'
          '${result.unknown.isNotEmpty ? '，${result.unknown.length} 个结果无法确认、备份已保留' : ''}',
        );
      }
      await showDialog(
        context: context,
        builder: (c) => QDialog(
          title: const Text('已移至回收站'),
          content: Text(
            '共 ${deleted.length} 个文件，预计释放 ${_fmt(freedBytes)}。'
            '${exportPath != null ? '\n清单已导出到 $exportPath。' : ''}'
            '\n删除备份已保存，可在回收站的删除记录中查看并恢复。',
          ),
          actions: [
            QButton(
              label: '撤销',
              secondary: true,
              onTap: () async {
                Navigator.pop(c);
                final n = await TrashService.restoreLastBatch();
                if (!mounted) return;
                qSnack(context, n > 0 ? '已撤销 $n 个，请再次整理扫描' : '无可撤销');
              },
            ),
            QButton(
              label: '导出报告',
              secondary: true,
              onTap: () async {
                final messenger = ScaffoldMessenger.of(c);
                final ok = await ShareService.shareText(
                  '共 ${deleted.length} 个文件，预计释放 ${_fmt(freedBytes)}。'
                  '${exportPath != null ? "清单已导出到 $exportPath。" : ""}',
                  title: '清理报告',
                );
                if (!ok) qSnackMessenger(messenger, '分享没打开，请重试');
              },
            ),
            QButton(label: '完成', onTap: () => Navigator.pop(c)),
          ],
        ),
      );
    } catch (e) {
      // 按实际阶段报状态，不声称没确认的备份/删除结果：
      // 备份前抛错原文件未动；已确认删掉的如实报数；
      // 中间阶段结果无法确认，指到回收站核对。
      AppLog.error('home delete failed', e);
      if (mounted) {
        qSnack(
          context,
          (deletedCount ?? 0) > 0
              ? '已删 $deletedCount 个，后续处理没完成，请到回收站查看'
              : backupCount > 0
              ? '删除没完成，结果无法确认，请到回收站查看'
              : '删除没完成，文件未动，请重试',
        );
      }
    }
  }

  void _maybeFocusGroup(List<DuplicateGroup> list) {
    final key = widget.focusGroupKey;
    if (key == null || key == _focusedKey) return;
    if (!list.any((g) => g.key == key)) return;
    _focusedKey = key;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _groupKeys[key]?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 450),
          curve: Curves.easeOutCubic,
          alignment: 0.08,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final list = filtered;
    // 返回直接回上级整理页，不拦截。
    return QPage(
      title: '重复歌曲',
      actions: [
        QIconButton(
          icon: QIcons.recycle,
          tooltip: '回收站',
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => TrashScreen(
                groups: groups,
                onRestored: () {
                  if (coordinator.scanning) return false;
                  coordinator.scan().ignore();
                  return true;
                },
              ),
            ),
          ),
        ),
      ],
      bottom: (groups.isEmpty || scanning) ? null : _buildBottomBar(scheme),
      child: scanning
          ? _buildScanning()
          : groups.isEmpty
          ? _buildEmpty(scheme)
          : _buildResults(scheme, list),
    );
  }

  /// 扫描中：进度显示（原 build 内联 UI，原样搬运）
  Widget _buildScanning() {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 48),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              totalSongs > 0 ? '共 $totalSongs 首' : '正在扫描...',
              style: QTokens.of(context).titleMd,
            ),
            const SizedBox(height: 12),
            QProgress(value: scanProgress > 0 ? scanProgress : null),
            const SizedBox(height: 12),
            Text(
              scanPhase,
              style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  /// 筛选栏：全部/确定/需确认 chips，有已选时尾随清空（复选框即多选），
  /// 排序胶囊固定同行右侧；窄屏/大字号时 chips 区横向滚动，排序不被挤走。
  Widget _buildChipRow(ColorScheme scheme) {
    const filters = ['全部', '确定', '需确认'];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (int i = 0; i < filters.length; i++) ...[
                    if (i > 0) const SizedBox(width: 8),
                    QChip(
                      label: filters[i],
                      selected: tierFilter == filters[i],
                      onTap: () => setState(() => tierFilter = filters[i]),
                    ),
                  ],
                  if (totalSelected > 0) ...[
                    const SizedBox(width: 8),
                    QChip(
                      label: '清空',
                      selected: false,
                      onTap: coordinator.clearSelections,
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          _SortMenuButton(
            value: sortBy,
            onChanged: (v) => setState(() => sortBy = v),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomBar(ColorScheme scheme) {
    final t = QTokens.of(context);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: t.mini,
            border: Border.all(color: t.miniBorder),
            borderRadius: BorderRadius.circular(28),
          ),
          child: Row(
            children: [
              Expanded(
                child: QButton(
                  label: '智能选中',
                  secondary: true,
                  onTap: coordinator.smartSelect,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: QButton(
                  // 底栏只报已选计数，不显示可释放总数
                  label: '删除已选 $totalSelected 首',
                  onTap: totalSelected > 0 ? _confirmDelete : null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmpty(ColorScheme scheme) {
    final bool isNoDup =
        totalSongs > 0 && groups.isEmpty && status.contains('未发现');
    return QEmpty(
      isNoDup ? '已扫描 $totalSongs 首' : status,
      title: isNoDup ? '没有重复项目' : '发现重复歌曲',
      icon: QIcons.organize,
      actionLabel: isNoDup ? '再次整理' : '开始整理',
      onAction: widget.onRescanInOrganize ?? coordinator.scan,
    );
  }

  Widget _buildResults(ColorScheme scheme, List<DuplicateGroup> list) {
    _maybeFocusGroup(list);
    // 标题下直接筛选栏（无搜索、无可释放卡、无小字），钉在顶部不随滚动消失。
    // stretch：筛选栏满宽（默认 center 会按内容收缩变窄）。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildChipRow(scheme),
        const SizedBox(height: 12),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            itemCount: list.length,
            itemBuilder: (ctx, i) {
              final g = list[i];
              final sel = selections[g.key] ?? {};
              return GroupCard(
                key: _groupKeys.putIfAbsent(g.key, () => GlobalKey()),
                group: g,
                selectedPaths: sel,
                onToggle: (s, v) => _toggle(s, g.key, v),
                onSelectWorst: () => coordinator.selectWorst(g),
                onInvert: () => coordinator.invertSelection(g),
                onIgnore: () => _ignoreGroup(g),
                onShowDetails: (s) => _showDetailsSheet(s),
                playingPath: _playingPath,
                playProgress: _playProgress,
                onPreview: _togglePreview,
                onCompare: () => _showCompareSheet(g),
                hasCover: coordinator.hasCoverMap,
                hasLyrics: coordinator.hasLyricsMap,
              );
            },
          ),
        ),
      ],
    );
  }
}

/// 排序胶囊：筛选栏同行右侧，点开统一玻璃菜单 QMenu，选中项高亮加对勾。
class _SortMenuButton extends StatelessWidget {
  final String value;
  final ValueChanged<String> onChanged;

  const _SortMenuButton({required this.value, required this.onChanged});

  static const _options = {
    'count': '按数量排序',
    'size': '按大小排序',
    'free': '按可释放空间排序',
  };

  Future<void> _showMenu(BuildContext context) async {
    final result = await qShowMenu<String>(
      context,
      items: [
        for (final e in _options.entries)
          QMenuItem(e.key, e.value, selected: e.key == value),
      ],
    );
    if (result != null) onChanged(result);
  }

  @override
  Widget build(BuildContext context) {
    // 菜单锚点用按钮自身的 Builder context。
    return Builder(
      builder: (btnContext) => QChip(
        label: '排序',
        icon: QIcons.sort,
        selected: false,
        onTap: () => _showMenu(btnContext),
      ),
    );
  }
}
