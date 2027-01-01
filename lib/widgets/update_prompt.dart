import 'package:flutter/material.dart';

import '../services/update_reminder.dart';
import '../services/update_service.dart';
import '../ui/qingling_ui.dart';
import 'service_error_text.dart';

/// 新版提示弹窗：版本号 + 更新说明，点「下载更新」后下载 APK 并调系统安装器。
/// 供关于页手动检查与启动自动检查共用。
/// [automatic] 为启动自动提醒时走节流：只有真有新版本才弹，
/// 同版本热修复不自动弹；同一远程版本每天最多弹一次，
/// 累计点「稍后」或关闭 3 次后该版本不再自动弹（手动检查不受影响）。
bool _updatePromptOpen = false;
bool _updateDownloading = false;

Future<void> showUpdatePrompt(
  BuildContext context,
  UpdateInfo info, {
  bool automatic = false,
}) async {
  if (automatic && info.isHotfix) return;
  // 自动与手动检查撞在一起只弹一个，不叠两层提示。
  if (_updatePromptOpen) return;
  _updatePromptOpen = true;
  try {
    await _showUpdatePromptInner(context, info, automatic: automatic);
  } finally {
    _updatePromptOpen = false;
  }
}

Future<void> _showUpdatePromptInner(
  BuildContext context,
  UpdateInfo info, {
  bool automatic = false,
}) async {
  // 更新日志优先读 changelog.json（GitHub 失败切 Gitee 镜像），
  // 拉不到回退 Release 说明。
  var notes = info.notes;
  final changelog = await UpdateService.fetchChangelogNotes(info.version);
  if (changelog.isNotEmpty) notes = changelog;
  if (!context.mounted) return;
  if (automatic) {
    if (!await UpdateReminder.shouldShowAutomatic(info)) return;
    if (!context.mounted) return;
    await UpdateReminder.markAutomaticShown(info);
    if (!context.mounted) return;
  }
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => QDialog(
      // 限高屏高 70%：标题与底部按钮固定，更新说明在中间滑动，
      // 说明再长也不把弹窗撑满屏、按钮不被挤出背景。
      maxHeightFraction: 0.7,
      // 左上角小字标远程版本号（新版与同版本修复都标），标题在其下，
      // 不与标题挤同一行、也不占按钮区。
      title: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            info.version.startsWith('v') ? info.version : 'v${info.version}',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: QTokens.of(c).muted,
            ),
          ),
          const SizedBox(height: 2),
          Text(info.isHotfix ? '此版本已修复' : '发现新版本'),
        ],
      ),
      content: _UpdateNotes(notes.isEmpty ? '本次更新没有附带说明。' : notes),
      actions: [
        QButton(
          label: '稍后',
          secondary: true,
          onTap: () => Navigator.pop(c, false),
        ),
        QButton(label: '下载更新', onTap: () => Navigator.pop(c, true)),
      ],
    ),
  );
  if (ok != true) {
    // 点「稍后」、点弹窗外或返回关闭都算一次稍后（仅自动提醒累计）。
    if (automatic) await UpdateReminder.recordAutomaticLater(info);
    return;
  }
  if (!context.mounted) return;
  await downloadAndInstallUpdate(context, info);
}

/// 更新说明滚动区：自带控制器配滚动条，内容超高时可滑动查看；
/// 滚动条只在滚动时显示，停下立即淡出、不常驻。
class _UpdateNotes extends StatefulWidget {
  const _UpdateNotes(this.notes);
  final String notes;
  @override
  State<_UpdateNotes> createState() => _UpdateNotesState();
}

class _UpdateNotesState extends State<_UpdateNotes> {
  final _controller = ScrollController();
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RawScrollbar(
      controller: _controller,
      thumbVisibility: false,
      timeToFade: Duration.zero,
      fadeDuration: const Duration(milliseconds: 200),
      thickness: 4,
      radius: const Radius.circular(2),
      thumbColor: QTokens.of(context).muted.withValues(alpha: 0.55),
      child: SingleChildScrollView(
        controller: _controller,
        child: Text(
          widget.notes,
          style: const TextStyle(fontSize: 13, height: 1.6),
        ),
      ),
    );
  }
}

/// 下载 APK（带进度弹窗）后调系统安装器。
/// 先取校验值：无校验文件直接提示拒绝自动安装，不白下载；
/// 获取校验失败、下载失败、校验不通过分别提示，不静默。
/// 下载完成自动关弹窗；点取消会中断下载。
Future<void> downloadAndInstallUpdate(
  BuildContext context,
  UpdateInfo info,
) async {
  if (_updateDownloading) return;
  _updateDownloading = true;
  try {
    await _downloadAndInstallInner(context, info);
  } finally {
    _updateDownloading = false;
  }
}

