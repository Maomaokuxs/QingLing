import 'dart:math' show cos;

import 'package:flutter/material.dart';

import '../services/app_version.dart';
import '../services/lyrico_service.dart';
import '../services/update_service.dart';
import '../ui/qingling_ui.dart';
import '../widgets/update_prompt.dart';
import '../services/app_log.dart';
import '../services/diagnostics_service.dart';
import 'licenses_screen.dart';
import 'settings_screen.dart' show UpdateCheckTile;
import '../widgets/service_error_text.dart';

/// 关于页：图标背景画 + 版本 + 合并更新卡 + 列表入口（mock 定版）。
/// 图标必须用 assets/app_icon.png（即 android mipmap-xxxhdpi 的粗波浪图），
/// 不手画 SVG，保证跟桌面图标完全一致。
/// 版本号运行时读包信息（AppVersion），与 pubspec.yaml 同步，不手写。
class AboutScreen extends StatefulWidget {
  /// 问题反馈地址（GitHub Issues）。
  static const issuesUrl = 'https://github.com/Maomaokuxs/QingLing/issues';

  /// 测试注入：不传走真实更新服务与原生打开链接。
  final Future<UpdateCheckResult> Function()? checkUpdate;
  final Future<LatestInfoResult> Function()? latestInfo;
  final Future<void> Function(String url)? openUrl;

  const AboutScreen({
    super.key,
    this.checkUpdate,
    this.latestInfo,
    this.openUrl,
  });

  @override
  State<AboutScreen> createState() => _AboutScreenState();
}

class _AboutScreenState extends State<AboutScreen> {
  String _version = '';

  /// 两行各自的加载状态：转圈只出现在被点的那一行，互不串扰。
  bool _checking = false;
  bool _redownloading = false;

  bool get _busy => _checking || _redownloading;

  @override
  void initState() {
    super.initState();
    AppVersion.display().then((v) {
      if (mounted) setState(() => _version = v);
    });
  }

  /// 检查更新：查 GitHub 最新 release，与当前版本比对。
  Future<void> _checkUpdate() async {
    if (_busy) return;
    setState(() => _checking = true);
    final result = await (widget.checkUpdate ?? UpdateService.checkForUpdate)();
    if (!mounted) return;
    setState(() => _checking = false);
    switch (result.status) {
      case UpdateStatus.upToDate:
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('已是最新版本')));
      case UpdateStatus.noReleases:
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('暂无可用更新')));
      case UpdateStatus.error:
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '检查失败：${result.error == null ? '' : serviceErrorText(result.error!)}',
            ),
          ),
        );
      case UpdateStatus.available:
        showUpdatePrompt(context, result.info!);
    }
  }

  Future<void> _redownload() async {
    if (_busy) return;
    setState(() => _redownloading = true);
    final result = await (widget.latestInfo ?? UpdateService.latestInfo)();
    if (!mounted) return;
    setState(() => _redownloading = false);
    if (result.info == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.error == null
                ? '获取最新版本失败，请检查网络'
                : serviceErrorText(result.error!),
          ),
        ),
      );
      return;
    }
    await downloadAndInstallUpdate(context, result.info!);
  }

  /// 问题反馈：直接用浏览器打开 GitHub Issues，打不开时给提示。
  Future<void> _openFeedback() async {
    try {
      await (widget.openUrl ?? LyricoService.openUrl)(AboutScreen.issuesUrl);
    } catch (e) {
      AppLog.warn('about_screen error', e);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('打不开浏览器，请手动前往 github.com/Maomaokuxs/QingLing/issues'),
        ),
      );
    }
  }

  Future<void> _showChangelog() async {
    final notes = await UpdateService.fetchChangelogNotes(_version);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('更新日志 · $_version'),
        content: SingleChildScrollView(
          child: Text(notes.isEmpty ? '暂时拉不到更新日志，请检查网络。' : notes),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return QPage(
      title: '关于',
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
        children: [
          _AboutBanner(version: _version),
          const SizedBox(height: 18),
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: t.accentSoft,
              borderRadius: BorderRadius.circular(26),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '应用更新',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    color: t.text,
                  ),
                ),
                const SizedBox(height: 4),
                Text('检查新版本，或重新下载当前版本安装包。', style: t.rowSub),
                const SizedBox(height: 8),
                const UpdateCheckTile(),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: _UpdateButton(
                        label: '重新下载',
                        busy: _redownloading,
                        solid: false,
                        onTap: _redownload,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _UpdateButton(
                        label: '检查更新',
                        busy: _checking,
                        solid: true,
                        onTap: _checkUpdate,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          QCard(
            child: Column(
              children: [
                QRow(
                  leading: const QIconTile(QIcons.list),
                  title: '更新日志',
                  trailing: const QChevron(),
                  onTap: _showChangelog,
                ),
                QRow(
                  leading: const QIconTile(QIcons.scale),
                  title: '开源许可',
                  trailing: const QChevron(),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const LicensesScreen()),
                  ),
                ),
                QRow(
                  leading: const QIconTile(QIcons.feedback),
                  title: '问题反馈',
                  trailing: const QChevron(),
                  onTap: _openFeedback,
                ),
                QRow(
                  leading: const QIconTile(QIcons.bug),
                  title: '导出诊断',
                  subtitle: '日志与扫描摘要，可分享反馈问题',
                  trailing: const QChevron(),
                  onTap: () async {
                    final path = await DiagnosticsService.exportAndShare();
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            path == null ? '诊断导出失败' : '诊断已导出到 $path',
                          ),
                        ),
                      );
                    }
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 更新卡双胶囊：左重新下载（浅底）、右检查更新（高亮实底），
/// 转圈只出现在被点的那个按钮内。
class _UpdateButton extends StatelessWidget {
  const _UpdateButton({
    required this.label,
    required this.busy,
    required this.solid,
    required this.onTap,
  });
  final String label;
  final bool busy;
  final bool solid;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    final fg = solid ? Colors.white : t.primary;
    return Material(
      color: solid
          ? t.primary
          : (t.dark
                ? Colors.white.withValues(alpha: 0.10)
                : Colors.white.withValues(alpha: 0.75)),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          height: 50,
          alignment: Alignment.center,
          child: busy
              ? SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2, color: fg),
                )
              : Text(
                  label,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    color: fg,
                  ),
                ),
        ),
      ),
    );
  }
}

