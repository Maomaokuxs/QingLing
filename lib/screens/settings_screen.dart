import '../models/duplicate_group.dart';
import '../services/app_version.dart';
import '../services/diagnostics_service.dart';
import '../services/backup_service.dart';
import '../services/cache_service.dart';
import '../services/data_dir.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../services/settings_service.dart';
import 'about_screen.dart';
import 'dir_stats_screen.dart';
import 'export_lists_screen.dart';
import 'lrc_dedup_screen.dart';
import '../widgets/minimal_ui.dart';
import '../services/ignore_service.dart';
import '../services/app_log.dart';
import '../widgets/service_error_text.dart';

class SettingsScreen extends StatelessWidget {
  /// 目录统计 / 导出清单改为独立页面：主屏传当前分组，
  /// 设置页直接 push 进去，返回回到设置页，不再 pop 回主页。
  final List<DuplicateGroup>? dirGroups;
  final int? totalBytes;

  const SettingsScreen({super.key, this.dirGroups, this.totalBytes});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 16, 4),
              child: Row(
                children: [
                  MinimalIconButton(
                    icon: Icons.arrow_back_rounded,
                    tooltip: '返回',
                    size: 38,
                    iconSize: 19,
                    onPressed: () => Navigator.pop(context),
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    '设置',
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 5,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.only(bottom: 24),
                children: [
                  _SectionHeader(title: '扫描设置'),
                  ValueListenableBuilder<bool>(
                    valueListenable: SettingsService.autoScanNotifier,
                    builder: (context, autoOn, _) => _MinimalCard(
                      children: [
                        _scanDirRow(context),
                        _keepBestRow(),
                        _keepRuleRow(context),
                        _ignoredRow(context),
                        _autoScanRow(autoOn),
                        if (autoOn) _autoScanDaysRow(),
                      ],
                    ),
                  ),
                  _SectionHeader(title: '识别设置'),
                  _MinimalCard(
                    children: [
                      _fingerprintRow(),
                      _crossLingualRow(),
                      _shortSongsRow(),
                      _spectralRow(),
                    ],
                  ),
                  _SectionHeader(title: '回收站'),
                  _MinimalCard(children: [_trashRetentionRow()]),
                  _SectionHeader(title: '缓存'),
                  _MinimalCard(children: [const _CacheTile()]),
                  _SectionHeader(title: '工具'),
                  _MinimalCard(
                    children: [
                      _Row(
                        title: '导出清单',
                        subtitle: '导出当前重复清单并分享，历史清单记录也在里面，可从回收站恢复',
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => ExportListsScreen(
                              groups: dirGroups ?? const [],
                            ),
                          ),
                        ),
                      ),
                      _Row(
                        title: '导出诊断',
                        subtitle: '导出日志与扫描摘要为文本文件，可分享反馈问题',
                        onTap: () async {
                          final path =
                              await DiagnosticsService.exportAndShare();
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(path == null
                                    ? '诊断导出失败'
                                    : '诊断已导出到 $path'),
                              ),
                            );
                          }
                        },
                      ),
                      const _DataDirTile(),
                      const _BackupTile(),
                      _Row(
                        title: '目录统计',
                        subtitle: '按目录查看重复文件的分布与占用空间',
                        onTap: dirGroups == null
                            ? null
                            : () => Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (_) =>
                                      DirStatsScreen(
                                        groups: dirGroups!,
                                        totalBytes: totalBytes,
                                      ),
                                ),
                              ),
                      ),
                      _Row(
                        title: '歌词去重',
                        subtitle: '扫描并清理重复的歌词文件',
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const LrcDedupScreen(),
                          ),
                        ),
                      ),
                    ],
                  ),
                  _SectionHeader(title: '外观'),
                  _MinimalCard(children: [_themeModeRow()]),
                  _SectionHeader(title: '关于'),
                  _MinimalCard(
                    children: [
                      _updateCheckRow(),
                      FutureBuilder<String>(
                        future: AppVersion.get(),
                        builder: (context, snap) => _Row(
                          title: '关于',
                          subtitle: '版本 ${snap.data ?? '…'} · 检查更新 · 开源许可',
                          onTap: () => Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => const AboutScreen(),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 扫描范围
  Widget _scanDirRow(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: SettingsService.scanAllDirsNotifier,
      builder: (context, all, _) => ValueListenableBuilder<List<String>>(
        valueListenable: SettingsService.scanDirsNotifier,
        builder: (context, dirs, _) => _Row(
          title: '扫描范围',
          subtitle: all
              ? '全部目录'
              : (dirs.isEmpty ? '未勾选任何目录' : '仅扫描：${dirs.join('、')}'),
          trailing: _MinimalTextAction(
            label: '设置',
            onTap: () => _showScanDirDialog(context),
          ),
          onTap: () => _showScanDirDialog(context),
        ),
      ),
    );
  }

  /// 每组保留最佳：1/2/3
  Widget _keepBestRow() {
    return ValueListenableBuilder<int>(
      valueListenable: SettingsService.keepBestNotifier,
      builder: (context, keepN, _) => _Row(
        title: '每组保留最佳',
        subtitle: '自动勾选时，每组保留 $keepN 个音质最好的版本',
        trailing: MinimalSegmented<int>(
          options: const {1: '1', 2: '2', 3: '3'},
          value: keepN,
          onChanged: (v) => SettingsService.keepBestNotifier.value = v,
        ),
      ),
    );
  }

  /// 保留规则下拉
  Widget _keepRuleRow(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: SettingsService.keepRuleNotifier,
      builder: (context, rule, _) => ValueListenableBuilder<String>(
        valueListenable: SettingsService.keepDirNotifier,
        builder: (context, dir, _) => _Row(
          title: '保留规则',
          subtitle: rule == 'quality'
              ? '按音质分保留最好的版本'
              : rule == 'lossless'
              ? '优先保留无损格式（FLAC/WAV），再按音质'
              : (dir.isEmpty ? '优先保留指定目录（未设置目录）' : '优先保留目录：$dir'),
          trailing: _M3Dropdown<String>(
            value: rule,
            options: const {
              'quality': '音质优先',
              'lossless': '优先无损',
              'dir': '优先目录',
            },
            onChanged: (r) async {
              SettingsService.keepRuleNotifier.value = r;
              if (r == 'dir') {
                final d = await FilePicker.platform.getDirectoryPath();
                if (d != null) SettingsService.keepDirNotifier.value = d;
              }
            },
          ),
          onTap: rule == 'dir'
              ? () async {
                  final d = await FilePicker.platform.getDirectoryPath();
                  if (d != null) SettingsService.keepDirNotifier.value = d;
                }
              : null,
        ),
      ),
    );
  }

  /// 忽略的分组：点开逐条查看、单独恢复，也可全部清除。
  Widget _ignoredRow(BuildContext context) {
    return ValueListenableBuilder<Set<String>>(
      valueListenable: IgnoreService.ignored,
      builder: (context, ignored, _) => _Row(
        title: '忽略的分组',
        subtitle: ignored.isEmpty
            ? '无，被忽略的分组不再出现在扫描结果中'
            : '${ignored.length} 组被忽略，点击逐条恢复',
        trailing: _MinimalTextAction(
          label: '查看',
          enabled: ignored.isNotEmpty,
          onTap: () => _showIgnoredGroupsDialog(context),
        ),
        onTap: ignored.isEmpty
            ? null
            : () => _showIgnoredGroupsDialog(context),
      ),
    );
  }

  /// 自动扫描开关
  Widget _autoScanRow(bool enabled) {
    return ValueListenableBuilder<int>(
      valueListenable: SettingsService.autoScanDaysNotifier,
      builder: (context, days, _) => _Row(
        title: '自动扫描',
        subtitle: enabled ? '已开启：启动时若超过 $days 天未扫描则自动扫描' : '已关闭：仅手动扫描',
        trailing: MinimalSwitch(
          value: enabled,
          onChanged: (v) => SettingsService.autoScanNotifier.value = v,
        ),
      ),
    );
  }

  /// 扫描间隔（仅自动扫描开启时显示）
  Widget _autoScanDaysRow() {
    return ValueListenableBuilder<int>(
      valueListenable: SettingsService.autoScanDaysNotifier,
      builder: (context, days, _) => _Row(
        title: '扫描间隔',
        trailing: MinimalSegmented<int>(
          options: const {7: '7天', 14: '14天', 30: '30天'},
          value: days,
          onChanged: (v) => SettingsService.autoScanDaysNotifier.value = v,
        ),
      ),
    );
  }

  /// 文件指纹开关
  Widget _fingerprintRow() {
    return ValueListenableBuilder<bool>(
      valueListenable: SettingsService.fingerprintEnabledNotifier,
      builder: (context, enabled, _) => _Row(
        title: '文件指纹匹配',
        subtitle: enabled ? '已开启：识别文件名不同但内容相同的副本，扫描稍慢' : '已关闭：跳过文件内容比对，扫描更快',
        trailing: MinimalSwitch(
          value: enabled,
          onChanged: (v) => SettingsService.fingerprintEnabledNotifier.value = v,
        ),
      ),
    );
  }

  /// 组内版本细分开关
  Widget _crossLingualRow() {
    return ValueListenableBuilder<bool>(
      valueListenable: SettingsService.crossLingualEnabledNotifier,
      builder: (context, enabled, _) => _Row(
        title: '组内版本细分',
        subtitle: enabled
            ? '已开启：同名组内用声学指纹区分不同版本/语言，不自动勾选，扫描明显变慢'
            : '已关闭：跳过组内声学比对，扫描更快',
        trailing: MinimalSwitch(
          value: enabled,
          onChanged: (v) => SettingsService.crossLingualEnabledNotifier.value = v,
        ),
      ),
    );
  }

  /// 扫描短音频开关：短于 30 秒的音频（游戏 BGM、片段等）是否进扫描
  Widget _shortSongsRow() {
    return ValueListenableBuilder<bool>(
      valueListenable: SettingsService.includeShortSongsNotifier,
      builder: (context, enabled, _) => _Row(
        title: '扫描 30 秒以下短音频',
        subtitle: enabled
            ? '已开启：30 秒以下的短音频也进扫描（如游戏 BGM、片段）'
            : '已关闭：短于 30 秒的音频不扫描',
        trailing: MinimalSwitch(
          value: enabled,
          onChanged: (v) => SettingsService.includeShortSongsNotifier.value = v,
        ),
      ),
    );
  }

  /// 假无损检测开关：默认关闭。打开后对组内无损文件做频谱分析，
  /// 截止明显低于奈奎斯特的判疑似假无损，扫描变慢（首扫组内文件多算）。
  Widget _spectralRow() {
    return ValueListenableBuilder<bool>(
      valueListenable: SettingsService.spectralEnabledNotifier,
      builder: (context, enabled, _) => _Row(
        title: '假无损检测',
        subtitle: enabled
            ? '已开启：组内无损文件做频谱分析，疑似假无损降级、不优先保留，扫描变慢'
            : '已关闭：跳过频谱分析，无损文件按标称音质排序',
        trailing: MinimalSwitch(
          value: enabled,
          onChanged: (v) => SettingsService.spectralEnabledNotifier.value = v,
        ),
      ),
    );
  }

  /// 启动时检查更新开关：默认开启。打开后每次启动自动查一次 GitHub 最新
  /// release，有新版弹更新提示；关闭则启动时不检查、不提示，仍可在关于页手动查。
  Widget _updateCheckRow() {
    return ValueListenableBuilder<bool>(
      valueListenable: SettingsService.updateCheckOnStartupNotifier,
      builder: (context, enabled, _) => _Row(
        title: '启动时检查更新',
        subtitle: enabled
            ? '已开启：启动时自动查新版，有新版弹更新提示'
            : '已关闭：启动时不检查更新，可在关于页手动检查',
        trailing: MinimalSwitch(
          value: enabled,
          onChanged: (v) => SettingsService.updateCheckOnStartupNotifier.value = v,
        ),
      ),
    );
  }

  /// 回收站自动清理
  Widget _trashRetentionRow() {
    return ValueListenableBuilder<int>(
      valueListenable: SettingsService.trashRetentionDaysNotifier,
      builder: (context, days, _) => _Row(
        title: '回收站自动清理',
        subtitle: days == 0 ? '永不自动清理，手动清空回收站' : '超过 $days 天的回收站记录自动删除',
        trailing: _M3Dropdown<int>(
          value: days,
          options: const {0: '永不', 7: '7天', 14: '14天', 30: '30天'},
          onChanged: (v) => SettingsService.trashRetentionDaysNotifier.value = v,
        ),
      ),
    );
  }

  /// 昼夜模式：下拉选择（跟随系统/浅色/深色）
  Widget _themeModeRow() {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: SettingsService.themeModeNotifier,
      builder: (context, mode, _) => _Row(
        title: '昼夜模式',
        subtitle: '跟随系统 / 浅色 / 深色',
        trailing: _M3Dropdown<ThemeMode>(
          value: mode,
          options: const {
            ThemeMode.system: '跟随系统',
            ThemeMode.light: '浅色',
            ThemeMode.dark: '深色',
          },
          onChanged: (v) => SettingsService.themeModeNotifier.value = v,
        ),
      ),
    );
  }
}