Future<void> _downloadAndInstallInner(
  BuildContext context,
  UpdateInfo info,
) async {
  final sha = await UpdateService.fetchExpectedSha256(info);
  if (!context.mounted) return;
  if (sha.missing) {
    qSnack(
      context,
      '此版本无校验文件，无法校验，已取消自动安装，请手动下载',
      duration: Duration(seconds: 5),
    );
    return;
  }
  if (sha.value == null) {
    qSnack(
      context,
      '获取校验文件失败：${sha.error == null ? '' : serviceErrorText(sha.error!)}',
    );
    return;
  }
  final expected = sha.value!;

  final progressNotifier = ValueNotifier<double>(0);
  final totalKnown = info.apkSizeBytes > 0;
  var dialogOpen = false;
  var cancelled = false;
  Object? downloadError;

  Future<String> tryDownload(String url, {bool viaProxy = false}) =>
      UpdateService.downloadApk(url, (received, total) {
        if (total > 0) {
          final v = received / total;
          progressNotifier.value = v.isFinite ? v.clamp(0.0, 1.0) : 0;
        }
      }, viaProxy: viaProxy);
  // 主源失败切镜像源；两源都失败（同走 TUN）再探活本地代理经代理重试。
  final downloadFuture =
      () async {
        // GitHub 优先，失败切 Gitee 镜像；两源都失败再经本地代理重试。
        final urls = UpdateService.downloadUrlOrder(info);
        Object? lastError;
        for (final url in urls) {
          try {
            progressNotifier.value = 0;
            return await tryDownload(url);
          } catch (e) {
            lastError = e;
          }
        }
        if (await UpdateService.probeProxy()) {
          for (final url in urls) {
            try {
              progressNotifier.value = 0;
              return await tryDownload(url, viaProxy: true);
            } catch (e) {
              lastError = e;
            }
          }
        }
        throw lastError ?? StateError('download failed');
      }().then<String?>((path) => path).catchError((Object e) {
        downloadError = e;
        return null;
      });

  // 完成回调只挂一次（不在 builder 里重复挂）：下载结束
  // 只关本弹窗一次，取消后迟到完成不再误关下层。
  BuildContext? dialogContext;
  downloadFuture.then((p) {
    final c = dialogContext;
    if (dialogOpen && c != null && c.mounted) {
      dialogOpen = false;
      Navigator.pop(c, p);
    }
  });
  final path = await showDialog<String?>(
    context: context,
    barrierDismissible: false,
    builder: (c) {
      dialogContext = c;
      dialogOpen = true;
      // 返回键不关下载弹窗：误关会被当成下载失败，
      // 完成回调还会再关一层。取消只走取消按钮。
      return PopScope(
        canPop: false,
        child: QDialog(
          title: Text('正在下载 ${info.version}'),
          content: ValueListenableBuilder<double>(
            valueListenable: progressNotifier,
            builder: (c2, p, _) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                QProgress(value: totalKnown ? p.clamp(0.0, 1.0) : null),
                const SizedBox(height: 8),
                Text(
                  totalKnown
                      ? '已下载 ${(p.clamp(0.0, 1.0) * 100).toStringAsFixed(0)}%'
                      : '正在下载…',
                  style: const TextStyle(fontSize: 12),
                ),
              ],
            ),
          ),
          actions: [
            QButton(
              label: '取消',
              secondary: true,
              onTap: () {
                if (cancelled || !dialogOpen) return;
                cancelled = true;
                dialogOpen = false;
                UpdateService.cancelDownload();
                Navigator.pop(c, null);
              },
            ),
          ],
        ),
      );
    },
  );
  // 退出动画结束后再释放，避免动画期监听已释放对象。
  Future<void>.delayed(
    const Duration(milliseconds: 350),
    progressNotifier.dispose,
  );
  if (!context.mounted) return;
  if (path == null) {
    if (cancelled) {
      qSnack(context, '已取消下载');
    } else {
      qSnack(
        context,
        '下载失败：${serviceErrorText(UpdateService.describeDownloadError(downloadError))}',
      );
    }
    return;
  }
  try {
    final okSha = await UpdateService.verifyApkSha256(path, expected);
    if (!context.mounted) return;
    if (!okSha) {
      qSnack(context, '安装包校验不通过，请重新下载');
      return;
    }
    final installed = await UpdateService.installApk(path);
    if (!context.mounted) return;
    if (!installed) {
      qSnack(context, '无法调起安装，请在系统设置中允许清聆安装未知应用后重试');
    }
  } catch (_) {
    if (context.mounted) qSnack(context, '校验或调起安装失败，请重试');
  }
}
