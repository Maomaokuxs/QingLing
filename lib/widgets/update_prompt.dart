import 'package:flutter/material.dart';

import '../services/update_service.dart';
import '../ui/qingling_ui.dart';
import 'service_error_text.dart';

/// 新版提示弹窗：版本号 + 更新说明，点「下载更新」后下载 APK 并调系统安装器。
/// 供关于页手动检查与启动自动检查共用。
Future<void> showUpdatePrompt(BuildContext context, UpdateInfo info) async {
  // 更新日志优先读 changelog.json（GitHub 失败切 Gitee 镜像），
  // 拉不到回退 Release 说明。
  var notes = info.notes;
  final changelog = await UpdateService.fetchChangelogNotes(info.version);
  if (changelog.isNotEmpty) notes = changelog;
  if (!context.mounted) return;
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(info.isHotfix ? '此版本已修复' : '发现新版本 ${info.version}'),
      content: SingleChildScrollView(
        child: Text(
          notes.isEmpty ? '本次更新没有附带说明。' : notes,
          style: const TextStyle(fontSize: 13, height: 1.6),
        ),
      ),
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
  if (ok != true || !context.mounted) return;
  await downloadAndInstallUpdate(context, info);
}

/// 下载 APK（带进度弹窗）后调系统安装器。
/// 先取校验值：无校验文件直接提示拒绝自动安装，不白下载；
/// 获取校验失败、下载失败、校验不通过分别提示，不静默。
/// 下载完成自动关弹窗；点取消会中断下载。
Future<void> downloadAndInstallUpdate(
  BuildContext context,
  UpdateInfo info,
) async {
  final sha = await UpdateService.fetchExpectedSha256(info);
  if (!context.mounted) return;
  if (sha.missing) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('此版本无校验文件，无法校验，已取消自动安装，请手动下载'),
        duration: Duration(seconds: 5),
      ),
    );
    return;
  }
  if (sha.value == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '获取校验文件失败：${sha.error == null ? '' : serviceErrorText(sha.error!)}',
        ),
      ),
    );
    return;
  }
  final expected = sha.value!;

  final progressNotifier = ValueNotifier<double>(0);
  final totalKnown = info.apkSizeBytes > 0;
  var dialogOpen = false;
  var cancelled = false;
  Object? downloadError;

  Future<String> tryDownload(String url) =>
      UpdateService.downloadApk(url, (received, total) {
        if (total > 0) progressNotifier.value = received / total;
      });
  // 主源下载失败自动切镜像源（GitHub 与 Gitee 互为镜像）再试一次。
  final downloadFuture =
      () async {
        try {
          return await tryDownload(info.apkUrl);
        } catch (e) {
          if (info.mirrorApkUrl.isEmpty || info.mirrorApkUrl == info.apkUrl) {
            rethrow;
          }
          progressNotifier.value = 0;
          return tryDownload(info.mirrorApkUrl);
        }
      }().then<String?>((path) => path).catchError((Object e) {
        downloadError = e;
        return null;
      });

  final path = await showDialog<String?>(
    context: context,
    barrierDismissible: false,
    builder: (c) {
      dialogOpen = true;
      // 下载完成（成功或失败）即关掉本弹窗，带回结果
      downloadFuture.then((p) {
        if (dialogOpen && c.mounted) {
          dialogOpen = false;
          Navigator.pop(c, p);
        }
      });
      return AlertDialog(
        title: Text('正在下载 ${info.version}'),
        content: ValueListenableBuilder<double>(
          valueListenable: progressNotifier,
          builder: (c2, p, _) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LinearProgressIndicator(
                value: totalKnown ? p : null,
                minHeight: 8,
                borderRadius: BorderRadius.circular(999),
                color: QTokens.of(c2).primary,
                backgroundColor: QTokens.of(c2).selected,
              ),
              const SizedBox(height: 8),
              Text(
                totalKnown ? '已下载 ${(p * 100).toStringAsFixed(0)}%' : '正在下载…',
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
              cancelled = true;
              dialogOpen = false;
              UpdateService.cancelDownload();
              Navigator.pop(c, null);
            },
          ),
        ],
      );
    },
  );
  progressNotifier.dispose();
  if (!context.mounted) return;
  if (path == null) {
    if (cancelled) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已取消下载')));
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '下载失败：${serviceErrorText(UpdateService.describeDownloadError(downloadError))}',
          ),
        ),
      );
    }
    return;
  }
  final okSha = await UpdateService.verifyApkSha256(path, expected);
  if (!context.mounted) return;
  if (!okSha) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('校验不通过，安装包可能损坏，请重新下载')));
    return;
  }
  final installed = await UpdateService.installApk(path);
  if (!context.mounted) return;
  if (!installed) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('无法调起安装，请检查存储权限')));
  }
}
