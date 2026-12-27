import 'dart:io';

import 'data_dir.dart';
import 'app_log.dart';
import 'native_channels.dart';

/// 回收站服务：安全删除，支持撤销与导出清单。
///
/// 回收站音频与记录存放在数据目录 `回收站/`（默认 Download/清聆/回收站，
/// 卸载不丢）。记录里的 trashPath 只存文件名（相对回收站目录），
/// 数据目录搬家时记录不用改。
class TrashRecord {
  final String originalPath;

  /// 回收站内的文件名（旧格式为绝对路径，读取时取文件名兼容）。
  final String trashPath;
  final int size;
  final String name;
  final DateTime time;

  /// 同一次 moveToTrash 调用的批次标识，用于精确撤销最近一批
  final String batchId;

  TrashRecord({
    required this.originalPath,
    required this.trashPath,
    required this.size,
    required this.name,
    required this.time,
    this.batchId = '',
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
      };

  factory TrashRecord.fromJson(Map<String, dynamic> j) => TrashRecord(
        originalPath: j['originalPath'] as String,
        trashPath: j['trashPath'] as String,
        size: j['size'] as int,
        name: j['name'] as String,
        time: DateTime.parse(j['time'] as String),
        batchId: j['batchId'] as String? ?? '',
      );
}

class TrashService {
  static const _logName = 'trash_log.json';
  static int _batchSeq = 0;

  /// 单元测试覆盖数据目录根的钩子；生产代码保持 null 走正常路径。
  static Future<Directory> Function()? testTrashDir;

  static Future<({DataStore store, String sub})> _ctx() async {
    if (testTrashDir != null) {
      final root = await testTrashDir!();
      await root.create(recursive: true);
      return (store: LocalDataStore(root), sub: DataDir.trashSub);
    }
    await DataDir.load();
    return DataDir.trashStore();
  }

  static Future<List<Map<String, dynamic>>> _readLogRaw(
      DataStore store, String sub) async {
    final raw = await store.readText(sub, _logName);
    if (raw == null) return [];
    return parseTrashLog(raw);
  }

  static Future<void> _writeLogRaw(
      DataStore store, String sub, List<Map<String, dynamic>> records) async {
    await store.writeText(sub, _logName, encodeTrashLog(records));
  }

  /// 将文件移至回收站（复制后保留原路径用于撤销），返回成功移入的记录。
  ///
  /// 注意：只有返回的记录才是成功备份的——调用方删除原文件时必须只删这些，
  /// 没进回收站的文件绝不能动，否则就是丢数据。
  static Future<List<TrashRecord>> moveToTrash(List<String> paths) async {
    final (:store, :sub) = await _ctx();
    await store.ensureStructure();
    final records = <TrashRecord>[];
    final batchId = '${DateTime.now().millisecondsSinceEpoch}_${_batchSeq++}';
    for (var i = 0; i < paths.length; i++) {
      final p = paths[i];
      try {
        final src = File(p);
        if (!await src.exists()) continue;
        final name = p.split('/').last;
        final size = await src.length();
        final ts = DateTime.now().millisecondsSinceEpoch;
        var trashName = '${ts}_${i}_$name';
        var dup = 0;
        while (await store.exists(sub, trashName)) {
          dup++;
          trashName = '${ts}_${i}_${dup}_$name';
        }
        final ok = await store.copyIn(sub, trashName, p);
        if (!ok || await store.sizeOf(sub, trashName) != size) {
          await store.delete(sub, trashName);
          continue;
        }
        records.add(TrashRecord(
          originalPath: p,
          trashPath: trashName,
          size: size,
          name: name,
          time: DateTime.now(),
          batchId: batchId,
        ));
      } catch (e) { AppLog.warn('trash_service ignored error', e); }
    }
    if (records.isNotEmpty) {
      final existing = await _readLogRaw(store, sub);
      existing.addAll(records.map((e) => e.toJson()));
      await _writeLogRaw(store, sub, existing);
    }
    return records;
  }