/// 极简设置行：标题 + 副标题 + 右侧控件，无前置图标。
class _Row extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;

  const _Row({required this.title, this.subtitle, this.trailing, this.onTap});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      style: TextStyle(
                        fontSize: 10.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 10),
              trailing!,
            ] else if (onTap != null)
              Icon(
                Icons.chevron_right_rounded,
                color: scheme.outline,
                size: 18,
              ),
          ],
        ),
      ),
    );
  }
}

/// 极简文字操作：小字按钮，用于"设置/清空"等行内操作。
class _MinimalTextAction extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  final bool enabled;

  const _MinimalTextAction({
    required this.label,
    required this.onTap,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: enabled ? onTap : null,
      child: Opacity(
        opacity: enabled ? 1 : 0.4,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: secondaryFillColor(context),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}

/// 极简分组卡片：扁平白卡，1px 细边框，16px 圆角，行间细分隔线。
class _MinimalCard extends StatelessWidget {
  final List<Widget> children;

  const _MinimalCard({required this.children});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final divided = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0) {
        divided.add(
          Divider(
            height: 1,
            thickness: 1,
            indent: 14,
            endIndent: 14,
            color: scheme.outlineVariant.withValues(alpha: 0.5),
          ),
        );
      }
      divided.add(children[i]);
    }
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border.all(color: scheme.outlineVariant, width: 1),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: divided),
    );
  }
}

