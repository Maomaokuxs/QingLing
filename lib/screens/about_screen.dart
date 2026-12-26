import 'package:flutter/material.dart';

import '../services/app_version.dart';
import '../services/lyrico_service.dart';
import '../services/update_service.dart';
import '../ui/qingling_ui.dart';
import '../widgets/update_prompt.dart';
import '../services/app_log.dart';
import '../widgets/service_error_text.dart';

/// 关于页：应用图标（真实应用图标 asset）+ 版本 + 简介 + 三行入口。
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

  static const _spinner = SizedBox(
    width: 18,
    height: 18,
    child: CircularProgressIndicator(strokeWidth: 2),
  );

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

  @override
  Widget build(BuildContext context) {
    final t = QTokens.of(context);
    return QPage(
      title: '关于',
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          const SizedBox(height: 20),
          Center(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(25),
              child: Image.asset(
                'assets/app_icon.png',
                width: 72,
                height: 72,
                fit: BoxFit.cover,
              ),
            ),
          ),
          const SizedBox(height: 14),
          Center(
            child: Text(
              '清聆',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w800,
                color: t.text,
              ),
            ),
          ),
          const SizedBox(height: 4),
          Center(
            child: Text(
              _version.isEmpty ? '版本 …' : '版本 $_version',
              style: t.caption,
            ),
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              '相似歌曲识别与低音质清理，帮你找出重复歌曲，释放存储空间。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, height: 1.7, color: t.muted),
            ),
          ),
          const SizedBox(height: 18),
          QCard(
            child: Column(
              children: [
                QRow(
                  leading: const QIconTile(QIcons.update),
                  title: '检查更新',
                  trailing: _checking ? _spinner : const QChevron(),
                  onTap: _checkUpdate,
                ),
                QRow(
                  leading: const QIconTile(QIcons.download),
                  title: '重新下载安装',
                  trailing: _redownloading ? _spinner : const QChevron(),
                  onTap: _redownload,
                ),
                QRow(
                  leading: const QIconTile(QIcons.scale),
                  title: '开源许可',
                  trailing: const QChevron(),
                  onTap: () => showLicensePage(
                    context: context,
                    applicationName: '清聆',
                    applicationVersion: _version,
                    applicationIcon: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: Image.asset(
                        'assets/app_icon.png',
                        width: 40,
                        height: 40,
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                ),
                QRow(
                  leading: const QIconTile(QIcons.feedback),
                  title: '问题反馈',
                  trailing: const QChevron(),
                  onTap: _openFeedback,
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          Center(child: Text('清聆 · 让音乐库更干净', style: t.caption)),
          const SizedBox(height: 6),
          Center(
            child: Text(
              '使用 MiSans 字体 · 图标 MingCute（Apache-2.0）',
              style: t.caption,
            ),
          ),
        ],
      ),
    );
  }
}