  /// 丢弃一批 trash 记录（删文件+清日志），用于删除被取消时的回滚。
  static Future<void> discardRecords(List<TrashRecord> records) async {
    if (records.isEmpty) return;
    final (:store, :sub) = await _ctx();
    final names = records.map((r) => r.trashName).toSet();
    for (final r in records) {
      await store.delete(sub, r.trashName);
    }
    final list = await _readLogRaw(store, sub);
    list.removeWhere(
        (e) => names.contains((e['trashPath'] as String).split('/').last));
    await _writeLogRaw(store, sub, list);
  }

  static Future<bool> _restoreFile(
      DataStore store, String sub, TrashRecord r) async {
    if (!await store.exists(sub, r.trashName)) return false;
    final dest = File(r.originalPath);
    await dest.parent.create(recursive: true);
    final ok = await store.copyOut(sub, r.trashName, r.originalPath);
    if (!ok) return false;
    try {
      await ScanChannel.channel
          .invokeMethod('scanFile', {'path': r.originalPath});
    } catch (e) { AppLog.warn('trash_service ignored error', e); }
    await store.delete(sub, r.trashName);
    return true;
  }

  /// 撤销最近一次回收站操作（按 batchId 精确判定最近一批）。
  static Future<int> restoreLastBatch() async {
    final (:store, :sub) = await _ctx();
    final list = await _readLogRaw(store, sub);
    if (list.isEmpty) return 0;
    list.sort((a, b) => DateTime.parse(a['time'] as String)
        .compareTo(DateTime.parse(b['time'] as String)));
    final last = list.last;
    final batchId = last['batchId'] as String? ?? '';
    final List<Map<String, dynamic>> batch;
    if (batchId.isNotEmpty) {
      batch =
          list.where((e) => (e['batchId'] as String? ?? '') == batchId).toList();
    } else {
      final lastTime = DateTime.parse(last['time'] as String);
      batch = list
          .where((e) =>
              lastTime
                  .difference(DateTime.parse(e['time'] as String))
                  .inSeconds
                  .abs() <
              5)
          .toList();
    }
    int restored = 0;
    final restoredNames = <String>{};
    for (final j in batch) {
      final r = TrashRecord.fromJson(j);
      try {
        if (await _restoreFile(store, sub, r)) {
          restored++;
          restoredNames.add(r.trashName);
        }
      } catch (e) { AppLog.warn('trash_service ignored error', e); }
    }
    list.removeWhere((e) =>
        restoredNames.contains((e['trashPath'] as String).split('/').last));
    await _writeLogRaw(store, sub, list);
    return restored;
  }

  /// 清扫孤儿文件：回收站目录下存在、但日志里没有记录的文件。
  static Future<int> sweepOrphans() async {
    try {
      final (:store, :sub) = await _ctx();
      final known = <String>{};
      for (final e in await _readLogRaw(store, sub)) {
        known.add((e['trashPath'] as String? ?? '').split('/').last);
      }
      var freed = 0;
      for (final ent in await store.list(sub)) {
        if (ent.name == _logName || ent.name == '.nomedia') continue;
        if (!known.contains(ent.name)) {
          if (await store.delete(sub, ent.name)) freed += ent.size;
        }
      }
      if (freed > 0) {
        AppLog.info('[song_dedup] trash orphans swept: $freed bytes');
      }
      return freed;
    } catch (e) { AppLog.warn('trash_service error', e);
      return 0;
    }
  }

  /// 导出删除清单到 数据目录/清单/。返回展示用路径，失败返回 null。
  static Future<String?> exportList(List<TrashRecord> records) async {
    try {
      await DataDir.load();
      final store = testTrashDir != null
          ? LocalDataStore(await testTrashDir!())
          : DataDir.store;
      await store.ensureStructure();
      final name = '清单_${DateTime.now().millisecondsSinceEpoch}.txt';
      final buf = StringBuffer();
      buf.writeln('清聆 删除清单 ${DateTime.now()}');
      buf.writeln('共 ${records.length} 个文件');
      buf.writeln('---');
      for (final r in records) {
        buf.writeln('${r.name} | ${r.size}B | ${r.originalPath}');
      }
      final ok = await store.writeText(DataDir.listSub, name, buf.toString());
      if (!ok) return null;
      return '${DataDir.displayPath}/${DataDir.listSub}/$name';
    } catch (e) { AppLog.warn('trash_service error', e);
      return null;
    }
  }