/// 设置页分组标题：眉题样式（小字/600/字间距/灰字）
class _SectionHeader extends StatelessWidget {
  final String title;
  const _SectionHeader({required this.title});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          letterSpacing: 1.5,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

/// 与极简风统一的下拉框：透明底 + 1px 细边框。
/// 点击弹出自定义极简菜单：白卡 + 1px 细边框 + 14px 圆角，
/// 选中项黑字加粗 + 右侧对勾，无灰底高亮。
class _M3Dropdown<T> extends StatelessWidget {
  final T value;
  final Map<T, String> options;
  final ValueChanged<T> onChanged;

  const _M3Dropdown({
    required this.value,
    required this.options,
    required this.onChanged,
  });

  Future<void> _showMenu(BuildContext context) async {
    final scheme = Theme.of(context).colorScheme;
    final button = context.findRenderObject() as RenderBox?;
    final overlay =
        Navigator.of(context).overlay?.context.findRenderObject() as RenderBox?;
    if (button == null || overlay == null) return;
    final position = RelativeRect.fromRect(
      Rect.fromPoints(
        button.localToGlobal(Offset.zero, ancestor: overlay),
        button.localToGlobal(
          button.size.bottomRight(Offset.zero),
          ancestor: overlay,
        ),
      ),
      Offset.zero & overlay.size,
    );
    final entries = options.entries.toList();
    final result = await showMenu<T>(
      context: context,
      position: position,
      color: scheme.surface,
      elevation: 8,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: scheme.outlineVariant, width: 1),
      ),
      items: [
        for (var i = 0; i < entries.length; i++) ...[
          if (i > 0) const PopupMenuDivider(height: 1),
          PopupMenuItem<T>(
            value: entries[i].key,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  entries[i].value,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: entries[i].key == value
                        ? FontWeight.w700
                        : FontWeight.normal,
                    color: entries[i].key == value
                        ? scheme.onSurface
                        : scheme.onSurfaceVariant,
                  ),
                ),
                if (entries[i].key == value) ...[
                  const SizedBox(width: 8),
                  Icon(Icons.check_rounded, size: 14, color: scheme.onSurface),
                ],
              ],
            ),
          ),
        ],
      ],
    );
    if (result != null) onChanged(result);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: () => _showMenu(context),
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          border: Border.all(color: scheme.outlineVariant, width: 1),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              options[value] ?? '',
              style: TextStyle(
                fontSize: 13,
                color: scheme.onSurface,
                fontWeight: FontWeight.w500,
              ),
            ),
            const SizedBox(width: 2),
            Icon(
              Icons.arrow_drop_down_rounded,
              size: 18,
              color: scheme.onSurfaceVariant,
            ),
          ],
        ),
      ),
    );
  }
}

