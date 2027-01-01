import 'dart:convert';
import 'dart:io';

import 'data_dir.dart';
import 'data_safety.dart';
import 'app_log.dart';
import 'native_channels.dart';

/// 回收站服务：安全删除，支持撤销与导出清单。
///
/// 回收站音频与记录存放在数据目录 `回收站/`（默认 Download/清聆/回收站，
/// 卸载不丢）。记录里的 trashPath 只存文件名（相对回收站目录），
/// 数据目录搬家时记录不用改。
///
/// 数据安全（0.4.1 审计 D1-D3）：
/// - 全部操作经 [DataOpQueue] 全局串行，与数据目录搬移、
///   清单、备份互斥，日志读改写不互相覆盖；
/// - 移入回收站先写 pending 记录、复制校验、日志校验写
///   全部成功才返回可删记录；任一步失败回滚副本并返回空，
///   调用方据此不删原文件；
/// - 日志损坏时隔离副本并拒绝清扫/覆盖，绝不把损坏当空
///   日志删掉无记录的备份文件；
/// - 恢复不覆盖现有文件：内容相同视为已恢复，不同则改名
///   落盘；经临时文件哈希校验后原子重命名，拒符号链接。
class TrashRecord {
  final String originalPath;

  /// 回收站内的文件名（旧格式为绝对路径，读取时取文件名兼容）。
  final String trashPath;
  final int size;
  final String name;
  final DateTime time;

  /// 同一次 moveToTrash 调用的批次标识，用于精确撤销最近一批
  final String batchId;

  /// 原文件修改时间（毫秒），删除前身份核对用；旧记录为 0。
  final int mtimeMs;

  /// 原文件内容 sha256，恢复校验用；旧记录为空。
  final String contentHash;

  TrashRecord({
    required this.originalPath,
    required this.trashPath,
    required this.size,
    required this.name,
    required this.time,
    this.batchId = '',
    this.mtimeMs = 0,
    this.contentHash = '',
  });

  /// 回收站内文件名（兼容旧记录的绝对路径）。
  String get trashName => trashPath.split('/').last;

  Map<String, dynamic> toJson() => {
    'originalPath': originalPath,
    'trashPath': trashName,
    'size': size,
    'name': name,
    'time': time.toIso8601String(),
    'batchId': batchId,
    'mtimeMs': mtimeMs,
    'contentHash': contentHash,
  };

  factory TrashRecord.fromJson(Map<String, dynamic> j) => TrashRecord(
    originalPath: j['originalPath'] as String,
    trashPath: j['trashPath'] as String,
    size: (j['size'] as num).toInt(),
    name: j['name'] as String,
    time: DateTime.parse(j['time'] as String),
    batchId: j['batchId'] as String? ?? '',
    mtimeMs: (j['mtimeMs'] as num?)?.toInt() ?? 0,
    contentHash: j['contentHash'] as String? ?? '',
  );
}

/// 单条恢复结果：实际落点与是否改名，界面据此如实提示。
class TrashRestoreResult {
  final bool ok;
  final String? restoredPath;
  final bool renamed;
  const TrashRestoreResult({
    required this.ok,
    this.restoredPath,
    this.renamed = false,
  });
}

class TrashService {
  static const _logName = 'trash_log.json';
  static const _pendingName = 'trash_pending.json';
  static int _batchSeq = 0;

  /// 单元测试覆盖数据目录根的钩子；生产代码保持 null 走正常路径。
  static Future<Directory> Function()? testTrashDir;

  /// 空间预检探针（M21）：返回可用字节，null=未知不拦截。
  /// 测试可注入；生产走 df 解析数据目录所在文件系统。
  static Future<int?> Function()? testFreeBytesProbe;

  static Future<int?> _freeBytes() async {
    if (testFreeBytesProbe != null) return testFreeBytesProbe!();
    try {
      final paths = await _dataDirAbsPaths();
      final path = paths.firstWhere(
        (e) => e.startsWith('/'),
        orElse: () => '/storage/emulated/0',
      );
      final r = await Process.run('df', [
        '-k',
        path,
      ]).timeout(const Duration(seconds: 5));
      if (r.exitCode != 0) return null;
      return parseDfAvailableBytes('${r.stdout}');
    } catch (e) {
      AppLog.warn('trash free space probe failed', e);
      return null;
    }
  }

  static Future<({DataStore store, String sub})> _ctx() async {
    if (testTrashDir != null) {
      final root = await testTrashDir!();
      await root.create(recursive: true);
      return (store: LocalDataStore(root), sub: DataDir.trashSub);
    }
    await DataDir.load();
    return DataDir.trashStore();
  }