  /// 回收站里实际存在的文件名集合（导出清单详情判定可恢复用）。
  static Future<Set<String>> existingTrashNames() async {
    final (:store, :sub) = await _ctx();
    return (await store.list(sub)).map((e) => e.name).toSet();
  }

  /// 回收站文件封面定位描述（给原生 trashCoverArt）：
  /// 通道存储给 {root, sub, name}，本地存储给 {path}。
  static Future<Map<String, dynamic>> coverSource(TrashRecord r) async {
    final (:store, :sub) = await _ctx();
    if (store is LocalDataStore) {
      return {'path': '${store.root.path}/$sub/${r.trashName}'};
    }
    return {'root': DataDir.rootDesc, 'sub': sub, 'name': r.trashName};
  }

  static Future<List<TrashRecord>> loadLog() async {
    final (:store, :sub) = await _ctx();
    final list = await _readLogRaw(store, sub);
    return list.map(TrashRecord.fromJson).toList();
  }

  /// 备份恢复：合并回收站记录，按文件名+时间去重，返回新增条数。
  /// 音频文件不在本机的记录也保留，界面已有缺失处理。
  static Future<int> mergeRecords(List<TrashRecord> incoming) async {
    if (incoming.isEmpty) return 0;
    final (:store, :sub) = await _ctx();
    await store.ensureStructure();
    final existing = await _readLogRaw(store, sub);
    String keyOf(Map<String, dynamic> r) =>
        '${(r['trashPath'] as String).split('/').last}|${r['time']}';
    final known = existing.map(keyOf).toSet();
    var added = 0;
    for (final r in incoming) {
      final j = r.toJson();
      if (known.add(keyOf(j))) {
        existing.add(j);
        added++;
      }
    }
    if (added > 0) await _writeLogRaw(store, sub, existing);
    return added;
  }

  static Future<bool> restoreOne(TrashRecord r) async {
    try {
      final (:store, :sub) = await _ctx();
      if (!await _restoreFile(store, sub, r)) return false;
      final list = await _readLogRaw(store, sub);
      list.removeWhere(
          (e) => (e['trashPath'] as String).split('/').last == r.trashName);
      await _writeLogRaw(store, sub, list);
      return true;
    } catch (e) { AppLog.warn('trash_service error', e);
      return false;
    }
  }

  /// 永久删除单条（删回收站副本并清日志）
  static Future<bool> deletePermanentOne(TrashRecord r) async {
    try {
      final (:store, :sub) = await _ctx();
      await store.delete(sub, r.trashName);
      final list = await _readLogRaw(store, sub);
      list.removeWhere(
          (e) => (e['trashPath'] as String).split('/').last == r.trashName);
      await _writeLogRaw(store, sub, list);
      return true;
    } catch (e) { AppLog.warn('trash_service error', e);
      return false;
    }
  }

  /// 删除超过 maxAge 的回收站记录（删文件+清日志），返回清理数量。
  static Future<int> purgeExpired(Duration maxAge) async {
    final (:store, :sub) = await _ctx();
    final list = await _readLogRaw(store, sub);
    if (list.isEmpty) return 0;
    final now = DateTime.now();
    final expired = <Map<String, dynamic>>[];
    for (final e in list) {
      try {
        final t = DateTime.parse(e['time'] as String);
        if (now.difference(t) > maxAge) expired.add(e);
      } catch (e) { AppLog.warn('trash_service ignored error', e); }
    }
    for (final e in expired) {
      await store.delete(sub, (e['trashPath'] as String).split('/').last);
    }
    final expiredNames =
        expired.map((e) => (e['trashPath'] as String).split('/').last).toSet();
    list.removeWhere((e) =>
        expiredNames.contains((e['trashPath'] as String).split('/').last));
    await _writeLogRaw(store, sub, list);
    return expired.length;
  }

  /// 清空回收站
  static Future<void> clearAll() async {
    final (:store, :sub) = await _ctx();
    for (final ent in await store.list(sub)) {
      if (ent.name == _logName || ent.name == '.nomedia') continue;
      await store.delete(sub, ent.name);
    }
    await _writeLogRaw(store, sub, []);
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
