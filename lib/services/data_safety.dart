import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'app_log.dart';

/// 数据安全基础件（0.4.1 审计 D1-D9 共用）：
/// 全局串行队列、内容哈希、冲突改名、删除前身份核对、
/// 批量删除结果分类。回收站/数据目录/清单/备份/删除
/// 全部经 [DataOpQueue] 串行执行，杜绝读改写互相覆盖。
class DataOpQueue {
  static Future<void> _tail = Future<void>.value();
  static const _zoneKey = #qinglingDataOp;

  /// 串行执行一个数据操作。同队列内嵌套调用（操作内部
  /// 再调另一个已入队服务）直接执行，不自锁死。
  static Future<T> run<T>(String label, Future<T> Function() op) {
    if (Zone.current[_zoneKey] == true) return op();
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        final result = await runZoned(op, zoneValues: {_zoneKey: true});
        completer.complete(result);
      } catch (e, st) {
        AppLog.warn('data_op $label failed', e);
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }
}

/// 文件内容 sha256（流式读，大文件不整份进内存）。
Future<String> hashFile(File file) async {
  final digest = await sha256.bind(file.openRead()).first;
  return digest.toString();
}

String hashBytes(List<int> bytes) => sha256.convert(bytes).toString();

String hashText(String text) => hashBytes(utf8.encode(text));

/// 冲突改名候选：`歌.mp3` → `歌 (1).mp3`、`歌 (2).mp3`…
/// [tag] 非空时为 `歌（恢复1）.mp3`。纯函数，[taken]
/// 由调用方按实际存储判定（本地文件或数据目录清单）。
String nextAvailableName(
  String name,
  bool Function(String candidate) taken, {
  String tag = '',
}) {
  if (!taken(name)) return name;
  final dot = name.lastIndexOf('.');
  final base = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var i = 1; ; i++) {
    final candidate = tag.isEmpty ? '$base ($i)$ext' : '$base（$tag$i）$ext';
    if (!taken(candidate)) return candidate;
  }
}

/// [nextAvailableName] 的异步版（数据目录 exists 是异步的）。
Future<String> nextAvailableNameAsync(
  String name,
  Future<bool> Function(String candidate) taken, {
  String tag = '',
}) async {
  if (!await taken(name)) return name;
  final dot = name.lastIndexOf('.');
  final base = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var i = 1; ; i++) {
    final candidate = tag.isEmpty ? '$base ($i)$ext' : '$base（$tag$i）$ext';
    if (!await taken(candidate)) return candidate;
  }
}

/// 回收站内文件名是否安全：只许纯文件名，拒绝路径穿越、
/// 空名与保留名。导入的记录也过这一关（trashPath='..'
/// 之类绝不能拿去拼路径）。
bool isSafeStoreName(String name) {
  if (name.isEmpty || name == '.' || name == '..') return false;
  if (name.contains('/') || name.contains('\\')) return false;
  if (name.contains('\x00')) return false;
  return true;
}

/// 路径规范化（去尾斜杠、折叠 . 与 .. 段，不访问文件系统）。
String normalizePath(String path) {
  final p = path.replaceAll('\\', '/');
  final absolute = p.startsWith('/');
  final out = <String>[];
  for (final seg in p.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (out.isNotEmpty && out.last != '..') {
        out.removeLast();
      } else if (!absolute) {
        out.add(seg);
      }
      continue;
    }
    out.add(seg);
  }
  return '${absolute ? '/' : ''}${out.join('/')}';
}

/// [path] 是否落在 [dir] 目录内（含 dir 本身）。
bool isPathInside(String path, String dir) {
  final p = normalizePath(path);
  final d = normalizePath(dir);
  return p == d || p.startsWith('$d/');
}

/// 删除前身份快照：路径 + 大小 + 修改时间。
/// 备份进回收站时抓取，真正删除前复核，防止路径已被
/// 别的进程换成另一个文件时删错（备份 A 删 B）。
class FileIdentity {
  final String path;
  final int size;
  final int mtimeMs;
  const FileIdentity(this.path, this.size, this.mtimeMs);