/// 缓存行：显示扫描缓存大小，一键清除（含确认框）
class _CacheTile extends StatefulWidget {
  const _CacheTile();

  @override
  State<_CacheTile> createState() => _CacheTileState();
}

class _CacheTileState extends State<_CacheTile> {
  int? _bytes;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final b = await CacheService.sizeBytes();
    if (mounted) setState(() => _bytes = b);
  }

  String _fmt(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  Future<void> _confirmClear() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('清除扫描缓存？'),
        content: const Text(
          '将删除扫描结果、文件指纹、声学指纹、封面/歌词四项缓存。'
          '下次扫描会重新计算、慢一些，但扫描结果不受影响。'
          '回收站和各项设置不会被清除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final freed = await CacheService.clearAll();
    await _reload();
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已清除扫描缓存，释放 ${_fmt(freed)}')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = _bytes;
    return _Row(
      title: '清除扫描缓存',
      subtitle: b == null ? '正在统计…' : '当前缓存 ${_fmt(b)}，清除后下次扫描变慢，结果不受影响',
      trailing: _MinimalTextAction(
        label: '清除',
        enabled: b != null && b > 0,
        onTap: _confirmClear,
      ),
    );
  }
}

/// 忽略分组逐条列表：每条单独恢复，底部保留全部清除。
Future<void> _showIgnoredGroupsDialog(BuildContext context) async {
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('忽略的分组'),
      content: SizedBox(
        width: double.maxFinite,
        child: ValueListenableBuilder<Set<String>>(
          valueListenable: IgnoreService.ignored,
          builder: (context, ignored, _) =>
              ValueListenableBuilder<Map<String, String>>(
                valueListenable: IgnoreService.labels,
                builder: (context, labels, _) {
                  if (ignored.isEmpty) {
                    return const Text('没有被忽略的分组。');
                  }
                  final keys = ignored.toList()
                    ..sort((a, b) {
                      final byLabel = IgnoreService.labelFor(
                        a,
                      ).compareTo(IgnoreService.labelFor(b));
                      return byLabel != 0 ? byLabel : a.compareTo(b);
                    });
                  return ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 420),
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: keys.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final key = keys[index];
                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(IgnoreService.labelFor(key)),
                          subtitle: const Text('恢复后，重新扫描时会再次出现'),
                          trailing: TextButton(
                            onPressed: () => IgnoreService.unignore(key),
                            child: const Text('恢复'),
                          ),
                        );
                      },
                    ),
                  );
                },
              ),
        ),
      ),
      actions: [
        ValueListenableBuilder<Set<String>>(
          valueListenable: IgnoreService.ignored,
          builder: (context, ignored, _) => TextButton(
            onPressed: ignored.isEmpty
                ? null
                : () => _confirmClearIgnored(dialogContext),
            child: const Text('全部清除'),
          ),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}

Future<void> _confirmClearIgnored(BuildContext context) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: const Text('全部清除忽略分组'),
      content: const Text('全部清除后，这些分组在下次扫描时会重新出现。'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(c, true),
          child: const Text('全部清除'),
        ),
      ],
    ),
  );
  if (ok == true) {
    await IgnoreService.clear();
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已全部清除，请重新扫描')));
    }
  }
}