  /// 读日志：文件不存在返回空列表；存在但损坏返回 null
  /// （调用方必须拒绝清扫/覆盖并隔离，见 [_quarantine]）。
  static Future<List<Map<String, dynamic>>?> _readLogStrict(
    DataStore store,
    String sub,
  ) async {
    final raw = await store.readText(sub, _logName);
    if (raw == null) {
      // 读不到不等于不存在：探针确认文件在却读不出，按损坏处理。
      if (await store.exists(sub, _logName)) return null;
      return [];
    }
    return tryParseTrashLog(raw);
  }

  /// 损坏日志隔离：按内容哈希命名存一份副本（同内容不重复），
  /// 原日志不动，等待人工/后续版本修复；期间禁止清扫与覆盖。
  static Future<void> _quarantine(DataStore store, String sub) async {
    try {
      final raw = await store.readText(sub, _logName);
      if (raw == null) return;
      final name = 'trash_log.corrupt-${hashText(raw).substring(0, 8)}.json';
      if (!await store.exists(sub, name)) {
        await store.writeTextVerified(sub, name, raw);
        AppLog.error('trash log corrupt, quarantined as $name');
      }
    } catch (e) {
      AppLog.error('trash quarantine failed', e);
    }
  }

  /// 日志校验写：临时名回读哈希 + 正名回读哈希都过才成功。
  static Future<bool> _writeLogVerified(
    DataStore store,
    String sub,
    List<Map<String, dynamic>> records,
  ) => store.writeTextVerified(sub, _logName, encodeTrashLog(records));

