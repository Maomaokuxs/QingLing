import 'dart:convert';
import 'dart:typed_data';

import '../models/duplicate_group.dart';
import '../services/backup_service.dart';
import '../services/data_dir.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../services/player_service.dart';
import '../services/playlist_service.dart';
import '../services/playlist_transfer_service.dart';
import '../services/scan_coordinator.dart';
import '../services/settings_service.dart';
import '../ui/qingling_ui.dart';
import '../services/ignore_service.dart';
import '../services/app_log.dart';
import '../widgets/service_error_text.dart';
import 'data_overview_screen.dart';
import 'online_screen.dart';

class SettingsScreen extends StatelessWidget {
  /// 目录统计 / 导出清单改为独立页面：主屏传当前分组，
  /// 设置页直接 push 进去，返回回到设置页，不再 pop 回主页。
  final List<DuplicateGroup>? dirGroups;
  final int? totalBytes;

  const SettingsScreen({super.key, this.dirGroups, this.totalBytes});

  @override
  Widget build(BuildContext context) {
    return QPage(
      title: '设置',
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          _SectionHeader(title: '扫描'),
          ValueListenableBuilder<bool>(
            valueListenable: SettingsService.autoScanNotifier,
            builder: (context, autoOn, _) => _QSettingsCard(
              children: [
                _scanDirRow(context),
                _keepBestRow(),
                _keepRuleRow(context),
                _autoScanRow(autoOn),
                if (autoOn) _autoScanDaysRow(),
              ],
            ),
          ),
          _SectionHeader(title: '识别'),
          _QSettingsCard(
            children: [
              _fingerprintRow(),
              _crossLingualRow(),
              _shortSongsRow(),
              _spectralRow(),
            ],
          ),
          _SectionHeader(title: '通用'),
          _QSettingsCard(
            children: [const PredictiveBackTile(), _trashRetentionRow()],
          ),
          _SectionHeader(title: '音源'),
          _QSettingsCard(
            children: [
              _Row(
                title: '音源插件',
                subtitle: '导入音源插件，管理在在线页「音源」标签',
                onTap: () => Navigator.push(
                  context,
                  QSlidePageRoute(builder: (_) => const SourceSettingsPage()),
                ),
              ),
            ],
          ),
        ],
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
          trailing: QButton(
            label: '设置',
            secondary: true,
            compact: true,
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
        trailing: QDropdown<int>(
          value: keepN,
          options: const {1: '1个', 2: '2个', 3: '3个'},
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
          trailing: QDropdown<String>(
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

  /// 自动扫描开关
  Widget _autoScanRow(bool enabled) {
    return ValueListenableBuilder<int>(
      valueListenable: SettingsService.autoScanDaysNotifier,
      builder: (context, days, _) => _Row(
        title: '自动扫描',
        subtitle: enabled ? '已开启：启动时若超过 $days 天未扫描则自动扫描' : '已关闭：仅手动扫描',
        trailing: QSwitch(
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
        trailing: QDropdown<int>(
          value: days,
          options: const {
            1: '每天',
            3: '3天',
            7: '7天',
            14: '14天',
            30: '30天',
            60: '60天',
            90: '90天',
          },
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
        trailing: QSwitch(
          value: enabled,
          onChanged: (v) =>
              SettingsService.fingerprintEnabledNotifier.value = v,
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
        trailing: QSwitch(
          value: enabled,
          onChanged: (v) =>
              SettingsService.crossLingualEnabledNotifier.value = v,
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
        trailing: QSwitch(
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
        trailing: QSwitch(
          value: enabled,
          onChanged: (v) => SettingsService.spectralEnabledNotifier.value = v,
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
        trailing: QDropdown<int>(
          value: days,
          options: const {0: '永不', 7: '7天', 14: '14天', 30: '30天'},
          onChanged: (v) =>
              SettingsService.trashRetentionDaysNotifier.value = v,
        ),
      ),
    );
  }
}

/// 设置行：新组件层 QRow + 图标块（按标题配图标）。
class _Row extends StatelessWidget {
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;

  /// 整行靠行尾控件操作（开关/下拉/分段/按钮）时整行也要膨大；
  /// 不传时有行尾控件即默认膨大。
  final bool? pressable;
  const _Row({
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.pressable,
  });

  IconData get _icon => switch (title) {
    '扫描范围' => QIcons.radar,
    '每组保留最佳' => QIcons.star,
    '保留规则' => QIcons.rule,
    '忽略的分组' => QIcons.eyeOff,
    '自动扫描' || '扫描间隔' => QIcons.clock,
    '文件指纹匹配' => QIcons.fingerprint,
    '组内版本细分' => QIcons.split,
    '扫描 30 秒以下短音频' => QIcons.timer,
    '假无损检测' => QIcons.waveform,
    '启动时检查更新' => QIcons.update,
    '回收站自动清理' => QIcons.recycle,
    '昼夜模式' => QIcons.darkMode,
    '字体' => QIcons.lyrics,
    '仪表盘样式' => QIcons.chart,
    '预测性返回' => QIcons.arrowBack,
    '高亮色' || '外观' => QIcons.organize,
    '封面加歌词' => QIcons.lyrics,
    '导出清单' => QIcons.list,
    '导出诊断' => QIcons.bug,
    '目录统计' || '数据概览' => QIcons.chart,
    '歌词去重' => QIcons.lyrics,
    '关于' => QIcons.info,
    '数据' => QIcons.backup,
    '播放' || '响度标准化' => QIcons.waveform,
    '不被打断' => QIcons.shield,
    '睡眠定时' => QIcons.timer,
    '导入歌单' => QIcons.download,
    '链接导入歌单' => QIcons.online,
    '音源插件' => QIcons.sourcePlugin,
    '导出全部歌单' || '导出单个歌单' => QIcons.share,
    '封面光效' => QIcons.image,
    '流光背景' => QIcons.organize,
    _ => QIcons.settings,
  };

  /// 晦涩选项长按说明：只写用途——开它能解决什么问题、
  /// 什么情况该开/该关，不堆术语。没收录的选项长按无反应。
  String? get _help => switch (title) {
    '扫描范围' =>
      '用途：限定去哪些文件夹找歌。游戏音频、录音、缓存等不想进曲库的目录，'
          '勾选「以下目录」只扫你选的几处，其余一律不碰。',
    '自动扫描' =>
      '用途：隔一段时间没扫时，启动应用自动扫一遍，把新加的歌收进曲库、'
          '更新重复结果，不用手动点。间隔在下面选。',
    '每组保留最佳' =>
      '用途：重复歌曲自动勾选时，每组留几首不勾。默认留 1 首最好的；'
          '想多留一个版本当保险（比如怕最好的那首其实有问题），选 2 或 3。',
    '保留规则' =>
      '用途：决定重复组里哪一首被留下来、不进删除项。音质优先按音质分留；'
          '优先无损先保 FLAC/WAV；优先目录保你指定文件夹里的那份，'
          '适合音乐都整理在一个目录、别处是散落副本的情况。',
    '文件指纹匹配' =>
      '用途：文件名、标签全都不同但内容一模一样的副本，靠文件内容比对找出来。'
          '关掉扫描更快，但这类改过名的副本会漏掉。',
    '组内版本细分' =>
      '用途：同名同歌手、其实是不同版本或不同语言（现场版、中文版、韩文版）的歌，'
          '拆开单独成组且不自动勾选，防止把想要的版本当重复删掉。'
          '默认开启；扫描明显变慢时可以关。',
    '扫描 30 秒以下短音频' =>
      '用途：默认不扫 30 秒以下的音频，免得游戏音效、铃声、片段混进曲库。'
          '你的短歌/间奏被漏掉时再打开。',
    '假无损检测' =>
      '用途：抓低码率音频转成 FLAC 冒充无损的文件，判出来后音质分降级，'
          '重复组里不会优先保留它。只查组内无损文件，扫描会变慢。',
    '忽略的分组' =>
      '用途：你判定不是重复、点了忽略的分组存放在这里，以后扫描不再出现。'
          '想反悔时进来逐条恢复。',
    '数据概览' =>
      '用途：看应用各部分占了多少空间，缓存可以逐项或一键清理。'
          '只清缓存，不动歌曲、回收站和设置。',
    '数据目录' =>
      '用途：回收站、备份、清单存放在哪。默认在 Download/清聆，卸载不丢；'
          '想换到别的目录（比如空间大的位置）时改这里，可一并搬移。',
    '响度标准化' =>
      '用途：把每首歌的音量拉平，安静的歌抬一点、响的歌压一点，'
          '切歌不用反复调音量。不改文件本身，只是播放时调整。',
    '不被打断' =>
      '用途：开着时，其他应用出声（视频、导航播报、来电铃声）不会把音乐暂停或压低，'
          '两个声音一起响，适合边听歌边刷视频。关掉则按系统惯例：'
          '对方出声时音乐暂停，对方结束自动续播。',
    '预测性返回' =>
      '用途：侧滑返回时，手指滑多少、上一页就露出多少，松手前能反悔。'
          '关掉则是普通的整页返回动画。',
    '封面加歌词' =>
      '用途：决定点播放页封面时进哪种歌词样式。开：封面缩小、歌词在旁；'
          '关：直接全屏歌词。横滑进全屏歌词不受影响。',
    '封面光效' =>
      '用途：手指拖动封面倾斜时反光的样子。镜面是一束斜光，柔和多光是几处柔光，'
          '纯外观，选顺眼的。',
    '流光背景' => '用途：播放页背景按封面颜色流动取色。关掉是纯色背景，更省电也更安静。',
    _ => null,
  };

  @override
  Widget build(BuildContext context) => QRow(
    leading: QIconTile(_icon),
    title: title,
    subtitle: subtitle,
    trailing: trailing ?? (onTap != null ? const QChevron() : null),
    onTap: onTap,
    onLongPress: _help == null
        ? null
        : () => showDialog<void>(
            context: context,
            builder: (c) => QDialog(
              title: Text(title),
              content: Text(_help!),
              actions: [QButton(label: '知道了', onTap: () => Navigator.pop(c))],
            ),
          ),
    pressable: pressable ?? trailing != null,
  );
}

/// 设置分组卡：QCard 28 圆角，组间 14 间距，标题在卡内。
class _QSettingsCard extends StatelessWidget {
  final List<Widget> children;
  const _QSettingsCard({required this.children});
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 14),
    child: QCard(
      child: Column(mainAxisSize: MainAxisSize.min, children: children),
    ),
  );
}

class _SectionHeader extends StatelessWidget {
  final String title;
  const _SectionHeader({required this.title});
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(6, 6, 6, 10),
    child: Text(title, style: QTokens.of(context).sectionLabel),
  );
}

/// 忽略分组逐条列表：每条单独恢复，底部保留全部清除。
Future<void> _showIgnoredGroupsDialog(BuildContext context) async {
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => QDialog(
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
                    return const QEmpty(
                      '没有忽略的分组',
                      icon: QIcons.list,
                      compact: true,
                    );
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
                      separatorBuilder: (_, _) => const SizedBox(height: 4),
                      itemBuilder: (context, index) {
                        final key = keys[index];
                        return QRow(
                          title: IgnoreService.labelFor(key),
                          subtitle: '恢复后，下次开始整理扫描时会再次出现',
                          trailing: QButton(
                            label: '恢复',
                            secondary: true,
                            compact: true,
                            onTap: () => IgnoreService.unignore(key),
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
          builder: (context, ignored, _) => QButton(
            label: '全部清除',
            secondary: true,
            danger: true,
            onTap: ignored.isEmpty
                ? null
                : () => _confirmClearIgnored(dialogContext),
          ),
        ),
        QButton(label: '关闭', onTap: () => Navigator.pop(dialogContext)),
      ],
    ),
  );
}

Future<void> _confirmClearIgnored(BuildContext context) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => QDialog(
      title: const Text('全部清除忽略分组'),
      content: const Text('全部清除后，这些分组在下次扫描时会重新出现。'),
      actions: [
        QButton(
          label: '取消',
          secondary: true,
          onTap: () => Navigator.pop(c, false),
        ),
        QButton(
          label: '全部清除',
          danger: true,
          onTap: () => Navigator.pop(c, true),
        ),
      ],
    ),
  );
  if (ok == true) {
    await IgnoreService.clear();
    if (context.mounted) {
      qSnack(context, '已全部清除，请开始整理扫描');
    }
  }
}

/// 扫描范围：顶部"以下目录"勾选 + 目录清单。
/// 勾选后仅扫描下方勾选的目录；不勾选则扫描全部目录。
/// 可通过系统文件夹选择器添加预设之外的目录。
Future<void> _showScanDirDialog(BuildContext context) async {
  final presets = [
    '/storage/emulated/0/Music',
    '/storage/emulated/0/Download',
    '/storage/emulated/0/Documents',
  ];
  var onlyBelow = !SettingsService.scanAllDirsNotifier.value;
  final selected = <String>{}..addAll(SettingsService.scanDirsNotifier.value);

  await showDialog(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx2, setState) => QDialog(
        title: const Text('扫描范围'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              QRow(
                title: '以下目录',
                subtitle: '勾选后仅扫描下方目录，不勾选扫描全部目录',
                selected: onlyBelow,
                onTap: () => setState(() => onlyBelow = !onlyBelow),
                trailing: QCheckbox(
                  checked: onlyBelow,
                  onTap: () => setState(() => onlyBelow = !onlyBelow),
                ),
              ),
              const SizedBox(height: 8),
              for (final p in presets)
                Opacity(
                  opacity: onlyBelow ? 1 : 0.45,
                  child: QRow(
                    title: p.split('/').last.isEmpty ? p : p.split('/').last,
                    subtitle: p,
                    selected: selected.contains(p),
                    onTap: !onlyBelow
                        ? null
                        : () => setState(() {
                            selected.contains(p)
                                ? selected.remove(p)
                                : selected.add(p);
                          }),
                    trailing: QCheckbox(
                      checked: selected.contains(p),
                      onTap: !onlyBelow
                          ? () {}
                          : () => setState(() {
                              selected.contains(p)
                                  ? selected.remove(p)
                                  : selected.add(p);
                            }),
                    ),
                  ),
                ),
              for (final p
                  in selected.where((e) => !presets.contains(e)).toList())
                Opacity(
                  opacity: onlyBelow ? 1 : 0.45,
                  child: QRow(
                    title: p.split('/').last.isEmpty ? p : p.split('/').last,
                    subtitle: p,
                    selected: true,
                    onTap: !onlyBelow
                        ? null
                        : () => setState(() => selected.remove(p)),
                    trailing: QCheckbox(
                      checked: true,
                      onTap: !onlyBelow
                          ? () {}
                          : () => setState(() => selected.remove(p)),
                    ),
                  ),
                ),
              if (onlyBelow && selected.isEmpty) ...[
                const SizedBox(height: 12),
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Text('请至少选择一个目录'),
                ),
              ],
              const SizedBox(height: 18),
              Align(
                alignment: Alignment.centerLeft,
                child: QButton(
                  label: '添加目录…',
                  secondary: true,
                  icon: QIcons.newFolder,
                  onTap: !onlyBelow
                      ? null
                      : () async {
                          final dir = await FilePicker.platform
                              .getDirectoryPath();
                          if (dir != null && dir.isNotEmpty) {
                            setState(() => selected.add(dir));
                          }
                        },
                ),
              ),
            ],
          ),
        ),
        actions: [
          QButton(
            label: '取消',
            secondary: true,
            onTap: () => Navigator.pop(ctx),
          ),
          QButton(
            label: '确定',
            // 空选不许保存：限定目录却没选目录会把曲库扫成 0 首。
            onTap: onlyBelow && selected.isEmpty
                ? null
                : () {
                    SettingsService.scanAllDirsNotifier.value = !onlyBelow;
                    SettingsService.scanDirsNotifier.value = onlyBelow
                        ? selected.toList()
                        : [];
                    Navigator.pop(ctx);
                  },
          ),
        ],
      ),
    ),
  );
}

