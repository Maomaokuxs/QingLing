import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../ui/qingling_ui.dart';

class _LicenseItem {
  const _LicenseItem(this.name, this.author, [this.packageName]);
  final String name;
  final String author;
  final String? packageName;
}

const _groups = <String, List<_LicenseItem>>{
  'GPL-3.0': [_LicenseItem('prism_ui', 'chen08209', 'prism_ui')],
  'MIT': [
    _LicenseItem('just_audio', 'Ryan Heise', 'just_audio'),
    _LicenseItem('audio_service', 'Ryan Heise', 'audio_service'),
    _LicenseItem('audio_session', 'Ryan Heise', 'audio_session'),
    _LicenseItem('audioplayers', 'Blue Fire', 'audioplayers'),
    _LicenseItem('permission_handler', 'Baseflow', 'permission_handler'),
    _LicenseItem('file_picker', 'Miguel Ruivo', 'file_picker'),
    _LicenseItem(
      'flutter_js_runtime',
      'flutter_js_runtime contributors',
      'flutter_js_runtime',
    ),
  ],
  'Apache-2.0': [
    _LicenseItem('mingcute_flutter', 'MingCute', 'mingcute_flutter'),
  ],
  'BSD-3-Clause': [
    _LicenseItem('crypto', 'Dart', 'crypto'),
    _LicenseItem('path_provider', 'Flutter', 'path_provider'),
    _LicenseItem('shared_preferences', 'Flutter', 'shared_preferences'),
    _LicenseItem('package_info_plus', 'Flutter Community', 'package_info_plus'),
  ],
  'MiSans 字体许可': [_LicenseItem('MiSans', '小米')],
};

/// 开源许可：只列直接组件与 MiSans，按协议分组，点行看完整文本。
class LicensesScreen extends StatelessWidget {
  const LicensesScreen({super.key});

  Future<String> _fullText(_LicenseItem item) async {
    if (item.packageName == null) {
      return 'MiSans 字体由小米提供。清聆在应用内使用 MiSans 字体，并在此注明。字体文件不单独再分发。';
    }
    final texts = <String>[];
    await for (final entry in LicenseRegistry.licenses) {
      if (entry.packages.contains(item.packageName)) {
        texts.add(entry.paragraphs.map((p) => p.text).join('\n\n'));
      }
    }
    return texts.isEmpty ? '未找到该组件的许可文本。' : texts.join('\n\n---\n\n');
  }

  @override
  Widget build(BuildContext context) {
    return QPage(
      title: '开源许可',
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          for (final group in _groups.entries) ...[
            QSection(group.key),
            QCard(
              child: Column(
                children: [
                  for (final item in group.value)
                    QRow(
                      title: item.name,
                      subtitle: item.author,
                      trailing: const QChevron(),
                      onTap: () async {
                        final text = await _fullText(item);
                        if (!context.mounted) return;
                        Navigator.push(
                          context,
                          QSlidePageRoute(
                            builder: (_) => QPage(
                              title: item.name,
                              child: ListView(
                                padding: const EdgeInsets.fromLTRB(
                                  20,
                                  12,
                                  20,
                                  32,
                                ),
                                children: [
                                  Text(
                                    item.author,
                                    style: QTokens.of(context).caption,
                                  ),
                                  const SizedBox(height: 16),
                                  SelectableText(text),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
            const SizedBox(height: 14),
          ],
        ],
      ),
    );
  }
}