/// 关于页顶部背景画（mock）：浅高亮渐变 + 右上 Q 环同心弧 +
/// 底部双层声波线（金色点缀），应用图标居中柔光，版本号在画内下方。
class _AboutBanner extends StatelessWidget {
  const _AboutBanner({required this.version});
  final String version;

  /// 固定几何：画布高 212，图标 86 见方、顶距 28，
  /// 图标中心 = (画布宽/2, 71)，下缘 y=114；
  /// 波谷中心 x 与图标中心同为画布宽/2，波谷 y=124（图标下缘下方 10），
  /// 图标坐在波谷里被波浪托住；版本号顶约 y=163，不被波浪压。
  static const double height = 212;
  static const double iconSize = 86;
  static const double iconTop = 28;
  static const double troughY = 124;

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(30),
      child: Container(
        height: height,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [t.accentSoft, t.card, t.accentSoft],
            stops: const [0, 0.55, 1],
          ),
        ),
        child: Stack(
          children: [
            Positioned.fill(
              child: CustomPaint(painter: _BannerPainter(t.primary)),
            ),
            // 图标严格水平居中：Align topCenter 占满画布宽，
            // 不靠 Column 收缩宽度（旧版 Stack 默认左上对齐导致偏心）。
            Align(
              alignment: Alignment.topCenter,
              child: Padding(
                padding: const EdgeInsets.only(top: iconTop),
                child: Container(
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(28),
                    boxShadow: [
                      BoxShadow(
                        color: t.primary.withValues(alpha: 0.28),
                        blurRadius: 34,
                        offset: const Offset(0, 16),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(28),
                    child: Image.asset(
                      'assets/app_icon.png',
                      width: iconSize,
                      height: iconSize,
                      fit: BoxFit.cover,
                    ),
                  ),
                ),
              ),
            ),
            Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 18),
                child: Text(
                  version.isEmpty ? '版本 …' : '版本 $version',
                  style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                    color: t.text,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BannerPainter extends CustomPainter {
  const _BannerPainter(this.accent);
  final Color accent;
  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width - 40, -24);
    for (final (r, w, a) in [(95.0, 26.0, 0.16), (58.0, 18.0, 0.22)]) {
      canvas.drawCircle(
        center,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = w
          ..color = accent.withValues(alpha: a),
      );
    }
    // 波浪：波谷（最低点）严格落在画布水平中心，与图标中心同 x；
    // y = troughY - amp*(1-cos(2π(x-cx)/period))，中心处 y=troughY 最低，
    // 两侧对称升起，像托住坐在波谷里的图标。
    void wave(double troughY, Color color, double amp) {
      final cx = size.width / 2;
      final period = size.width * 1.5;
      final path = Path();
      for (var x = -10.0; x <= size.width + 10; x += 4) {
        final y =
            troughY - amp * (1 - cos(6.283185307179586 * (x - cx) / period));
        if (x == -10.0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 5
          ..strokeCap = StrokeCap.round
          ..color = color,
      );
    }

    wave(_AboutBanner.troughY, accent.withValues(alpha: 0.35), 20);
    wave(
      _AboutBanner.troughY + 14,
      const Color(0xFFFDC44A).withValues(alpha: 0.75),
      16,
    );
  }

  @override
  bool shouldRepaint(_BannerPainter old) => old.accent != accent;
}