/// 数据目录行：回收站/备份/清单的存放根目录，可自定义。
class DataDirTile extends StatefulWidget {
  const DataDirTile({super.key});

  @override
  State<DataDirTile> createState() => _DataDirTileState();
}

class _DataDirTileState extends State<DataDirTile> {
  String? _path;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    try {
      await DataDir.load();
    } catch (_) {}
    if (mounted) setState(() => _path = DataDir.displayPath);
  }

  void _snack(String msg) {
    if (mounted) {
      qSnack(context, msg);
    }
  }

  /// 切换前问是否搬移现有文件；返回 null=取消，true=搬移，false=只切换。
  Future<bool?> _askMove(String targetDesc) {
    return showDialog<bool>(
      context: context,
      builder: (c) => QDialog(
        title: const Text('切换数据目录'),
        content: Text(
          '新位置：$targetDesc\n\n'
          '要把现有回收站、备份、清单一起搬过去吗？'
          '搬移会逐个复制并校验，全部成功才删旧文件。'
          '只切换则旧文件留在原地，新文件存到新位置。',
        ),
        actions: [
          QButton(label: '取消', secondary: true, onTap: () => Navigator.pop(c)),
          QButton(
            label: '只切换',
            secondary: true,
            onTap: () => Navigator.pop(c, false),
          ),
          QButton(label: '搬移并切换', onTap: () => Navigator.pop(c, true)),
        ],
      ),
    );
  }

  Future<void> _doSwitch({String? uri, String? path}) async {
    final targetDesc = uri == null
        ? DataDir.defaultDisplayPath
        : (path ?? '自定义目录');
    final move = await _askMove(targetDesc);
    if (move == null || !mounted) return;
    var ok = false;
    try {
      ok = await DataDir.switchTo(uri: uri, path: path, moveExisting: move);
    } catch (_) {
      ok = false;
    }
    await _reload();
    _snack(ok ? '数据目录已切换到 ${DataDir.displayPath}' : '切换失败，数据仍在原位置');
  }

  Future<void> _onTap() async {
    // 入口即置 busy：弹窗/选目录期间连点不叠弹层。
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _onTapInner();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _onTapInner() async {
    final action = await showDialog<String>(
      context: context,
      builder: (c) => QDialog(
        title: const Text('数据目录'),
        content: Text(
          '当前：${DataDir.displayPath}\n\n'
          '回收站、备份、清单都存放在这里，卸载应用不会删除。',
        ),
        actions: [
          QButton(label: '取消', secondary: true, onTap: () => Navigator.pop(c)),
          if (DataDir.isCustom)
            QButton(
              label: '恢复默认',
              secondary: true,
              onTap: () => Navigator.pop(c, 'default'),
            ),
          QButton(label: '更换目录', onTap: () => Navigator.pop(c, 'pick')),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'default') {
      await _doSwitch();
    } else if (action == 'pick') {
      final picked = await DataDir.pickDirectory().catchError((_) => null);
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
      subtitle: _busy ? '正在处理…' : '回收站、备份、清单存放位置：${_path ?? '…'}，卸载不丢',
      onTap: _busy ? null : _onTap,
    );
  }
}

/// 数据入口：备份与恢复、歌单导入导出、存放位置与缓存。
class DataTile extends StatefulWidget {
  const DataTile({super.key, required this.coordinator});
  final ScanCoordinator coordinator;

  @override
  State<DataTile> createState() => _DataTileState();
}

class _DataTileState extends State<DataTile> {
  /// busy 从入口（文件选择/确认弹窗前）就置位，并透传数据页
  /// 禁用各行，避免连点叠选择器/弹层。
  final _busy = ValueNotifier<bool>(false);

  @override
  void dispose() {
    _busy.dispose();
    super.dispose();
  }

  Future<void> _guarded(Future<void> Function() op) async {
    if (_busy.value) return;
    _busy.value = true;
    try {
      await op();
    } finally {
      _busy.value = false;
    }
  }

  void _snack(String msg) {
    if (mounted) {
      qSnack(context, msg);
    }
  }

  Future<void> _export() => _guarded(() async {
    try {
      final path = await BackupService.exportBackup();
      _snack('备份已保存到 $path（不含回收站音频）');
    } on BackupException catch (e) {
      _snack(serviceErrorText(e));
    } catch (e) {
      AppLog.error('settings backup export failed', e);
      _snack('备份失败，详情见诊断导出');
    }
  });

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
      builder: (c) => QDialog(
        title: const Text('恢复备份'),
        content: Text(
          '备份文件：$sourceName\n'
          '${exportedAt.isEmpty ? '' : '导出时间：${exportedAt.replaceFirst('T', ' ').split('.').first}\n'}'
          '\n恢复会覆盖当前设置与忽略分组；'
          '导出清单与回收站记录会与现有记录合并。',
        ),
        actions: [
          QButton(
            label: '取消',
            secondary: true,
            onTap: () => Navigator.pop(c, false),
          ),
          QButton(label: '恢复', onTap: () => Navigator.pop(c, true)),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      final r = await BackupService.importBackup(data);
      await SettingsService.reload();
      _snack(
        '恢复完成：设置 ${r.settingsApplied} 项、忽略分组 ${r.ignoredCount} 组、'
        '清单新增 ${r.exportListsAdded} 条、回收站记录新增 ${r.trashRecordsAdded} 条、'
        '歌单新增 ${r.playlistsAdded} 个、我喜欢并入 ${r.favoritesAdded} 首'
        '${r.droppedRecords > 0 ? '；有 ${r.droppedRecords} 条损坏记录已跳过' : ''}'
        '${r.dataDirNote == null ? '' : '。备份中的数据目录为 ${r.dataDirNote!.backupPath}，当前保持 ${r.dataDirNote!.currentPath} 不变'}',
      );
    } on BackupException catch (e) {
      _snack(switch (e.rollbackComplete) {
        true => '恢复失败，已还原到恢复前状态',
        false => '恢复失败，且有部分未能还原，请导出诊断反馈',
        null => serviceErrorText(e),
      });
    } catch (e) {
      AppLog.error('settings backup import failed', e);
      _snack('恢复失败，详情见诊断导出');
    }
  }

  Future<void> _importFromList() => _guarded(_importFromListInner);

  Future<void> _importFromListInner() async {
    final List<String> names;
    try {
      names = await BackupService.listBackups();
    } catch (_) {
      _snack('备份列表读取失败');
      return;
    }
    if (!mounted) return;
    if (names.isEmpty) {
      _snack('备份目录里还没有备份文件');
      return;
    }
    final picked = await showDialog<String>(
      context: context,
      builder: (c) => QDialog(
        title: const Text('选择备份文件'),
        content: SizedBox(
          width: double.maxFinite,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 420),
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final n in names)
                  QRow(title: n, onTap: () => Navigator.pop(c, n)),
              ],
            ),
          ),
        ),
        actions: [
          QButton(label: '取消', secondary: true, onTap: () => Navigator.pop(c)),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    try {
      final raw = await BackupService.readBackup(picked);
      await _confirmImport(raw, picked);
    } on BackupException catch (e) {
      _snack(serviceErrorText(e));
    } catch (_) {
      _snack('读取备份失败');
    }
  }

  Future<void> _importFromFile() => _guarded(_importFromFileInner);

  Future<void> _importFromFileInner() async {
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
    } catch (_) {
      _snack('读取备份失败');
    }
  }

  String _safeFileName(String name) =>
      name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();

  Future<void> _saveTextFile(
    String fileName,
    String content, {
    String? note,
  }) async {
    final path = await FilePicker.platform.saveFile(
      dialogTitle: '保存文件',
      fileName: fileName,
      bytes: Uint8List.fromList(utf8.encode(content)),
    );
    if (path != null) {
      _snack('已保存 $fileName${note == null ? '' : '（$note）'}');
    }
  }

  Future<void> _exportAllPlaylists() => _guarded(() async {
    try {
      await _saveTextFile(
        '清聆歌单.json',
        PlaylistTransferService.exportJson(PlaylistService.playlists.value),
      );
    } catch (e) {
      AppLog.error('playlist export all failed', e);
      _snack('导出失败，详情见诊断导出');
    }
  });

  Future<void> _exportOnePlaylist() => _guarded(_exportOnePlaylistInner);

  Future<void> _exportOnePlaylistInner() async {
    final playlists = PlaylistService.playlists.value;
    final picked = await showDialog<Playlist>(
      context: context,
      builder: (c) => QDialog(
        title: const Text('导出歌单'),
        content: SizedBox(
          width: double.maxFinite,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 420),
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final pl in playlists)
                  QRow(
                    title: pl.name,
                    subtitle: '${pl.entries.length} 首 · M3U8',
                    onTap: () => Navigator.pop(c, pl),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          QButton(label: '取消', secondary: true, onTap: () => Navigator.pop(c)),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    try {
      final result = PlaylistTransferService.exportM3u8Detailed(picked);
      await _saveTextFile(
        '${_safeFileName(picked.name)}.m3u8',
        result.content,
        note: result.skipped > 0 ? '${result.skipped} 首无法写入 M3U8 已跳过' : null,
      );
    } catch (e) {
      AppLog.error('playlist export one failed', e);
      _snack('导出失败，详情见诊断导出');
    }
  }

  Future<void> _importPlaylist() => _guarded(_importPlaylistInner);

  Future<void> _importPlaylistInner() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['m3u8', 'm3u', 'json', 'txt'],
    );
    final path = result?.files.single.path;
    if (path == null || !mounted) return;
    try {
      final parsed = await PlaylistTransferService.parseFile(
        path,
        widget.coordinator.allSongs,
      );
      if (!mounted) return;
      final names = parsed.playlists.map((p) => p.name).join('、');
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => QDialog(
          title: const Text('导入歌单'),
          content: Text(
            '$names\n共 ${parsed.songCount} 首'
            '${parsed.skipped > 0 ? '，${parsed.skipped} 首未找到将跳过' : ''}\n'
            '「我喜欢」会并入现有收藏，自建歌单新建不覆盖。',
          ),
          actions: [
            QButton(
              label: '取消',
              secondary: true,
              onTap: () => Navigator.pop(c, false),
            ),
            QButton(label: '导入', onTap: () => Navigator.pop(c, true)),
          ],
        ),
      );
      if (ok != true || !mounted) return;
      final r = await PlaylistService.importTransfer(parsed.playlists);
      _snack(
        '导入完成：新建歌单 ${r.playlistsAdded} 个'
        '${r.favoritesAdded > 0 ? '，我喜欢并入 ${r.favoritesAdded} 首' : ''}'
        '${parsed.skipped > 0 ? '，跳过 ${parsed.skipped} 首' : ''}',
      );
    } on FormatException catch (e) {
      AppLog.warn('playlist import format rejected', e);
      _snack(playlistImportErrorText(e));
    } catch (e) {
      AppLog.error('playlist import failed', e);
      _snack('导入失败，详情见诊断导出');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: _busy,
      builder: (context, busy, _) => _Row(
        title: '数据',
        subtitle: busy ? '正在处理…' : '备份、歌单导入导出、存放位置与缓存',
        trailing: const QChevron(),
        onTap: () => Navigator.push(
          context,
          QSlidePageRoute(
            builder: (_) => DataScreen(
              busy: _busy,
              onExport: _export,
              onImportList: _importFromList,
              onImportFile: _importFromFile,
              onImportPlaylist: _importPlaylist,
              onLinkImportPlaylist: () => Navigator.push(
                context,
                QSlidePageRoute(
                  builder: (_) =>
                      LinkImportPage(coordinator: widget.coordinator),
                ),
              ),
              onExportAllPlaylists: _exportAllPlaylists,
              onExportOnePlaylist: _exportOnePlaylist,
            ),
          ),
        ),
      ),
    );
  }
}

