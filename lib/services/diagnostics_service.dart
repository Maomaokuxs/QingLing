import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'app_log.dart';
import 'app_version.dart';
import 'cache_service.dart';
import 'data_dir.dart';
import 'data_safety.dart';
import 'share_service.dart';

/// 诊断导出：单个文本文件，含版本、系统、日志尾部、最近扫描摘要、
/// 缓存占用、最近崩溃。不含歌曲路径等隐私内容：路径只给数量与大小，
/// 扫描历史只取头部摘要（时间/范围模式/总数/耗时），不带组与歌曲明细。
class DiagnosticsService {
  /// 组装诊断文本。参数可注入便于测试断言不含路径。
  static String buildText({
    required String version,
    required String buildId,
    required String system,
    required String logTail,
    required String crashText,
    required String scanSummary,
    required Map<String, int> cacheSizes,
  }) {
    // 导出前统一清洗（#31）：日志/崩溃/扫描摘要可能含旧版本
    // 落盘的完整路径、链接与令牌，承诺不含歌曲路径就必须过这道。
    logTail = AppLog.sanitize(logTail);
    crashText = AppLog.sanitize(crashText);
    scanSummary = AppLog.sanitize(scanSummary);
    final buf = StringBuffer()
      ..writeln('清聆诊断报告')
      ..writeln('导出时间：${DateTime.now().toIso8601String()}')
      ..writeln('应用版本：$version（构建 $buildId）')
      ..writeln('系统：$system')
      ..writeln()
      ..writeln('== 缓存占用 ==');
    var total = 0;
    cacheSizes.forEach((name, bytes) {
      total += bytes;
      buf.writeln('$name：${_fmtBytes(bytes)}');
    });
    buf
      ..writeln('缓存总计：${_fmtBytes(total)}')
      ..writeln()
      ..writeln('== 最近扫描摘要 ==')
      ..writeln(scanSummary)
      ..writeln()
      ..writeln('== 最近崩溃 ==')
      ..writeln(crashText)
      ..writeln()
      ..writeln('== 日志尾部 ==')
      ..writeln(logTail);
    return buf.toString();
  }

  static String _fmtBytes(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    return '${(b / 1024 / 1024).toStringAsFixed(2)} MB';
  }

  /// 从扫描历史 latest.txt 只取头部摘要行，丢弃组/歌曲/路径明细。
  static String summarizeScanHistory(String? text) {
    if (text == null || text.isEmpty) return '（无扫描记录）';
    const keepPrefixes = [
      '扫描时间',
      '扫描模式',
      '短音频',
      '歌曲总数',
      '重复组数',
      '自动勾选删除',
      '耗时统计',
      '  媒体库扫描',
      '  缓存加载',
      '  Tier 1-3 分组',
      '  元数据版本细分',
      '  声学细分',
      '  Tier 4 文件哈希',
      '  频谱分析',
      '  自动勾选',
      '  缓存保存',
    ];
    final lines = text
        .split('\n')
        .where((l) => keepPrefixes.any(l.startsWith))
        .toList();
    return lines.isEmpty ? '（无扫描记录）' : lines.join('\n');
  }

  static Future<String> _scanSummary() async {
    try {
      final base =
          await getExternalStorageDirectory() ??
          await getApplicationDocumentsDirectory();
      final f = File('${base.path}/scan_history/latest.txt');
      if (!await f.exists()) return '（无扫描记录）';
      return summarizeScanHistory(await f.readAsString());
    } catch (e) {
      AppLog.warn('diagnostics scan summary failed', e);
      return '（扫描记录读取失败）';
    }
  }

  /// 导出：先写入数据目录/备份/ 并校验落盘，成功后才走系统分享。
  /// 返回落盘路径与是否成功调起分享；落盘失败 path 为 null 且不分享。
  static Future<({String? path, bool shared})> exportAndShare() async {
    try {
      final text = buildText(
        version: await AppVersion.get(),
        buildId: AppVersion.buildId,
        system: Platform.operatingSystemVersion,
        logTail: AppLog.tail(),
        crashText: AppLog.crashText(),
        scanSummary: await _scanSummary(),
        cacheSizes: await CacheService.sizesByName(),
      );
      final now = DateTime.now();
      String p(int n) => n.toString().padLeft(2, '0');
      final baseName =
          '清聆诊断_${now.year}-${p(now.month)}-${p(now.day)}_${p(now.hour)}${p(now.minute)}${p(now.second)}.txt';
      await DataDir.load();
      // 入全局串行队列、唯一文件名、校验写（D2/D8 同口径）。
      final (name, ok) = await DataOpQueue.run('diagnostics.export', () async {
        await DataDir.ensureStructure();
        final unique = await nextAvailableNameAsync(
          baseName,
          (c) => DataDir.store.exists(DataDir.backupSub, c),
        );
        final written = await DataDir.store.writeTextVerified(
          DataDir.backupSub,
          unique,
          text,
        );
        return (unique, written);
      });
      if (!ok) {
        AppLog.error('diagnostics export write unverified: $name');
        return (path: null, shared: false);
      }
      final shared = await ShareService.shareText(text, title: '清聆诊断报告');
      AppLog.info('diagnostics exported: $name shared=$shared');
      return (
        path: '${DataDir.displayPath}/${DataDir.backupSub}/$name',
        shared: shared,
      );
    } catch (e, s) {
      AppLog.error('diagnostics export failed', e, s);
      return (path: null, shared: false);
    }
  }
}
