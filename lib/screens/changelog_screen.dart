import 'package:flutter/material.dart';

import '../services/update_service.dart';
import '../ui/qingling_ui.dart';

/// 更新日志二级页（mock 定版）：玻璃返回 + 26 标题，图标块分组，
/// 版本折叠、最新展开、当前版本徽章，无分类标注。
/// 数据走 changelog.json（GitHub raw 失败切 Gitee 镜像）。
class ChangelogScreen extends StatefulWidget {
  const ChangelogScreen({super.key, required this.currentVersion, this.loader});

  final String currentVersion;

  /// 测试注入：不传走真实三路拉取。
  final Future<List<({String version, String date, List<String> notes})>>
  Function()?
  loader;

  @override
  State<ChangelogScreen> createState() => _ChangelogScreenState();
}

class _ChangelogScreenState extends State<ChangelogScreen> {
  List<({String version, String date, List<String> notes})>? _versions;
  final Set<int> _expanded = {0};

  @override
  void initState() {
    super.initState();
    (widget.loader ?? UpdateService.fetchChangelog)().then((list) {
      if (mounted) setState(() => _versions = list);
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final versions = _versions;
    return QPage(
      title: '关于',
      child: versions == null
          ? const QLoading(text: '正在拉取更新日志…')
          : versions.isEmpty
          ? const QEmpty('暂时拉不到更新日志，请检查网络。')
          : ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
              children: [
                Row(
                  children: [
                    const QIconTile(QIcons.clock, size: 36),
                    const SizedBox(width: 10),
                    Text('更新日志', style: t.titleMd),
                  ],
                ),
                const SizedBox(height: 12),
                Container(
                  decoration: BoxDecoration(
                    color: t.card,
                    borderRadius: BorderRadius.circular(24),
                  ),
                  child: Column(
                    children: [
                      for (var i = 0; i < versions.length; i++) ...[
                        if (i > 0)
                          Divider(
                            height: 0.5,
                            indent: 20,
                            endIndent: 20,
                            color: t.divider,
                          ),
                        _versionBlock(t, versions[i], i),
                      ],
                    ],
                  ),
                ),
              ],
            ),
    );
  }

  Widget _versionBlock(
    QTokens t,
    ({String version, String date, List<String> notes}) v,
    int index,
  ) {
    final open = _expanded.contains(index);
    final isCurrent = v.version == widget.currentVersion;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        GestureDetector(
          onTap: () => setState(
            () => open ? _expanded.remove(index) : _expanded.add(index),
          ),
          behavior: HitTestBehavior.opaque,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
            child: Row(
              children: [
                Text(v.version, style: t.titleMd),
                if (isCurrent) ...[
                  const SizedBox(width: 9),
                  const QBadge('当前'),
                ],
                const Spacer(),
                if (v.date.isNotEmpty)
                  Text(v.date, style: TextStyle(fontSize: 12, color: t.muted)),
                const SizedBox(width: 7),
                AnimatedRotation(
                  turns: open ? 0.5 : 0,
                  duration: const Duration(milliseconds: 220),
                  child: Icon(
                    QIcons.arrowDown,
                    size: 18,
                    color: open ? t.primary : t.muted,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (open)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 2, 20, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final note in v.notes)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 5,
                          height: 5,
                          margin: const EdgeInsets.fromLTRB(2, 8, 10, 0),
                          decoration: BoxDecoration(
                            color: t.primary,
                            shape: BoxShape.circle,
                          ),
                        ),
                        Expanded(
                          child: Text(
                            note,
                            style: TextStyle(
                              fontSize: 14,
                              height: 1.5,
                              color: t.text,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
