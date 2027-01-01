import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/app_log.dart';
import '../services/data_overview_service.dart';
import '../ui/qingling_ui.dart';
import 'online_screen.dart';
import 'trash_screen.dart';

/// 数据概览页：应用整体占用环图 + 分类列表，
/// 样式参考目录统计。缓存可单独/一键清理（二次确认），
/// 我的数据只展示、点进各自管理页，不给一键清。
class DataOverviewScreen extends StatefulWidget {
  const DataOverviewScreen({super.key, this.loader, this.clearer});

  /// 测试注入统计结果；生产走 [DataOverviewService.collect]。
  final Future<List<DataOverviewItem>> Function()? loader;

  /// 测试注入清理结果（入参 null 为全部缓存）；生产走
  /// [DataOverviewService.clear] / clearAllCaches。
  final Future<int> Function(DataItemKind? kind)? clearer;

  @override
  State<DataOverviewScreen> createState() => _DataOverviewScreenState();
}

class _DataOverviewScreenState extends State<DataOverviewScreen> {
  List<DataOverviewItem>? _items;
  bool _busy = false;

  // 首次统计失败标记：显示错误态+重试，不无限转圈。
  // 已有数据时刷新失败保留旧数据，只弹提示。
  bool _loadFailed = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload({bool notifyFailure = true}) async {
    try {
      final items = await (widget.loader ?? DataOverviewService.collect)();
      if (mounted) {
        setState(() {
          _items = items;
          _loadFailed = false;
        });
      }
    } catch (e) {
      AppLog.error('data overview collect failed', e);
      if (!mounted) return;
      if (_items == null) {
        setState(() => _loadFailed = true);
      } else if (notifyFailure) {
        qSnack(context, '数据概览刷新失败，显示的是上次统计');
      }
    }
  }

  static String fmt(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }

  static IconData _icon(DataItemKind kind) => switch (kind) {
    DataItemKind.onlineCache => QIcons.online,
    DataItemKind.coverThumbs => QIcons.image,
    DataItemKind.scanCache => QIcons.radar,
    DataItemKind.updateApk => QIcons.download,
    DataItemKind.logs => QIcons.list,
    DataItemKind.downloads => QIcons.music,
    DataItemKind.trash => QIcons.recycle,
    DataItemKind.backup => QIcons.backup,
    DataItemKind.lists => QIcons.list,
    DataItemKind.plugins => QIcons.sourcePlugin,
    DataItemKind.prefs => QIcons.settings,
  };

  /// 环图瓣色：缓存用高亮色深浅，我的数据用中性灰阶。
  static Color _color(QTokens t, DataOverviewItem item, int indexInGroup) {
    if (item.cleanable) {
      const alphas = [1.0, 0.72, 0.52, 0.36, 0.24];
      final a = alphas[indexInGroup.clamp(0, alphas.length - 1)];
      return Color.alphaBlend(t.primary.withValues(alpha: a), t.card);
    }
    const alphas = [0.75, 0.58, 0.44, 0.34, 0.26, 0.2];
    final a = alphas[indexInGroup.clamp(0, alphas.length - 1)];
    return Color.alphaBlend(t.muted.withValues(alpha: a), t.card);
  }