  Map<String, dynamic> toJson() => {
    'path': path,
    'size': size,
    'mtimeMs': mtimeMs,
  };
}

enum IdentityCheck {
  /// 身份一致，可以删。
  ok,

  /// 文件已不存在（无需删，也不算失败）。
  missing,

  /// 大小或修改时间变了：不是备份的那份，绝不能删。
  changed,

  /// 不是普通文件（目录/符号链接/其他），拒绝。
  notRegularFile,

  /// 无法判定（权限等），按未知处理、绝不回滚备份。
  unknown,
}

/// 抓取身份快照；不是普通文件或不存在返回 null。
Future<FileIdentity?> captureIdentity(String path) async {
  try {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type != FileSystemEntityType.file) return null;
    final stat = await FileStat.stat(path);
    if (stat.type != FileSystemEntityType.file) return null;
    return FileIdentity(path, stat.size, stat.modified.millisecondsSinceEpoch);
  } catch (e) {
    AppLog.warn('captureIdentity failed $path', e);
    return null;
  }
}

/// 复核身份。[expectedSize]/[expectedMtimeMs] 为 null
/// 表示该项未知、跳过比对（旧记录兼容）；路径与文件
/// 类型永远核对。mtime 容差 2 秒（文件系统粒度差异）。
Future<IdentityCheck> verifyIdentity(
  String path, {
  int? expectedSize,
  int? expectedMtimeMs,
}) async {
  try {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      return IdentityCheck.missing;
    }
    if (type != FileSystemEntityType.file) {
      return IdentityCheck.notRegularFile;
    }
    final stat = await FileStat.stat(path);
    if (stat.type != FileSystemEntityType.file) {
      return IdentityCheck.notRegularFile;
    }
    if (expectedSize != null && stat.size != expectedSize) {
      return IdentityCheck.changed;
    }
    if (expectedMtimeMs != null &&
        expectedMtimeMs > 0 &&
        (stat.modified.millisecondsSinceEpoch - expectedMtimeMs).abs() > 2000) {
      return IdentityCheck.changed;
    }
    return IdentityCheck.ok;
  } catch (e) {
    AppLog.warn('verifyIdentity failed $path', e);
    return IdentityCheck.unknown;
  }
}

/// 批量删除的结构化结果（D4）：四类互斥、并集为全部目标。
/// - [deleted] 确认已删（删后复查文件不存在）；
/// - [failed] 确认没删掉（文件还在且非用户取消）；
/// - [cancelled] 用户在系统确认框取消、文件还在；
/// - [unknown] 无法确认删没删：**绝不回滚回收站备份**，
///   宁可留一份可恢复副本，也不能把唯一副本删掉。
class DeleteResult {
  final Set<String> deleted;
  final Set<String> failed;
  final Set<String> cancelled;
  final Set<String> unknown;
  const DeleteResult({
    this.deleted = const {},
    this.failed = const {},
    this.cancelled = const {},
    this.unknown = const {},
  });

  bool get allDeleted => failed.isEmpty && cancelled.isEmpty && unknown.isEmpty;
  bool get noneDeleted => deleted.isEmpty;

  /// 可安全回滚回收站记录的路径（确认没删的）。
  Set<String> get rollbackSafe => {...failed, ...cancelled};
}

/// 删除结果分类（纯函数，可测）。
///
/// [reported] 为原生层回报的已删路径；[existsAfter] 为
/// 删后逐个复查：true 还在、false 已消失、null 查不了。
/// [hadError] 表示删除调用抛错（部分可能已删、回报缺失）；
/// [viaSystemConfirm] 为走过系统确认框的路径集合
/// （MediaStore id>0），无错且还在的归取消而非失败。
DeleteResult classifyDelete({
  required List<String> targets,
  required Set<String> reported,
  required Map<String, bool?> existsAfter,
  required bool hadError,
  required Set<String> viaSystemConfirm,
}) {
  final deleted = <String>{};
  final failed = <String>{};
  final cancelled = <String>{};
  final unknown = <String>{};
  for (final p in targets) {
    final exists = existsAfter[p];
    if (exists == false) {
      // 复查确认消失：不管回报里有没有，都算删掉。
      deleted.add(p);
    } else if (exists == null) {
      // 查不了：回报说删了也不可全信（原生回报是推定值），
      // 一律未知、保留备份。
      unknown.add(p);
    } else if (reported.contains(p)) {
      // 回报已删但文件还在：删除实际未生效。
      failed.add(p);
    } else if (hadError) {
      // 抛错且文件还在：确认没删。
      failed.add(p);
    } else if (viaSystemConfirm.contains(p)) {
      cancelled.add(p);
    } else {
      failed.add(p);
    }
  }
  return DeleteResult(
    deleted: deleted,
    failed: failed,
    cancelled: cancelled,
    unknown: unknown,
  );
}