/// 扫描范围：顶部"全部目录"总开关 + 目录清单。
/// 勾上就是扫，不勾就是不扫；可通过系统文件夹选择器添加预设之外的目录。
Future<void> _showScanDirDialog(BuildContext context) async {
  final presets = [
    '/storage/emulated/0/Music',
    '/storage/emulated/0/Download',
    '/storage/emulated/0/Documents',
  ];
  var scanAll = SettingsService.scanAllDirsNotifier.value;
  final selected = <String>{}..addAll(SettingsService.scanDirsNotifier.value);

  await showDialog(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx2, setState) => AlertDialog(
        title: const Text('扫描范围'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CheckboxListTile(
                title: const Text('全部目录', style: TextStyle(fontSize: 13)),
                subtitle: const Text(
                  '关闭后仅扫描下方勾选的目录',
                  style: TextStyle(fontSize: 11),
                ),
                value: scanAll,
                onChanged: (v) => setState(() => scanAll = v ?? true),
              ),
              const Divider(height: 8),
              for (final p in presets)
                CheckboxListTile(
                  title: Text(
                    p.split('/').last.isEmpty ? p : p.split('/').last,
                    style: const TextStyle(fontSize: 13),
                  ),
                  subtitle: Text(p, style: const TextStyle(fontSize: 10)),
                  value: selected.contains(p),
                  onChanged: scanAll
                      ? null
                      : (v) {
                          setState(() {
                            if (v == true) {
                              selected.add(p);
                            } else {
                              selected.remove(p);
                            }
                          });
                        },
                ),
              for (final p
                  in selected.where((e) => !presets.contains(e)).toList())
                CheckboxListTile(
                  title: Text(
                    p.split('/').last.isEmpty ? p : p.split('/').last,
                    style: const TextStyle(fontSize: 13),
                  ),
                  subtitle: Text(p, style: const TextStyle(fontSize: 10)),
                  value: true,
                  onChanged: scanAll
                      ? null
                      : (_) => setState(() => selected.remove(p)),
                ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: scanAll
                      ? null
                      : () async {
                          final dir = await FilePicker.platform
                              .getDirectoryPath();
                          if (dir != null && dir.isNotEmpty) {
                            setState(() => selected.add(dir));
                          }
                        },
                  icon: const Icon(Icons.create_new_folder_outlined, size: 18),
                  label: const Text('添加目录…', style: TextStyle(fontSize: 13)),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              SettingsService.scanAllDirsNotifier.value = scanAll;
              SettingsService.scanDirsNotifier.value = scanAll ? [] : selected.toList();
              Navigator.pop(ctx);
            },
            child: const Text('确定'),
          ),
        ],
      ),
    ),
  );
}