  static bool _pendingCorrupt = false;
  static Future<List<Map<String, dynamic>>> _readPending(
    DataStore store,
    String sub,
  ) async {
    final raw = await store.readText(sub, _pendingName);
    if (raw == null) { _pendingCorrupt = false; return []; }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['records'] is List) {
        _pendingCorrupt = false;
        return (decoded['records'] as List)
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
    } catch (e) {
      AppLog.error('trash pending corrupt', e);
    }
    _pendingCorrupt = true;
    return [];
  }

  static Future<bool> _writePending(
    DataStore store,
    String sub,
    List<Map<String, dynamic>> records,
  ) {
    if (_pendingCorrupt) return Future.value(false);
    if (records.isEmpty) return store.delete(sub, _pendingName);
    return store.writeTextVerified(
      sub,
      _pendingName,
      jsonEncode({'version': 1, 'records': records}),
    );
  }

  /// 对账 pending：上次移入中途崩溃留下的记录，文件在且
  /// 大小对得上就收编进日志（可恢复，宁留幽灵记录不丢
  /// 唯一副本）；文件不在的丢弃 pending；大小对不上的
  /// 保留 pending，清扫时跳过这些文件。
  /// 返回仍未解决的 pending 文件名集合。
  static Future<Set<String>> _reconcilePending(
    DataStore store,
    String sub,
  ) async {
    final pending = await _readPending(store, sub);
    if (_pendingCorrupt) return {'__pending_corrupt__'};
    if (pending.isEmpty) return {};
    final log = await _readLogStrict(store, sub);
    if (log == null) {
      await _quarantine(store, sub);
      return pending
          .map((e) => (e['trashPath'] as String? ?? '').split('/').last)
          .toSet();
    }
    final known = log
        .map((e) => (e['trashPath'] as String).split('/').last)
        .toSet();
    final unresolved = <Map<String, dynamic>>[];
    var adopted = 0;
    for (final e in pending) {
      final name = (e['trashPath'] as String? ?? '').split('/').last;
      if (!isSafeStoreName(name) || known.contains(name)) continue;
      final size = await store.sizeOf(sub, name);
      final expected = (e['size'] as num?)?.toInt();
      if (size == null) continue; // 文件不在，pending 作废
      if (expected != null && size != expected) {
        unresolved.add(e);
        continue;
      }
      log.add(e);
      known.add(name);
      adopted++;
    }
    if (adopted > 0 && !await _writeLogVerified(store, sub, log)) {
      // 收编写失败：pending 全保留，下次再对账，清扫跳过。
      return pending
          .map((e) => (e['trashPath'] as String? ?? '').split('/').last)
          .toSet();
    }
    await _writePending(store, sub, unresolved);
    return unresolved
        .map((e) => (e['trashPath'] as String? ?? '').split('/').last)
        .toSet();
  }

  /// 数据目录绝对路径候选（删除前拒绝删数据目录内的文件）。
  static Future<List<String>> _dataDirAbsPaths() async {
    if (testTrashDir != null) return [(await testTrashDir!()).path];
    await DataDir.load();
    final display = DataDir.displayPath;
    if (display.startsWith('/')) return [display];
    return ['/storage/emulated/0/$display', display];
  }

  /// 将文件移至回收站（复制后保留原路径用于撤销），返回成功移入的记录。
  ///
  /// 注意：只有返回的记录才是成功备份的——调用方删除原文件时必须只删这些，
  /// 没进回收站的文件绝不能动，否则就是丢数据。日志/pending
  /// 任一步写失败，整批回滚并返回空，原文件一个都不能删。
  static Future<List<TrashRecord>> moveToTrash(List<String> paths) =>
      DataOpQueue.run('trash.moveToTrash', () => _moveToTrash(paths));

  static Future<List<TrashRecord>> _moveToTrash(List<String> paths) async {
    final (:store, :sub) = await _ctx();
    await store.ensureStructure();
    await _reconcilePending(store, sub);
    final existing = await _readLogStrict(store, sub);
    if (existing == null) {
      await _quarantine(store, sub);
      AppLog.error('trash log corrupt, refuse moveToTrash');
      return [];
    }
    final dataDirs = await _dataDirAbsPaths();
    final batchId = '${DateTime.now().microsecondsSinceEpoch}_${_batchSeq++}';
    final planned = <TrashRecord>[];
    final seen = <String>{};
    for (var i = 0; i < paths.length; i++) {
      final p = paths[i];
      if (!seen.add(p)) continue;
      try {
        if (dataDirs.any((d) => isPathInside(p, d))) {
          AppLog.warn('trash refuse path inside data dir');
          continue;
        }
        final identity = await captureIdentity(p);
        if (identity == null) continue; // 不存在/目录/符号链接不备份
        final name = p.split('/').last;
        final ts = DateTime.now().millisecondsSinceEpoch;
        // 长文件名截断（M21）：落盘名字节上限内保留扩展名。
        var trashName = truncateFileName('${ts}_${i}_$name');
        var dup = 0;
        while (await store.exists(sub, trashName) ||
            planned.any((r) => r.trashName == trashName)) {
          dup++;
          trashName = truncateFileName('${ts}_${i}_${dup}_$name');
        }
        planned.add(
          TrashRecord(
            originalPath: p,
            trashPath: trashName,
            size: identity.size,
            name: name,
            time: DateTime.now(),
            batchId: batchId,
            mtimeMs: identity.mtimeMs,
            contentHash: await hashFile(File(p)),
          ),
        );
      } catch (e) {
        AppLog.warn('trash_service ignored error', e);
      }
    }
    if (planned.isEmpty) return [];
    // 空间预检（M21）：可用空间已知且不够整批复制+余量时
    // 整批中止不返回可删记录，原文件一个不动；未知不拦截，
    // 靠复制后大小+哈希校验兜底。
    final needed = planned.fold(0, (a, r) => a + r.size) + 1024 * 1024;
    final free = await _freeBytes();
    if (free != null && free < needed) {
      AppLog.warn('trash space precheck failed: free=$free needed=$needed');
      return [];
    }
    // 先落 pending 再复制：中途崩溃时清扫知道这些文件
    // 不是孤儿，对账时收编进日志。
    final pendingBefore = await _readPending(store, sub);
    final pendingAll = [...pendingBefore, ...planned.map((e) => e.toJson())];
    if (!await _writePending(store, sub, pendingAll)) {
      AppLog.error('trash pending write failed, abort moveToTrash');
      return [];
    }
    final copied = <TrashRecord>[];
    for (final r in planned) {
      try {
        // 复制前再核身份：抓快照后原文件被换掉就不备份错份。
        final check = await verifyIdentity(
          r.originalPath,
          expectedSize: r.size,
          expectedMtimeMs: r.mtimeMs,
        );
        if (check != IdentityCheck.ok) continue;
        final ok = await store.copyIn(sub, r.trashName, r.originalPath);
        if (!ok || await store.sizeOf(sub, r.trashName) != r.size) {
          await store.delete(sub, r.trashName);
          continue;
        }
        // 复制后哈希校验（M21）：只验大小挡不住同大小坏内容；
        // 哈希对不上删副本、不返回可删记录。
        if (r.contentHash.isNotEmpty &&
            await store.hashOf(sub, r.trashName) != r.contentHash) {
          AppLog.error('trash copy hash mismatch');
          await store.delete(sub, r.trashName);
          continue;
        }
        copied.add(r);
      } catch (e) {
        AppLog.warn('trash_service ignored error', e);
        await store.delete(sub, r.trashName);
      }
    }
    Future<void> rollback() async {
      for (final r in copied) {
        await store.delete(sub, r.trashName);
      }
      await _writePending(store, sub, pendingBefore);
    }

    if (copied.isEmpty) {
      await _writePending(store, sub, pendingBefore);
      return [];
    }
    final merged = [...existing, ...copied.map((e) => e.toJson())];
    if (!await _writeLogVerified(store, sub, merged)) {
      AppLog.error('trash log write failed, rollback copies');
      await rollback();
      return [];
    }
    await _writePending(store, sub, pendingBefore);
    return copied;
  }

  /// 丢弃一批 trash 记录（删文件+清日志），用于删除被取消时的回滚。
  /// 只许传确认没删掉的记录；未知状态绝不能传进来（D4）。
  static Future<bool> discardRecords(List<TrashRecord> records) =>
      DataOpQueue.run('trash.discard', () async {
        if (records.isEmpty) return true;
        final (:store, :sub) = await _ctx();
        final names = records.map((r) => r.trashName).toSet();
        for (final r in records) {
          if (isSafeStoreName(r.trashName)) {
            await store.delete(sub, r.trashName);
          }
        }
        final list = await _readLogStrict(store, sub);
        if (list == null) {
          await _quarantine(store, sub);
          return false;
        }
        list.removeWhere(
          (e) => names.contains((e['trashPath'] as String).split('/').last),
        );
        return _writeLogVerified(store, sub, list);
      });

  /// 恢复单个文件（不覆盖）：目标已有同内容文件视为已恢复；
  /// 已有不同内容/目录/符号链接则改名落盘。经同目录临时
  /// 文件大小+哈希校验后重命名，写一半不留半截目标。
  /// 返回 (结果, 回收站副本是否已清理)。
  static Future<({TrashRestoreResult result, bool trashRemoved})> _restoreFile(
    DataStore store,
    String sub,
    TrashRecord r,
  ) async {
    const fail = (result: TrashRestoreResult(ok: false), trashRemoved: false);
    if (!isSafeStoreName(r.trashName)) return fail;
    if (!await store.exists(sub, r.trashName)) return fail;
    final destPath = r.originalPath;
    final parent = File(destPath).parent;
    await parent.create(recursive: true);
    final parentType = await FileSystemEntity.type(
      parent.path,
      followLinks: false,
    );
    if (parentType != FileSystemEntityType.directory) return fail;

    var finalPath = destPath;
    var renamed = false;
    final destType = await FileSystemEntity.type(destPath, followLinks: false);
    if (destType == FileSystemEntityType.file) {
      final same = r.contentHash.isNotEmpty
          ? await hashFile(File(destPath)) == r.contentHash
          : await File(destPath).length() == r.size;
      if (same) {
        // 目标已是同一份内容：清理回收站副本即完成恢复。
        final removed =
            await store.delete(sub, r.trashName) &&
            !await store.exists(sub, r.trashName);
        return (
          result: TrashRestoreResult(ok: true, restoredPath: destPath),
          trashRemoved: removed,
        );
      }
      renamed = true;
    } else if (destType != FileSystemEntityType.notFound) {
      renamed = true; // 目录/符号链接：不跟随、不覆盖，改名落盘
    }
    if (renamed) {
      final name = destPath.split('/').last;
      final candidate = nextAvailableName(
        name,
        (c) =>
            FileSystemEntity.typeSync(
              '${parent.path}/$c',
              followLinks: false,
            ) !=
            FileSystemEntityType.notFound,
        tag: '恢复',
      );
      finalPath = '${parent.path}/$candidate';
    }
    final tmpPath =
        '${parent.path}/${truncateFileName('.qingling-restore-${DateTime.now().microsecondsSinceEpoch}-${r.trashName}')}';
    try {
      if (!await store.copyOut(sub, r.trashName, tmpPath)) return fail;
      final tmp = File(tmpPath);
      if (await tmp.length() != r.size) return fail;
      if (r.contentHash.isNotEmpty && await hashFile(tmp) != r.contentHash) {
        AppLog.error('trash restore hash mismatch');
        return fail;
      }
      // 重命名前复查落点仍空着（POSIX rename 会覆盖）。
      if (await FileSystemEntity.type(finalPath, followLinks: false) !=
          FileSystemEntityType.notFound) {
        return fail;
      }
      await tmp.rename(finalPath);
    } catch (e) {
      AppLog.error('trash restore failed', e);
      return fail;
    } finally {
      try {
        final tmp = File(tmpPath);
        if (await tmp.exists()) await tmp.delete();
      } catch (e) {
        AppLog.warn('trash restore tmp cleanup failed', e);
      }
    }
    try {
      await ScanChannel.channel.invokeMethod('scanFile', {'path': finalPath});
    } catch (e) {
      AppLog.warn('trash_service ignored error', e);
    }
    final removed =
        await store.delete(sub, r.trashName) &&
        !await store.exists(sub, r.trashName);
    return (
      result: TrashRestoreResult(
        ok: true,
        restoredPath: finalPath,
        renamed: renamed,
      ),
      trashRemoved: removed,
    );
  }

  /// 撤销最近一次回收站操作（按 batchId 精确判定最近一批）。
  static Future<int> restoreLastBatch() =>
      DataOpQueue.run('trash.restoreLastBatch', () async {
        final (:store, :sub) = await _ctx();
        await _reconcilePending(store, sub);
        final list = await _readLogStrict(store, sub);
        if (list == null) {
          await _quarantine(store, sub);
          return 0;
        }
        if (list.isEmpty) return 0;
        list.sort(
          (a, b) => DateTime.parse(
            a['time'] as String,
          ).compareTo(DateTime.parse(b['time'] as String)),
        );
        final last = list.last;
        final batchId = last['batchId'] as String? ?? '';
        final List<Map<String, dynamic>> batch;
        if (batchId.isNotEmpty) {
          batch = list
              .where((e) => (e['batchId'] as String? ?? '') == batchId)
              .toList();
        } else {
          final lastTime = DateTime.parse(last['time'] as String);
          batch = list
              .where(
                (e) =>
                    lastTime
                        .difference(DateTime.parse(e['time'] as String))
                        .inSeconds
                        .abs() <
                    5,
              )
              .toList();
        }
        var restored = 0;
        final doneNames = <String>{};
        for (final j in batch) {
          try {
            final r = TrashRecord.fromJson(j);
            final outcome = await _restoreFile(store, sub, r);
            if (outcome.result.ok) {
              restored++;
              if (outcome.trashRemoved) doneNames.add(r.trashName);
            }
          } catch (e) {
            AppLog.warn('trash_service ignored error', e);
          }
        }
        if (doneNames.isNotEmpty) {
          list.removeWhere(
            (e) =>
                doneNames.contains((e['trashPath'] as String).split('/').last),
          );
          await _writeLogVerified(store, sub, list);
        }
        return restored;
      });

  /// 清扫孤儿文件：回收站目录下存在、但日志里没有记录的文件。
  /// 日志损坏或 pending 未解决时禁止清扫（D1/D2），
  /// 临时/pending/隔离文件永不删。
  static Future<int> sweepOrphans() =>
      DataOpQueue.run('trash.sweepOrphans', () async {
        try {
          final (:store, :sub) = await _ctx();
          final unresolved = await _reconcilePending(store, sub);
          if (unresolved.contains('__pending_corrupt__')) {
            AppLog.error('trash pending corrupt, sweep refused');
            return 0;
          }
          final log = await _readLogStrict(store, sub);
          if (log == null) {
            await _quarantine(store, sub);
            AppLog.error('trash log corrupt, sweep refused');
            return 0;
          }
          final known = <String>{
            for (final e in log) (e['trashPath'] as String).split('/').last,
            ...unresolved,
          };
          var freed = 0;
          for (final ent in await store.list(sub)) {
            if (ent.name == _logName ||
                ent.name == _pendingName ||
                ent.name == '.nomedia' ||
                ent.name.startsWith('.tmp-') ||
                ent.name.startsWith('trash_log.corrupt-')) {
              continue;
            }
            if (!known.contains(ent.name)) {
              if (await store.delete(sub, ent.name) &&
                  !await store.exists(sub, ent.name)) {
                freed += ent.size;
              }
            }
          }
          if (freed > 0) {
            AppLog.info('[song_dedup] trash orphans swept: $freed bytes');
          }
          return freed;
        } catch (e) {
          AppLog.warn('trash_service error', e);
          return 0;
        }
      });

  /// 导出删除清单文本到 数据目录/清单/。返回展示用路径，失败返回 null。
  /// 清单的统一入口在 ExportListService（D7），这里保留兼容转发。
  static Future<String?> exportList(List<TrashRecord> records) =>
      DataOpQueue.run('trash.exportList', () async {
        try {
          await DataDir.load();
          final store = testTrashDir != null
              ? LocalDataStore(await testTrashDir!())
              : DataDir.store;
          await store.ensureStructure();
          final stamp = DateTime.now().microsecondsSinceEpoch;
          final name = await nextAvailableNameAsync(
            '清单_$stamp.txt',
            (c) => store.exists(DataDir.listSub, c),
          );
          final buf = StringBuffer();
          buf.writeln('清聆 删除清单 ${DateTime.now()}');
          buf.writeln('共 ${records.length} 个文件');
          buf.writeln('---');
          for (final r in records) {
            buf.writeln('${r.name} | ${r.size}B | ${r.originalPath}');
          }
          final ok = await store.writeTextVerified(
            DataDir.listSub,
            name,
            buf.toString(),
          );
          if (!ok) return null;
          return '${DataDir.displayPath}/${DataDir.listSub}/$name';
        } catch (e) {
          AppLog.warn('trash_service error', e);
          return null;
        }
      });

  /// 回收站里实际存在的文件名集合（导出清单详情判定可恢复用）。
  static Future<Set<String>> existingTrashNames() =>
      DataOpQueue.run('trash.existingNames', () async {
        final (:store, :sub) = await _ctx();
        return (await store.list(sub)).map((e) => e.name).toSet();
      });

  /// 回收站文件封面定位描述（给原生 trashCoverArt）：
  /// 通道存储给 {root, sub, name}，本地存储给 {path}。
  static Future<Map<String, dynamic>> coverSource(TrashRecord r) async {
    final (:store, :sub) = await _ctx();
    if (store is LocalDataStore) {
      return {'path': '${store.root.path}/$sub/${r.trashName}'};
    }
    return {'root': DataDir.rootDesc, 'sub': sub, 'name': r.trashName};
  }

  /// 后台读：日志损坏隔离副本并返回空（备份等路径用）。
  /// 界面展示请走 [loadLogStrict]，免得把读取失败
  /// 渲染成回收站为空。
  static Future<List<TrashRecord>> loadLog() => _loadLog(strict: false);

  /// 界面读：日志损坏抛 [TrashLogCorruptException]
  /// （隔离副本照常留存），调用方据此显示错误态+重试，
  /// 不冒充空回收站、也不把歌误判为无法恢复。
  static Future<List<TrashRecord>> loadLogStrict() => _loadLog(strict: true);

  static Future<List<TrashRecord>> _loadLog({required bool strict}) =>
      DataOpQueue.run('trash.loadLog', () async {
        final (:store, :sub) = await _ctx();
        final list = await _readLogStrict(store, sub);
        if (list == null) {
          await _quarantine(store, sub);
          if (strict) throw const TrashLogCorruptException();
          return <TrashRecord>[];
        }
        final out = <TrashRecord>[];
        final seen = <String>{};
        for (final j in list) {
          // 逐条隔离（M19）：语义无效/重复条目跳过，不拖垮整表；
          // 原始条目仍留在日志里，清扫认领其文件不误删。
          if (!isValidTrashRecordMap(j)) {
            AppLog.warn('trash skip invalid record');
            continue;
          }
          try {
            final r = TrashRecord.fromJson(j);
            if (seen.add(r.trashName)) out.add(r);
          } catch (e) {
            AppLog.warn('trash skip bad record', e);
          }
        }
        return out;
      });

  /// 界面展示用读取：日志损坏时 [ok] 为 false，界面显示错误态，
  /// 不把损坏装成「回收站为空」。[loadLog] 吞错口径保持兼容。
  static Future<({bool ok, List<TrashRecord> records})> loadLogResult() =>
      DataOpQueue.run('trash.loadLogResult', () async {
        final (:store, :sub) = await _ctx();
        final list = await _readLogStrict(store, sub);
        if (list == null) {
          await _quarantine(store, sub);
          return (ok: false, records: <TrashRecord>[]);
        }
        final out = <TrashRecord>[];
        final seen = <String>{};
        for (final j in list) {
          if (!isValidTrashRecordMap(j)) continue;
          try {
            final r = TrashRecord.fromJson(j);
            if (seen.add(r.trashName)) out.add(r);
          } catch (e) {
            AppLog.warn('trash skip bad record', e);
          }
        }
        return (ok: true, records: out);
      });

  /// 清空范围内的实际文件计数（与 [clearAllDetailed] 同口径：
  /// 日志/pending/.nomedia/隔离副本不算）。[orphan] 为无记录文件数，
  /// 日志损坏时 [logOk] 为 false、orphan 不可知（记 0，界面不得据此
  /// 声称没有孤儿）。
  static Future<({int total, int orphan, bool logOk})> fileCounts() =>
      DataOpQueue.run('trash.fileCounts', () async {
        final (:store, :sub) = await _ctx();
        final list = await _readLogStrict(store, sub);
        final known = list == null
            ? const <String>{}
            : {
                for (final e in list)
                  (e['trashPath'] as String).split('/').last,
              };
        var total = 0;
        var orphan = 0;
        for (final ent in await store.list(sub)) {
          if (ent.name == _logName ||
              ent.name == _pendingName ||
              ent.name == '.nomedia' ||
              ent.name.startsWith('trash_log.corrupt-')) {
            continue;
          }
          total++;
          if (list != null && !known.contains(ent.name)) orphan++;
        }
        return (total: total, orphan: orphan, logOk: list != null);
      });

  /// 备份恢复：合并回收站记录，按文件名+时间去重，返回新增条数。
  /// 音频文件不在本机的记录也保留，界面已有缺失处理。
  /// 日志损坏时拒绝合并（不覆盖损坏日志），返回 0。
  static Future<int> mergeRecords(List<TrashRecord> incoming) =>
      DataOpQueue.run('trash.mergeRecords', () async {
        if (incoming.isEmpty) return 0;
        final (:store, :sub) = await _ctx();
        await store.ensureStructure();
        final existing = await _readLogStrict(store, sub);
        if (existing == null) {
          await _quarantine(store, sub);
          return 0;
        }
        // 唯一性按 trashName（M19）：同名文件只能一条记录，
        // 旧口径名+时间会让同名两条并存、恢复/删除互相干扰。
        final known = existing
            .map((r) => (r['trashPath'] as String).split('/').last)
            .toSet();
        var added = 0;
        for (final r in incoming) {
          final j = r.toJson();
          // 导入记录先过语义校验：穿越/范围外逐条隔离不收。
          if (!isValidTrashRecordMap(j)) continue;
          if (known.add(r.trashName)) {
            existing.add(j);
            added++;
          }
        }
        if (added > 0 && !await _writeLogVerified(store, sub, existing)) {
          return 0;
        }
        return added;
      });

  /// 备份导入回滚用：当前日志原始记录快照（损坏返回 null）。
  static Future<List<Map<String, dynamic>>?> snapshotLogRaw() =>
      DataOpQueue.run('trash.snapshotLog', () async {
        final (:store, :sub) = await _ctx();
        return _readLogStrict(store, sub);
      });

  /// 备份导入回滚用：整表恢复日志快照（校验写）。
  static Future<bool> restoreLogRaw(List<Map<String, dynamic>> records) =>
      DataOpQueue.run('trash.restoreLog', () async {
        final (:store, :sub) = await _ctx();
        await store.ensureStructure();
        return _writeLogVerified(store, sub, records);
      });

  static Future<TrashRestoreResult> restoreOneDetailed(TrashRecord r) =>
      DataOpQueue.run('trash.restoreOne', () async {
        try {
          if (!isValidTrashRecordMap(r.toJson())) {
            return const TrashRestoreResult(ok: false);
          }
          final (:store, :sub) = await _ctx();
          final outcome = await _restoreFile(store, sub, r);
          if (!outcome.result.ok) return outcome.result;
          if (outcome.trashRemoved) {
            final list = await _readLogStrict(store, sub);
            if (list == null) {
              await _quarantine(store, sub);
            } else {
              list.removeWhere(
                (e) =>
                    (e['trashPath'] as String).split('/').last == r.trashName,
              );
              await _writeLogVerified(store, sub, list);
            }
          }
          return outcome.result;
        } catch (e) {
          AppLog.warn('trash_service error', e);
          return const TrashRestoreResult(ok: false);
        }
      });

  static Future<bool> restoreOne(TrashRecord r) async =>
      (await restoreOneDetailed(r)).ok;

  /// 永久删除逐项结果（M20）：文件是否确认消失、日志是否
  /// 更新成功分开报，界面如实提示不虚报。
  static Future<({bool fileGone, bool logUpdated})> deletePermanentDetailed(
    TrashRecord r,
  ) => DataOpQueue.run('trash.deletePermanentOne', () async {
    try {
      if (!isValidTrashRecordMap(r.toJson())) {
        return (fileGone: false, logUpdated: false);
      }
      final (:store, :sub) = await _ctx();
      await store.delete(sub, r.trashName);
      final fileGone = !await store.exists(sub, r.trashName);
      if (!fileGone) return (fileGone: false, logUpdated: false);
      final list = await _readLogStrict(store, sub);
      if (list == null) {
        await _quarantine(store, sub);
        return (fileGone: true, logUpdated: false);
      }
      list.removeWhere(
        (e) => (e['trashPath'] as String).split('/').last == r.trashName,
      );
      final logUpdated = await _writeLogVerified(store, sub, list);
      return (fileGone: true, logUpdated: logUpdated);
    } catch (e) {
      AppLog.warn('trash_service error', e);
      return (fileGone: false, logUpdated: false);
    }
  });

  /// 永久删除单条（删回收站副本并清日志）。文件与日志都
  /// 成功才 true；逐项细节见 [deletePermanentDetailed]。
  static Future<bool> deletePermanentOne(TrashRecord r) async {
    final r2 = await deletePermanentDetailed(r);
    return r2.fileGone && r2.logUpdated;
  }

  /// 过期清理逐项结果（M20）：实际删掉/没删掉/日志状态分开报。
  static Future<({int deleted, int failed, bool logUpdated})>
  purgeExpiredDetailed(Duration maxAge) =>
      DataOpQueue.run('trash.purgeExpired', () async {
        final (:store, :sub) = await _ctx();
        await _reconcilePending(store, sub);
        final list = await _readLogStrict(store, sub);
        if (list == null) {
          await _quarantine(store, sub);
          return (deleted: 0, failed: 0, logUpdated: false);
        }
        if (list.isEmpty) return (deleted: 0, failed: 0, logUpdated: true);
        final now = DateTime.now();
        final expired = <Map<String, dynamic>>[];
        for (final e in list) {
          // 语义无效条目不参与过期清理（逐条隔离，M19）。
          if (!isValidTrashRecordMap(e)) continue;
          final t = DateTime.parse(e['time'] as String);
          if (now.difference(t) > maxAge) expired.add(e);
        }
        final goneNames = <String>{};
        var failed = 0;
        for (final e in expired) {
          final name = (e['trashPath'] as String).split('/').last;
          await store.delete(sub, name);
          if (!await store.exists(sub, name)) {
            goneNames.add(name);
          } else {
            failed++;
          }
        }
        if (goneNames.isEmpty) {
          return (deleted: 0, failed: failed, logUpdated: true);
        }
        list.removeWhere(
          (e) => goneNames.contains((e['trashPath'] as String).split('/').last),
        );
        final logUpdated = await _writeLogVerified(store, sub, list);
        // 文件已删是事实：日志写失败也如实报 deleted，
        // 不再用 0 虚报没删（M20）。
        return (
          deleted: goneNames.length,
          failed: failed,
          logUpdated: logUpdated,
        );
      });

  /// 删除超过 maxAge 的回收站记录，返回实际清理数量。
  static Future<int> purgeExpired(Duration maxAge) async =>
      (await purgeExpiredDetailed(maxAge)).deleted;

  /// 清空回收站逐项结果（M20）：删掉/没删掉文件数与日志/
  /// pending 状态分开报。范围含无记录残留文件（界面文案
  /// 同步明示），日志/pending/.nomedia/隔离副本保留。
  static Future<({int deleted, int failed, bool logUpdated})>
  clearAllDetailed() => DataOpQueue.run('trash.clearAll', () async {
    final (:store, :sub) = await _ctx();
    final list = await _readLogStrict(store, sub);
    if (list == null) await _quarantine(store, sub);
    var deleted = 0;
    var failed = 0;
    for (final ent in await store.list(sub)) {
      if (ent.name == _logName ||
          ent.name == _pendingName ||
          ent.name == '.nomedia' ||
          ent.name.startsWith('trash_log.corrupt-')) {
        continue;
      }
      await store.delete(sub, ent.name);
      if (await store.exists(sub, ent.name)) {
        failed++;
      } else {
        deleted++;
      }
    }
    // 只清确认删掉的记录：没删掉的文件保留记录可重试（M20），
    // 旧实现整表清空会让残留文件变无记录孤儿。
    final remaining = <Map<String, dynamic>>[];
    if (list != null) {
      for (final e in list) {
        final name = (e['trashPath'] as String).split('/').last;
        if (await store.exists(sub, name)) remaining.add(e);
      }
    }
    final logUpdated = await _writeLogVerified(store, sub, remaining);
    final pendingOk = await _writePending(store, sub, []);
    return (
      deleted: deleted,
      failed: failed,
      logUpdated: logUpdated && pendingOk,
    );
  });

  /// 清空回收站，返回是否全部清掉且日志更新成功。
  static Future<bool> clearAll() async {
    final r = await clearAllDetailed();
    return r.failed == 0 && r.logUpdated;
  }

  static String formatSize(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) {
      return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }
}

/// 回收站日志损坏：严格读抛错，界面显示错误态，
/// 历史记录不被覆盖、隔离副本另存。
class TrashLogCorruptException implements Exception {
  const TrashLogCorruptException();
  @override
  String toString() => 'TrashLogCorruptException';
}