/// 回收站记录语义校验（M19）：路径/唯一性由调用方查，
/// 这里查单条字段范围。trashPath 须纯文件名（拒绝 '..'
/// 穿越导入任意覆盖）、originalPath 须绝对路径且无 '..'
/// 段、size/mtime 非负且在合理范围、time 可解析且不远
/// 在未来、contentHash 为空或 64 位十六进制。
bool isValidTrashRecordMap(Map<String, dynamic> j) {
  final trashPath = j['trashPath'];
  if (trashPath is! String) return false;
  final trashName = trashPath.split('/').last;
  if (!isSafeStoreName(trashName)) return false;
  // 旧格式允许绝对路径，但文件名段必须安全且原路径段无穿越
  if (trashPath.split('/').contains('..')) return false;
  final originalPath = j['originalPath'];
  if (originalPath is! String ||
      !originalPath.startsWith('/') ||
      originalPath.split('/').contains('..') ||
      originalPath.contains('\x00')) {
    return false;
  }
  final size = j['size'];
  if (size is! num || size < 0 || size > 512 * 1024 * 1024 * 1024) {
    return false;
  }
  final name = j['name'];
  if (name is! String || name.isEmpty || name.contains('/')) return false;
  final timeRaw = j['time'];
  if (timeRaw is! String) return false;
  final time = DateTime.tryParse(timeRaw);
  if (time == null) return false;
  if (time.isAfter(DateTime.now().add(const Duration(days: 1)))) return false;
  final mtimeMs = j['mtimeMs'];
  if (mtimeMs != null && (mtimeMs is! num || mtimeMs < 0)) return false;
  final hash = j['contentHash'];
  if (hash != null &&
      (hash is! String ||
          (hash.isNotEmpty &&
              !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(hash)))) {
    return false;
  }
  final batchId = j['batchId'];
  if (batchId != null && batchId is! String) return false;
  return true;
}

/// 长文件名截断（M21）：按 UTF-8 字节上限截断主名保留
/// 扩展名，不切碎多字节字符。回收站落盘名与恢复临时名用。
String truncateFileName(String name, {int maxBytes = 180}) {
  if (utf8.encode(name).length <= maxBytes) return name;
  final dot = name.lastIndexOf('.');
  final ext = dot > 0 ? name.substring(dot) : '';
  final base = dot > 0 ? name.substring(0, dot) : name;
  final budget = maxBytes - utf8.encode(ext).length;
  if (budget <= 0) return name.substring(0, maxBytes);
  final buf = StringBuffer();
  var used = 0;
  for (final rune in base.runes) {
    final ch = String.fromCharCode(rune);
    final len = utf8.encode(ch).length;
    if (used + len > budget) break;
    buf.write(ch);
    used += len;
  }
  return '${buf.toString()}$ext';
}

/// 解析 `df -k <path>` 输出的可用空间（字节），解析不了
/// 返回 null（空间未知，调用方不凭猜测拦截）。纯函数可测。
int? parseDfAvailableBytes(String output) {
  final lines = output.trim().split('\n');
  if (lines.length < 2) return null;
  final cols = lines.last.trim().split(RegExp(r'\s+'));
  if (cols.length < 4) return null;
  final availKb = int.tryParse(cols[3]);
  if (availKb == null || availKb < 0) return null;
  return availKb * 1024;
}