  Future<void> _confirmClear(DataOverviewItem? item, int cacheTotal) async {
    if (_busy) return;
    final title = item == null ? '清理全部缓存？' : '清理${item.name}？';
    final body = item == null
        ? '将删除在线缓存、封面缩略图、扫描缓存、更新安装包与日志，'
              '共释放 ${fmt(cacheTotal)}。下载歌曲、回收站、备份和各项设置'
              '不会被清除；下次扫描与封面加载会变慢一些。'
        : '将释放 ${fmt(item.bytes)}。${item.cleanNote}';
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => QDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          QButton(
            label: '取消',
            secondary: true,
            onTap: () => Navigator.pop(c, false),
          ),
          QButton(
            label: '清除',
            danger: true,
            onTap: () => Navigator.pop(c, true),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final freed = widget.clearer != null
          ? await widget.clearer!(item?.kind)
          : item == null
          ? await DataOverviewService.clearAllCaches()
          : await DataOverviewService.clear(item.kind);
      // 清理后刷新统计；刷新失败保留旧数据，
      // 不用第二条提示盖掉清理结果。
      await _reload(notifyFailure: false);
      if (!mounted) return;
      qSnack(context, freed > 0 ? '已清理，释放 ${fmt(freed)}' : '没有释放空间，占用未变化');
    } catch (e) {
      AppLog.error('data overview clear failed', e);
      // 清理中途失败可能已释放一部分：刷新统计如实反映，
      // 提示只报失败，不虚报已清理。
      await _reload(notifyFailure: false);
      if (mounted) qSnack(context, '清理失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 只有真有对应管理页的才给跳转：回收站、音源插件。
  /// 下载歌曲/备份与诊断/清单/设置与歌单没有单独的清理页，
  /// 不设计跳转（真机反馈：点了只是退回上一级，像坏了）。
  bool _hasPage(DataItemKind kind) =>
      kind == DataItemKind.trash || kind == DataItemKind.plugins;

  void _openDataItem(DataOverviewItem item) {
    switch (item.kind) {
      case DataItemKind.trash:
        Navigator.push(
          context,
          QSlidePageRoute(builder: (_) => const TrashScreen()),
        ).then((_) => _reload());
      case DataItemKind.plugins:
        Navigator.push(
          context,
          QSlidePageRoute(builder: (_) => const SourceSettingsPage()),
        ).then((_) => _reload());
      default:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final items = _items;
    return QPage(
      title: '数据概览',
      child: items != null
          ? _body(t, items)
          : _loadFailed
          ? QEmpty(
              '数据概览统计失败。\n点重试重新统计。',
              icon: QIcons.warning,
              actionLabel: '重试',
              onAction: _reload,
            )
          : const Center(child: CircularProgressIndicator()),
    );
  }

  Widget _body(QTokens t, List<DataOverviewItem> items) {
    final total = items.fold(0, (a, i) => a + i.bytes);
    final caches = items.where((i) => i.cleanable).toList()
      ..sort((a, b) => b.bytes.compareTo(a.bytes));
    final datas = items.where((i) => !i.cleanable).toList()
      ..sort((a, b) => b.bytes.compareTo(a.bytes));
    final cacheTotal = caches.fold(0, (a, i) => a + i.bytes);
    final dataTotal = datas.fold(0, (a, i) => a + i.bytes);
    final sorted = [...items]..sort((a, b) => b.bytes.compareTo(a.bytes));
    Color colorOf(DataOverviewItem item) => _color(
      t,
      item,
      item.cleanable ? caches.indexOf(item) : datas.indexOf(item),
    );

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        QCard(
          padding: const EdgeInsets.fromLTRB(14, 16, 14, 14),
          child: Column(
            children: [
              SizedBox(
                height: 210,
                width: double.infinity,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    CustomPaint(
                      size: const Size(double.infinity, 210),
                      painter: _OverviewDonutPainter(
                        segments: [
                          for (final i in sorted)
                            if (i.bytes > 0)
                              (
                                fraction: total == 0 ? 0.0 : i.bytes / total,
                                color: colorOf(i),
                                label: i.name,
                              ),
                        ],
                        emptyColor: t.selected,
                        labelStyle: TextStyle(
                          fontSize: 12,
                          color: t.text,
                          height: 1.3,
                        ),
                        lineColor: t.muted,
                      ),
                    ),
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          fmt(total),
                          style: TextStyle(
                            fontSize: 23,
                            fontWeight: FontWeight.w800,
                            color: t.text,
                          ),
                        ),
                        Text(
                          items.any((i) => i.statFailed)
                              ? '已统计占用（部分统计失败）'
                              : '已统计占用',
                          style: t.caption,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 16,
                runSpacing: 4,
                children: [
                  for (final i in sorted.take(4))
                    _LegendDot(color: colorOf(i), label: i.name),
                  if (sorted.length > 4)
                    _LegendDot(color: t.neutralBadgeBg, label: '其他'),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                cacheTotal > 0
                    ? '其中可清理缓存 ${fmt(cacheTotal)}，清掉不影响歌曲与设置'
                    : '缓存已清理干净',
                style: t.caption,
              ),
            ],
          ),
        ),
        _SectionRow(title: '可清理缓存', sum: '共 ${fmt(cacheTotal)}'),
        QCard(
          child: Column(
            children: [
              for (final i in caches)
                _ItemRow(
                  item: i,
                  total: total,
                  icon: _icon(i.kind),
                  barColor: t.primary,
                  fmt: fmt,
                  trailing: QButton(
                    label: i.bytes > 0 ? '清理' : '已清理',
                    secondary: true,
                    compact: true,
                    onTap: i.bytes > 0 && !_busy
                        ? () => _confirmClear(i, cacheTotal)
                        : null,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        QButton(
          label: cacheTotal > 0 ? '一键清理全部缓存 · 释放 ${fmt(cacheTotal)}' : '缓存已清理',
          expand: true,
          onTap: cacheTotal > 0 && !_busy
              ? () => _confirmClear(null, cacheTotal)
              : null,
        ),
        _SectionRow(title: '我的数据', sum: '共 ${fmt(dataTotal)}'),
        QCard(
          child: Column(
            children: [
              for (final i in datas)
                _ItemRow(
                  item: i,
                  total: total,
                  icon: _icon(i.kind),
                  barColor: t.muted.withValues(alpha: 0.55),
                  fmt: fmt,
                  trailing: _hasPage(i.kind)
                      ? const QChevron()
                      : const SizedBox(width: 8),
                  onTap: _hasPage(i.kind) ? () => _openDataItem(i) : null,
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 14, 4, 0),
          child: Text(
            '「我的数据」是下载的歌曲、回收站、备份等，不会随清理缓存被删除；'
            '回收站与音源插件点行可进页面处理，其余只展示占用。'
            '本地曲库歌曲不在应用占用内。',
            style: t.caption.copyWith(height: 1.7),
          ),
        ),
      ],
    );
  }
}

class _SectionRow extends StatelessWidget {
  const _SectionRow({required this.title, required this.sum});
  final String title;
  final String sum;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 20, 4, 9),
      child: Row(
        children: [
          Text(title, style: t.sectionLabel),
          const Spacer(),
          Text(sum, style: t.caption),
        ],
      ),
    );
  }
}

class _LegendDot extends StatelessWidget {
  const _LegendDot({required this.color, required this.label});
  final Color color;
  final String label;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(label, style: TextStyle(fontSize: 12, color: t.text)),
      ],
    );
  }
}

class _ItemRow extends StatelessWidget {
  const _ItemRow({
    required this.item,
    required this.total,
    required this.icon,
    required this.barColor,
    required this.fmt,
    required this.trailing,
    this.onTap,
  });
  final DataOverviewItem item;
  final int total;
  final IconData icon;
  final Color barColor;
  final String Function(int) fmt;
  final Widget trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final frac = total == 0 ? 0.0 : item.bytes / total;
    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 12),
      child: Row(
        children: [
          QIconTile(icon, size: 42),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(child: Text(item.name, style: t.rowTitle)),
                    const SizedBox(width: 7),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: item.cleanable ? t.badgeBg : t.neutralBadgeBg,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        item.cleanable ? '可清理' : '我的数据',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: item.cleanable
                              ? t.badgeText
                              : t.neutralBadgeText,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  '${item.countLabel} · ${item.subtitle}',
                  style: t.rowSub,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: LinearProgressIndicator(
                    value: frac.clamp(0.015, 1.0),
                    minHeight: 5,
                    backgroundColor: t.neutralBadgeBg,
                    valueColor: AlwaysStoppedAnimation(barColor),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                fmt(item.bytes),
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: t.text,
                ),
              ),
              Text('${(frac * 100).toStringAsFixed(1)}%', style: t.caption),
            ],
          ),
          const SizedBox(width: 8),
          trailing,
        ],
      ),
    );
    if (onTap == null) return row;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: row,
    );
  }
}

