import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../main.dart';
import '../services/ignore_service.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('设置', style: TextStyle(fontWeight: FontWeight.bold)),
      ),
      body: ListView(
        children: [
          ValueListenableBuilder<bool>(
            valueListenable: fingerprintEnabledNotifier,
            builder: (context, enabled, _) => SwitchListTile(
              title: const Text('文件指纹匹配'),
              subtitle: Text(
                enabled
                    ? '已开启：识别文件名不同但内容相同的副本，扫描稍慢'
                    : '已关闭：跳过文件内容比对，扫描更快',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              value: enabled,
              onChanged: (v) => fingerprintEnabledNotifier.value = v,
              secondary: const Icon(Icons.fingerprint_rounded),
            ),
          ),
          const Divider(height: 1),
          ValueListenableBuilder<List<String>>(
            valueListenable: scanDirsNotifier,
            builder: (context, dirs, _) => ListTile(
              leading: const Icon(Icons.folder_open_rounded),
              title: const Text('扫描目录'),
              subtitle: Text(
                dirs.isEmpty ? '全部目录' : dirs.join('\n'),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              trailing: TextButton(
                onPressed: () => _showDirDialog(
                  context,
                  title: '选择扫描目录',
                  notifier: scanDirsNotifier,
                ),
                child: const Text('选择'),
              ),
              onTap: () => _showDirDialog(
                context,
                title: '选择扫描目录',
                notifier: scanDirsNotifier,
              ),
            ),
          ),
          const Divider(height: 1),
          ValueListenableBuilder<List<String>>(
            valueListenable: excludedDirsNotifier,
            builder: (context, dirs, _) => ListTile(
              leading: const Icon(Icons.folder_off_rounded),
              title: const Text('排除目录'),
              subtitle: Text(
                dirs.isEmpty ? '无' : dirs.join('\n'),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              trailing: TextButton(
                onPressed: () => _showDirDialog(
                  context,
                  title: '选择排除目录',
                  notifier: excludedDirsNotifier,
                ),
                child: const Text('选择'),
              ),
              onTap: () => _showDirDialog(
                context,
                title: '选择排除目录',
                notifier: excludedDirsNotifier,
              ),
            ),
          ),
          const Divider(height: 1),
          ValueListenableBuilder<int>(
            valueListenable: keepBestNotifier,
            builder: (context, keepN, _) => ListTile(
              leading: const Icon(Icons.playlist_add_check_rounded),
              title: const Text('每组保留最佳'),
              subtitle: Text(
                '自动勾选时，每组保留 $keepN 个音质最好的版本',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              trailing: SegmentedButton<int>(
                segments: const [
                  ButtonSegment(
                    value: 1,
                    label: Text('1', style: TextStyle(fontSize: 12)),
                  ),
                  ButtonSegment(
                    value: 2,
                    label: Text('2', style: TextStyle(fontSize: 12)),
                  ),
                  ButtonSegment(
                    value: 3,
                    label: Text('3', style: TextStyle(fontSize: 12)),
                  ),
                ],
                selected: {keepN},
                onSelectionChanged: (s) => keepBestNotifier.value = s.first,
                showSelectedIcon: false,
                style: const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ),
          ),
          const Divider(height: 1),
          ValueListenableBuilder<Set<String>>(
            valueListenable: IgnoreService.ignored,
            builder: (context, ignored, _) => ListTile(
              leading: const Icon(Icons.visibility_off_rounded),
              title: const Text('忽略的分组'),
              subtitle: Text(
                ignored.isEmpty
                    ? '无，被忽略的分组不再出现在扫描结果中'
                    : '${ignored.length} 组被忽略，不再出现在扫描结果中',
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
              trailing: TextButton(
                onPressed: ignored.isEmpty
                    ? null
                    : () => _confirmClearIgnored(context),
                child: const Text('清空'),
              ),
            ),
          ),
          const Divider(height: 1),
          ValueListenableBuilder<ThemeMode>(
            valueListenable: themeModeNotifier,
            builder: (context, mode, _) => ListTile(
              leading: Icon(switch (mode) {
                ThemeMode.light => Icons.light_mode_rounded,
                ThemeMode.dark => Icons.dark_mode_rounded,
                ThemeMode.system => Icons.brightness_auto_rounded,
              }),
              title: const Text('昼夜模式'),
              trailing: SegmentedButton<ThemeMode>(
                segments: const [
                  ButtonSegment(
                    value: ThemeMode.system,
                    label: Text('自动', style: TextStyle(fontSize: 12)),
                  ),
                  ButtonSegment(
                    value: ThemeMode.light,
                    label: Text('浅色', style: TextStyle(fontSize: 12)),
                  ),
                  ButtonSegment(
                    value: ThemeMode.dark,
                    label: Text('深色', style: TextStyle(fontSize: 12)),
                  ),
                ],
                selected: {mode},
                onSelectionChanged: (s) => themeModeNotifier.value = s.first,
                showSelectedIcon: false,
                style: const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ),
          ),
          const Divider(height: 1),
        ],
      ),
    );
  }
}

Future<void> _confirmClearIgnored(BuildContext context) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: const Text('恢复被忽略的分组'),
      content: const Text('清空后，这些分组在下次扫描时会重新出现。'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(c, true),
          child: const Text('清空'),
        ),
      ],
    ),
  );
  if (ok == true) {
    await IgnoreService.clear();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已清空，请重新扫描')),
      );
    }
  }
}

