import 'dart:io';

import 'package:flutter/services.dart';

import 'app_log.dart';
import 'data_dir.dart';
import 'data_safety.dart';
import 'native_channels.dart';

/// 一个待删目标：路径 + MediaStore id + 备份时抓的身份
/// （大小/修改时间）。删除前逐项核对身份，防止路径已被
/// 换成另一个文件时删错（D5：备份 A 可能删 B）。
class DeleteTarget {
  final String path;
  final int id;
  final int? size;
  final int? mtimeMs;
  const DeleteTarget({
    required this.path,
    required this.id,
    this.size,
    this.mtimeMs,
  });
}

/// 删除服务：批量删除返回结构化结果（D4），
/// {deleted, failed, cancelled, unknown} 四类互斥。
/// unknown 绝不回滚回收站备份（见 [DeleteResult]）。
///
/// 原生侧标注（DeleteChannel.kt，创造者侧）：单 pendingResult
/// 槽位、取消与失败不区分、抛错时直删部分已删——Dart 侧靠
/// 全局串行队列防并发覆盖、删后逐个复查存在性与身份来
/// 还原真实结果。
class DeleteService {
  /// 单元测试注入数据目录路径；生产保持 null。
  static List<String>? testDataDirs;

  static Future<List<String>> _dataDirAbsPaths() async {
    if (testDataDirs != null) return testDataDirs!;
    await DataDir.load();
    final display = DataDir.displayPath;
    if (display.startsWith('/')) return [display];
    return ['/storage/emulated/0/$display', display];
  }

  /// 结构化批量删除。全局串行，同一批不会与回收站/搬移/
  /// 备份交错；连点触发的第二批会排队并看到文件已消失。
  static Future<DeleteResult> deleteTargets(List<DeleteTarget> targets) =>
      DataOpQueue.run('delete.targets', () => _deleteTargets(targets));

  static Future<DeleteResult> _deleteTargets(List<DeleteTarget> targets) async {
    final dataDirs = await _dataDirAbsPaths();
    final alreadyGone = <String>{};
    final refused = <String>{};
    final undecidable = <String>{};
    final proceed = <DeleteTarget>[];
    final seen = <String>{};
    for (final t in targets) {
      if (!seen.add(t.path)) continue;
      if (dataDirs.any((d) => isPathInside(t.path, d))) {
        AppLog.warn('delete refuse path inside data dir: ${t.path}');
        refused.add(t.path);
        continue;
      }
      final check = await verifyIdentity(
        t.path,
        expectedSize: t.size,
        expectedMtimeMs: t.mtimeMs,
      );
      switch (check) {
        case IdentityCheck.ok:
          proceed.add(t);
        case IdentityCheck.missing:
          alreadyGone.add(t.path);
        case IdentityCheck.changed:
        case IdentityCheck.notRegularFile:
          // 不是备份的那份（或目录/符号链接）：拒绝删除，
          // 回收站副本保留待用户处理。
          AppLog.warn('delete refuse identity $check: ${t.path}');
          refused.add(t.path);
        case IdentityCheck.unknown:
          undecidable.add(t.path);
      }
    }
    if (proceed.isEmpty) {
      return DeleteResult(
        deleted: alreadyGone,
        failed: refused,
        unknown: undecidable,
      );
    }

    var reported = <String>{};
    var hadError = false;
    try {
      final result = await DeleteChannel.channel
          .invokeMethod<List<dynamic>>('deleteSongs', {
            'ids': proceed.map((t) => t.id).toList(),
            'paths': proceed.map((t) => t.path).toList(),
          });
      reported = (result ?? []).cast<String>().toSet();
    } on MissingPluginException {
      // 无原生实现：Dart 直删，删前再核一次身份。
      reported = await _directDelete(proceed);
    } catch (e) {
      // 原生抛错：直删部分可能已删、系统确认部分未知，
      // 不猜，靠删后复查分类（D4 unknown 不回滚）。
      AppLog.warn('delete native error, verify by existence', e);
      hadError = true;
    }

    final existsAfter = <String, bool?>{};
    for (final t in proceed) {
      final check = await verifyIdentity(
        t.path,
        expectedSize: t.size,
        expectedMtimeMs: t.mtimeMs,
      );
      existsAfter[t.path] = switch (check) {
        IdentityCheck.missing => false,
        IdentityCheck.ok => true,
        // 还在但已不是同一份/查不了：无法确认原文件删没删。
        _ => null,
      };
    }
    final classified = classifyDelete(
      targets: proceed.map((t) => t.path).toList(),
      reported: reported,
      existsAfter: existsAfter,
      hadError: hadError,
      viaSystemConfirm: proceed
          .where((t) => t.id > 0)
          .map((t) => t.path)
          .toSet(),
    );
    return DeleteResult(
      deleted: {...alreadyGone, ...classified.deleted},
      failed: {...refused, ...classified.failed},
      cancelled: classified.cancelled,
      unknown: {...undecidable, ...classified.unknown},
    );
  }

  static Future<Set<String>> _directDelete(List<DeleteTarget> targets) async {
    final deleted = <String>{};
    for (final t in targets) {
      try {
        final check = await verifyIdentity(
          t.path,
          expectedSize: t.size,
          expectedMtimeMs: t.mtimeMs,
        );
        if (check == IdentityCheck.missing) {
          deleted.add(t.path);
          continue;
        }
        if (check != IdentityCheck.ok) continue;
        await File(t.path).delete();
        deleted.add(t.path);
      } catch (e) {
        AppLog.warn('delete_service ignored error', e);
      }
    }
    return deleted;
  }

  /// 兼容旧调用：只返回确认删掉的路径。新代码用 [deleteTargets]
  /// 拿结构化结果决定回滚范围。
  static Future<List<String>> deleteFiles(
    List<String> paths,
    List<int> ids,
  ) async {
    final targets = [
      for (var i = 0; i < paths.length; i++)
        DeleteTarget(path: paths[i], id: i < ids.length ? ids[i] : 0),
    ];
    final result = await deleteTargets(targets);
    return result.deleted.toList();
  }
}