/// 数据目录行：回收站/备份/清单的存放根目录，可自定义。
class _DataDirTile extends StatefulWidget {
  const _DataDirTile();

  @override
  State<_DataDirTile> createState() => _DataDirTileState();
}

class _DataDirTileState extends State<_DataDirTile> {
  String? _path;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    await DataDir.load();
    if (mounted) setState(() => _path = DataDir.displayPath);
  }

  void _snack(String msg) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  /// 切换前问是否搬移现有文件；返回 null=取消，true=搬移，false=只切换。
  Future<bool?> _askMove(String targetDesc) {
    return showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('切换数据目录'),
        content: Text(
          '新位置：$targetDesc\n\n'
          '要把现有回收站、备份、清单一起搬过去吗？'
          '搬移会逐个复制并校验，全部成功才删旧文件。'
          '只切换则旧文件留在原地，新文件存到新位置。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('只切换'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('搬移并切换'),
          ),
        ],
      ),
    );
  }

  Future<void> _doSwitch({String? uri, String? path}) async {
    final targetDesc = uri == null ? DataDir.defaultDisplayPath : (path ?? '自定义目录');
    final move = await _askMove(targetDesc);
    if (move == null || !mounted) return;
    setState(() => _busy = true);
    final ok = await DataDir.switchTo(uri: uri, path: path, moveExisting: move);
    if (mounted) setState(() => _busy = false);
    await _reload();
    _snack(ok ? '数据目录已切换到 ${DataDir.displayPath}' : '切换失败，数据仍在原位置');
  }

  Future<void> _onTap() async {
    if (_busy) return;
    final action = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('数据目录'),
        content: Text(
          '当前：${DataDir.displayPath}\n\n'
          '回收站、备份、清单都存放在这里，卸载应用不会删除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('取消'),
          ),
          if (DataDir.isCustom)
            TextButton(
              onPressed: () => Navigator.pop(c, 'default'),
              child: const Text('恢复默认'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(c, 'pick'),
            child: const Text('更换目录'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'default') {
      await _doSwitch();
    } else if (action == 'pick') {
      final picked = await DataDir.pickDirectory();
      if (picked == null || !mounted) return;
      if (DataDir.isInMusicDir(picked.path)) {
        _snack('不能选 Music 目录，回收站的歌会被重新扫进曲库');
        return;
      }
      await _doSwitch(uri: picked.uri, path: picked.path);
    }
  }

  @override
  Widget build(BuildContext context) {
    return _Row(
      title: '数据目录',
      subtitle: _busy
          ? '正在搬移…'
          : '回收站、备份、清单存放位置：${_path ?? '…'}，卸载不丢',
      onTap: _onTap,
    );
  }
}

/// 备份与恢复行：标准备份单 JSON，存数据目录/备份/。
class _BackupTile extends StatefulWidget {
  const _BackupTile();

  @override
  State<_BackupTile> createState() => _BackupTileState();
}

class _BackupTileState extends State<_BackupTile> {
  bool _busy = false;

  void _snack(String msg) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  Future<void> _export() async {
    setState(() => _busy = true);
    try {
      final path = await BackupService.exportBackup();
      _snack('备份已保存到 $path');
    } on BackupException catch (e) {
      _snack(serviceErrorText(e));
    } catch (e) { AppLog.warn('settings_screen error', e);
      _snack('备份失败');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmImport(String raw, String sourceName) async {
    final Map<String, dynamic> data;
    try {
      data = BackupService.parseBackup(raw);
    } on BackupException catch (e) {
      _snack(serviceErrorText(e));
      return;
    }
    if (!mounted) return;
    final exportedAt = data['exportedAt'] as String? ?? '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('恢复备份'),
        content: Text(
          '备份文件：$sourceName\n'
          '${exportedAt.isEmpty ? '' : '导出时间：${exportedAt.replaceFirst('T', ' ').split('.').first}\n'}'
          '\n恢复会覆盖当前设置与忽略分组；'
          '导出清单与回收站记录会与现有记录合并。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('恢复'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final r = await BackupService.importBackup(data);
      await SettingsService.reload();
      _snack('恢复完成：设置 ${r.settingsApplied} 项、忽略分组 ${r.ignoredCount} 组、'
          '清单新增 ${r.exportListsAdded} 条、回收站记录新增 ${r.trashRecordsAdded} 条'
          '${r.dataDirNote == null ? '' : '。备份中的数据目录为 ${r.dataDirNote!.backupPath}，当前保持 ${r.dataDirNote!.currentPath} 不变'}');
    } on BackupException catch (e) {
      _snack(serviceErrorText(e));
    } catch (e) { AppLog.warn('settings_screen error', e);
      _snack('恢复失败，当前数据未修改');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _importFromList() async {
    final names = await BackupService.listBackups();
    if (!mounted) return;
    if (names.isEmpty) {
      _snack('备份目录里还没有备份文件');
      return;
    }
    final picked = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('选择备份文件'),
        children: [
          for (final n in names)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, n),
              child: Text(n),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    try {
      final raw = await BackupService.readBackup(picked);
      await _confirmImport(raw, picked);
    } on BackupException catch (e) {
      _snack(serviceErrorText(e));
    }
  }

  Future<void> _importFromFile() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['json'],
    );
    final path = result?.files.single.path;
    if (path == null || !mounted) return;
    try {
      final raw = await BackupService.readBackupFile(path);
      await _confirmImport(raw, path.split('/').last);
    } on BackupException catch (e) {
      _snack(serviceErrorText(e));
    }
  }

  Future<void> _onTap() async {
    if (_busy) return;
    final action = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('备份与恢复'),
        content: const Text(
          '备份包含全部设置、忽略分组、导出清单与回收站记录，'
          '存放在数据目录的备份子目录中。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, 'file'),
            child: const Text('选择文件恢复'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, 'list'),
            child: const Text('从备份恢复'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, 'export'),
            child: const Text('导出备份'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    switch (action) {
      case 'export':
        await _export();
      case 'list':
        await _importFromList();
      case 'file':
        await _importFromFile();
    }
  }

  @override
  Widget build(BuildContext context) {
    return _Row(
      title: '备份与恢复',
      subtitle: _busy ? '正在处理…' : '导出或恢复设置、忽略分组、清单与回收站记录',
      onTap: _onTap,
    );
  }
}