/// 通用的目录选择对话框：扫描目录 / 排除目录复用
Future<void> _showDirDialog(
  BuildContext context, {
  required String title,
  required ValueNotifier<List<String>> notifier,
}) async {
  final presets = [
    '/storage/emulated/0/Music',
    '/storage/emulated/0/Download',
    '/storage/emulated/0/Documents',
  ];
  final current = List<String>.from(notifier.value);
  final customCtrl = TextEditingController(
    text: current.where((p) => !presets.contains(p)).join('; '),
  );
  bool isAll = current.isEmpty;
  final selected = <String>{}..addAll(current);

  await showDialog(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx2, setState) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CheckboxListTile(
                title: const Text('全部目录', style: TextStyle(fontSize: 13)),
                value: isAll,
                onChanged: (v) {
                  setState(() {
                    isAll = v ?? true;
                    if (isAll) selected.clear();
                  });
                },
              ),
              const Divider(height: 8),
              for (final p in presets)
                CheckboxListTile(
                  title: Text(
                    p.split('/').last.isEmpty ? p : p.split('/').last,
                    style: const TextStyle(fontSize: 13),
                  ),
                  subtitle: Text(p, style: const TextStyle(fontSize: 10)),
                  value: !isAll && selected.contains(p),
                  onChanged: isAll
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
              const Divider(height: 12),
              TextField(
                controller: customCtrl,
                enabled: !isAll,
                decoration: const InputDecoration(
                  labelText: '自定义路径（; 分隔）',
                  hintText: '/storage/emulated/0/MyMusic',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
                style: const TextStyle(fontSize: 12),
                maxLines: 2,
              ),
              const SizedBox(height: 8),
              FilledButton.tonalIcon(
                onPressed: !isAll
                    ? () async {
                        final dir = await FilePicker.platform.getDirectoryPath(
                          dialogTitle: title,
                        );
                        if (dir != null) {
                          setState(() {
                            selected.add(dir);
                            final customs = selected
                                .where((p) => !presets.contains(p))
                                .toList();
                            customCtrl.text = customs.join('; ');
                          });
                        }
                      }
                    : null,
                icon: const Icon(Icons.folder_open_rounded, size: 16),
                label:
                    const Text('系统文件夹选择', style: TextStyle(fontSize: 12)),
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
              if (isAll) {
                notifier.value = [];
              } else {
                final custom = customCtrl.text
                    .split(';')
                    .map((e) => e.trim())
                    .where((e) => e.isNotEmpty)
                    .toList();
                notifier.value = {...selected, ...custom}.toList();
              }
              Navigator.pop(ctx);
            },
            child: const Text('确定'),
          ),
        ],
      ),
    ),
  );
}