/// 数据二级页：备份与恢复、歌单、存放位置、缓存，小标题分组。
/// [busy] 由数据入口持有：任一操作（含文件选择/确认弹窗期间）
/// 进行中时各行禁用并显示处理中，连点不叠弹层。
class DataScreen extends StatefulWidget {
  const DataScreen({
    super.key,
    required this.busy,
    required this.onExport,
    required this.onImportList,
    required this.onImportFile,
    required this.onImportPlaylist,
    required this.onLinkImportPlaylist,
    required this.onExportAllPlaylists,
    required this.onExportOnePlaylist,
  });
  final ValueListenable<bool> busy;
  final Future<void> Function() onExport;
  final Future<void> Function() onImportList;
  final Future<void> Function() onImportFile;
  final Future<void> Function() onImportPlaylist;
  final VoidCallback onLinkImportPlaylist;
  final Future<void> Function() onExportAllPlaylists;
  final Future<void> Function() onExportOnePlaylist;

  @override
  State<DataScreen> createState() => _DataScreenState();
}

class _DataScreenState extends State<DataScreen> {
  /// 链接导入连点防叠页（页面打开后本页不可点，只挡双击间隔）。
  bool _linkOpen = false;

  void _openLinkImport() {
    if (_linkOpen) return;
    _linkOpen = true;
    widget.onLinkImportPlaylist();
    // 只挡双击间隔，过期自动复位。
    Future<void>.delayed(const Duration(milliseconds: 350), () {
      if (mounted) setState(() => _linkOpen = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    return QPage(
      title: '数据',
      child: ValueListenableBuilder<bool>(
        valueListenable: widget.busy,
        builder: (context, busy, _) {
          // busy 时行禁用且副标题明示处理中，不静默吞点击。
          _Row row(String title, String subtitle, VoidCallback? onTap) => _Row(
            title: title,
            subtitle: busy ? '正在处理…' : subtitle,
            onTap: busy ? null : onTap,
          );
          return ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
            children: [
              QCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const QSection('备份与恢复'),
                    row(
                      '导出备份',
                      '全部设置、忽略分组、导出清单与回收站记录（不含回收站音频）',
                      widget.onExport,
                    ),
                    row('从备份恢复', '从数据目录的备份子目录选择', widget.onImportList),
                    row('选择文件恢复', '从其他位置选择备份 JSON', widget.onImportFile),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              QCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const QSection('歌单'),
                    row(
                      '导入歌单',
                      'M3U8 / M3U / 清聆 JSON，按曲库自动对齐',
                      widget.onImportPlaylist,
                    ),
                    row(
                      '链接导入歌单',
                      '粘贴歌单链接，由已导入的音源插件解析',
                      _linkOpen ? null : _openLinkImport,
                    ),
                    row(
                      '导出全部歌单',
                      '清聆 JSON，含「我喜欢」，可完整导入回来',
                      widget.onExportAllPlaylists,
                    ),
                    row('导出单个歌单', 'M3U8，其他播放器也能打开', widget.onExportOnePlaylist),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              QCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [const QSection('存放位置'), const DataDirTile()],
                ),
              ),
              const SizedBox(height: 14),
              QCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const QSection('缓存'),
                    _Row(
                      title: '数据概览',
                      subtitle: '应用整体占用与缓存清理',
                      onTap: () => Navigator.push(
                        context,
                        QSlidePageRoute(
                          builder: (_) => const DataOverviewScreen(),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 我的页外观入口：全部外观项收缩到二级页，我的页只留这一行。
class AppearanceTile extends StatelessWidget {
  const AppearanceTile({super.key});
  @override
  Widget build(BuildContext context) => _Row(
    title: '外观',
    subtitle: '高亮色、昼夜、字体、封面与流光',
    onTap: () => Navigator.push(
      context,
      QSlidePageRoute(builder: (_) => const AppearanceScreen()),
    ),
  );
}

/// 外观二级页：主题 / 播放页 / 整理页，小标题分组。
class AppearanceScreen extends StatelessWidget {
  const AppearanceScreen({super.key});
  @override
  Widget build(BuildContext context) {
    return QPage(
      title: '外观',
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
        children: [
          QCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const QSection('主题'),
                const AccentColorTile(),
                const ThemeModeTile(),
                const FontFamilyTile(),
              ],
            ),
          ),
          const SizedBox(height: 14),
          QCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const QSection('播放页'),
                const CoverLightTile(),
                const FluidBackgroundTile(),
              ],
            ),
          ),
          const SizedBox(height: 14),
          QCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [const QSection('整理页'), const DashboardStyleTile()],
            ),
          ),
        ],
      ),
    );
  }
}

/// 睡眠定时选择：关闭 / 播完本首 / 10~90 分钟。
Future<void> showSleepTimerMenu(BuildContext context) async {
  final player = PlayerService.instance;
  final choice = await qShowMenu<String>(
    context,
    items: [
      if (player.sleepTimerActive) const QMenuItem('off', '关闭定时', danger: true),
      const QMenuItem('after', '播完本首'),
      for (final m in [10, 20, 30, 45, 60, 90]) QMenuItem('$m', '$m 分钟后'),
    ],
  );
  if (choice == null || !context.mounted) return;
  if (choice == 'off') {
    player.cancelSleepTimer();
    qSnack(context, '睡眠定时已关闭');
  } else if (choice == 'after') {
    player.setSleepTimer(afterCurrent: true);
    qSnack(context, '播完本首后暂停');
  } else {
    final minutes = int.parse(choice);
    player.setSleepTimer(after: Duration(minutes: minutes));
    qSnack(context, '$minutes 分钟后暂停');
  }
}

String sleepTimerLabel(PlayerService player) {
  if (player.sleepAfterCurrent) return '本首后';
  final left = player.sleepRemaining;
  if (left == null) return '';
  final minutes = (left.inSeconds / 60).ceil();
  return minutes >= 60 ? '${minutes ~/ 60}时${minutes % 60}分' : '$minutes分';
}

/// 我的页播放入口：响度、睡眠定时、歌词。
class PlaybackTile extends StatelessWidget {
  const PlaybackTile({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: SettingsService.loudnessNormalizationNotifier,
    builder: (context, loudness, _) => ListenableBuilder(
      listenable: PlayerService.instance,
      builder: (context, _) {
        final player = PlayerService.instance;
        return _Row(
          title: '播放',
          subtitle: [
            '响度标准化${loudness ? '开' : '关'}',
            if (player.sleepTimerActive) '睡眠定时 ${sleepTimerLabel(player)}',
            '封面加歌词',
          ].join(' · '),
          trailing: const QChevron(),
          onTap: () => Navigator.push(
            context,
            QSlidePageRoute(builder: (_) => const PlaybackScreen()),
          ),
        );
      },
    ),
  );
}

/// 播放二级页：声音 / 定时 / 歌词，小标题分组。
class PlaybackScreen extends StatelessWidget {
  const PlaybackScreen({super.key});
  @override
  Widget build(BuildContext context) {
    return QPage(
      title: '播放',
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
        children: [
          QCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const QSection('声音'),
                ValueListenableBuilder<bool>(
                  valueListenable:
                      SettingsService.loudnessNormalizationNotifier,
                  builder: (context, enabled, _) => _Row(
                    title: '响度标准化',
                    subtitle: enabled ? '已开启：安静的歌抬、响的歌压，切歌音量更齐' : '已关闭：按原音量播放',
                    trailing: QSwitch(
                      value: enabled,
                      onChanged: (v) =>
                          SettingsService.loudnessNormalizationNotifier.value =
                              v,
                    ),
                  ),
                ),
                ValueListenableBuilder<bool>(
                  valueListenable: SettingsService.uninterruptedNotifier,
                  builder: (context, enabled, _) => _Row(
                    title: '不被打断',
                    subtitle: enabled
                        ? '已开启：其他应用出声时音乐不暂停、不压低'
                        : '已关闭：被其他应用打断时暂停，结束后自动续播',
                    trailing: QSwitch(
                      value: enabled,
                      onChanged: (v) =>
                          SettingsService.uninterruptedNotifier.value = v,
                    ),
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
                const QSection('定时'),
                ListenableBuilder(
                  listenable: PlayerService.instance,
                  builder: (context, _) {
                    final player = PlayerService.instance;
                    return Builder(
                      builder: (btnContext) => _Row(
                        title: '睡眠定时',
                        subtitle: player.sleepTimerActive
                            ? '将在${player.sleepAfterCurrent ? '本首播完' : '${sleepTimerLabel(player)}后'}暂停'
                            : '到时自动暂停播放',
                        trailing: const QChevron(),
                        onTap: () => showSleepTimerMenu(btnContext),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          QCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [const QSection('歌词'), const CoverLyricsTile()],
            ),
          ),
        ],
      ),
    );
  }
}

/// 外观对象：昼夜模式直接操作。

class ThemeModeTile extends StatelessWidget {
  const ThemeModeTile({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ThemeMode>(
    valueListenable: SettingsService.themeModeNotifier,
    builder: (context, mode, _) => _Row(
      title: '昼夜模式',
      subtitle: '跟随系统 / 浅色 / 深色',
      trailing: QDropdown<ThemeMode>(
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

/// 我的页外观对象：高亮色色点，全界面跟随。
class AccentColorTile extends StatelessWidget {
  const AccentColorTile({super.key});
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const _Row(title: '高亮色', subtitle: '点色点全界面跟随', pressable: true),
      const Padding(
        padding: EdgeInsets.fromLTRB(12, 2, 12, 14),
        child: QAccentDots(),
      ),
    ],
  );
}

/// 我的页外观对象：字体下拉（MiSans / 系统字体）。
class FontFamilyTile extends StatelessWidget {
  const FontFamilyTile({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<String>(
    valueListenable: SettingsService.fontFamilyNotifier,
    builder: (context, font, _) => _Row(
      title: '字体',
      subtitle: 'MiSans 或跟随系统字体',
      trailing: QDropdown<String>(
        value: font,
        options: const {'MiSans': 'MiSans', 'system': '系统字体'},
        onChanged: (v) => SettingsService.fontFamilyNotifier.value = v,
      ),
    ),
  );
}

/// 我的页外观对象：仪表盘样式直接选择（默认几何 / 深蓝夜空 / 黑胶唱片）。
class DashboardStyleTile extends StatelessWidget {
  const DashboardStyleTile({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<String>(
    valueListenable: SettingsService.dashboardStyleNotifier,
    builder: (context, style, _) => _Row(
      title: '仪表盘样式',
      subtitle: '整理页仪表盘图案',
      trailing: QDropdown<String>(
        value: style,
        options: const {'geometry': '默认几何', 'night': '深蓝夜空', 'vinyl': '黑胶唱片'},
        onChanged: (v) => SettingsService.dashboardStyleNotifier.value = v,
      ),
    ),
  );
}

/// 我的页外观对象：预测性返回开关（默认关）。
class PredictiveBackTile extends StatelessWidget {
  const PredictiveBackTile({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: SettingsService.predictiveBackNotifier,
    builder: (context, enabled, _) => _Row(
      title: '预测性返回',
      subtitle: enabled ? '返回手势跟手预览上一页' : '普通返回动画，不跟手',
      trailing: QSwitch(
        value: enabled,
        onChanged: (v) => SettingsService.predictiveBackNotifier.value = v,
      ),
    ),
  );
}

/// 我的页外观对象：封面加歌词开关（默认开，只控制歌词样式二）。
class CoverLyricsTile extends StatelessWidget {
  const CoverLyricsTile({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: SettingsService.coverLyricsNotifier,
    builder: (context, enabled, _) => _Row(
      title: '封面加歌词',
      subtitle: enabled ? '点封面显示封面加歌词样式' : '点封面直接进全屏歌词',
      trailing: QSwitch(
        value: enabled,
        onChanged: (v) => SettingsService.coverLyricsNotifier.value = v,
      ),
    ),
  );
}

/// 我的页外观对象：封面光效（镜面单束默认 / 柔和多光）。
class CoverLightTile extends StatelessWidget {
  const CoverLightTile({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<String>(
    valueListenable: SettingsService.coverLightNotifier,
    builder: (context, style, _) => _Row(
      title: '封面光效',
      subtitle: '拖动封面时的反光样式',
      trailing: QDropdown<String>(
        value: style,
        options: const {'mirror': '镜面', 'soft': '柔和多光'},
        onChanged: (v) => SettingsService.coverLightNotifier.value = v,
      ),
    ),
  );
}

/// 我的页外观对象：流光背景开关（默认关）。
class FluidBackgroundTile extends StatelessWidget {
  const FluidBackgroundTile({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: SettingsService.fluidBackgroundNotifier,
    builder: (context, enabled, _) => _Row(
      title: '流光背景',
      subtitle: enabled ? '播放页背景随封面取色流动' : '播放页使用纯色背景',
      trailing: QSwitch(
        value: enabled,
        onChanged: (v) => SettingsService.fluidBackgroundNotifier.value = v,
      ),
    ),
  );
}

/// 关于页应用更新：启动检查更新直接操作。
class UpdateCheckTile extends StatelessWidget {
  const UpdateCheckTile({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: SettingsService.updateCheckOnStartupNotifier,
    builder: (context, enabled, _) => _Row(
      title: '启动时检查更新',
      subtitle: enabled ? '启动时自动查新版' : '启动时不检查更新',
      trailing: QSwitch(
        value: enabled,
        onChanged: (v) =>
            SettingsService.updateCheckOnStartupNotifier.value = v,
      ),
    ),
  );
}

/// 整理页结果区：忽略分组逐条恢复。
class IgnoredGroupsTile extends StatelessWidget {
  const IgnoredGroupsTile({super.key});
  @override
  Widget build(BuildContext context) => ValueListenableBuilder<Set<String>>(
    valueListenable: IgnoreService.ignored,
    builder: (context, ignored, _) => _Row(
      title: '忽略的分组',
      subtitle: ignored.isEmpty
          ? '无，被忽略的分组不再出现在扫描结果中'
          : '${ignored.length} 组被忽略，点击逐条恢复',
      trailing: QButton(
        label: '查看',
        secondary: true,
        compact: true,
        onTap: ignored.isEmpty ? null : () => _showIgnoredGroupsDialog(context),
      ),
      onTap: ignored.isEmpty ? null : () => _showIgnoredGroupsDialog(context),
    ),
  );
}