/// 多瓣圆环图：与目录统计同规格（环外半径 62、环宽 30、
/// 顶部顺时针），前三大瓣牵引线标百分比与名称。
class _OverviewDonutPainter extends CustomPainter {
  const _OverviewDonutPainter({
    required this.segments,
    required this.emptyColor,
    required this.labelStyle,
    required this.lineColor,
  });
  final List<({double fraction, Color color, String label})> segments;
  final Color emptyColor;
  final TextStyle labelStyle;
  final Color lineColor;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    const ringOuter = 62.0;
    const ringWidth = 30.0;
    final ringR = ringOuter - ringWidth / 2;
    final rect = Rect.fromCircle(center: center, radius: ringR);
    if (segments.isEmpty) {
      canvas.drawCircle(
        center,
        ringR,
        Paint()
          ..color = emptyColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = ringWidth,
      );
      return;
    }
    var start = -math.pi / 2;
    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      final sweep = seg.fraction * 2 * math.pi;
      final paint = Paint()
        ..color = seg.color
        ..style = PaintingStyle.stroke
        ..strokeWidth = ringWidth;
      if (seg.fraction >= 0.999) {
        canvas.drawCircle(center, ringR, paint);
      } else if (sweep > 0.001) {
        canvas.drawArc(rect, start, sweep, false, paint);
      }
      if (i < 3 && seg.fraction > 0.02) {
        _drawLabel(canvas, size, center, ringOuter, start + sweep / 2, seg);
      }
      start += sweep;
    }
  }

  void _drawLabel(
    Canvas canvas,
    Size size,
    Offset center,
    double outerR,
    double midAngle,
    ({double fraction, Color color, String label}) seg,
  ) {
    final cosA = math.cos(midAngle);
    final sinA = math.sin(midAngle);
    final edge = Offset(center.dx + outerR * cosA, center.dy + outerR * sinA);
    final elbowR = outerR + 14;
    final elbow = Offset(center.dx + elbowR * cosA, center.dy + elbowR * sinA);
    final toRight = cosA >= 0;
    final end = Offset(elbow.dx + (toRight ? 12 : -12), elbow.dy);
    final linePaint = Paint()
      ..color = lineColor
      ..strokeWidth = 1;
    canvas.drawLine(edge, elbow, linePaint);
    canvas.drawLine(elbow, end, linePaint);
    final tp = TextPainter(
      text: TextSpan(
        text: '${(seg.fraction * 100).toStringAsFixed(1)}%\n${seg.label}',
        style: labelStyle,
      ),
      textDirection: TextDirection.ltr,
      textAlign: toRight ? TextAlign.left : TextAlign.right,
    );
    tp.layout();
    var dx = toRight ? end.dx + 4 : end.dx - 4 - tp.width;
    dx = dx.clamp(0.0, size.width - tp.width);
    var dy = (end.dy - tp.height / 2).clamp(0.0, size.height - tp.height);
    tp.paint(canvas, Offset(dx, dy));
  }

  @override
  bool shouldRepaint(covariant _OverviewDonutPainter old) =>
      old.segments != segments || old.emptyColor != emptyColor;
}
