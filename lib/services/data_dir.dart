import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'app_log.dart';
import 'data_safety.dart';
import 'native_channels.dart';

/// 数据目录统一存放结构（2026-12-25 定案）：
///
/// 公共目录默认 `Download/清聆/`，子目录固定中文名：
/// - `回收站/` 回收站音频 + 记录（带 .nomedia，卸载不丢）
/// - `备份/`   备份文件（本批只建目录，备份功能下一批）
/// - `清单/`   删除清单 / 导出清单文本
///
/// 数据目录可自定义（设置→工具→数据目录）：换到任意文件夹，
/// 子结构不变。默认目录走 MediaStore Downloads 集合写入
/// （无感、不用授权）；自定义目录走 SAF 目录授权（持久保存）。
/// 两条路线在原生层收敛成同一套操作，Dart 侧只认 [DataStore]。
class DataDir {
  static const trashSub = '回收站';
  static const backupSub = '备份';
  static const listSub = '清单';
  static const subs = [trashSub, backupSub, listSub];

  static const defaultDisplayPath = 'Download/清聆';

  static const _prefMode = 'data_dir_mode'; // default / custom
  static const _prefUri = 'data_dir_uri';
  static const _prefPath = 'data_dir_path';
  static const _prefMigrated = 'data_dir_migrated_v1';

  static String _mode = 'default';
  static String? _uri;
  static String _displayPath = defaultDisplayPath;
  static bool _loaded = false;

  /// 迁移失败时本会话继续用旧回收站位置（不丢数据，下次启动重试）。
  static bool legacyTrashFallback = false;

  /// 单元测试覆盖数据目录根的钩子；生产代码保持 null。
  static Directory? testRoot;

  /// 单元测试按根描述注入存储的钩子；生产保持 null。
  static DataStore Function(Map<String, dynamic> desc)? testStoreForDesc;

  /// 单元测试注入 prefs 写成败的钩子（value 为 null 表示删除）；
  /// 生产保持 null 走 SharedPreferences。
  static Future<bool> Function(String key, String? value)? testPrefWriter;

  static bool get isCustom => _mode == 'custom' && _uri != null;
  static String get displayPath => isCustom ? _displayPath : defaultDisplayPath;

  /// 当前根描述（原生通道用）：默认或自定义 SAF。
  static Map<String, dynamic> get rootDesc =>
      isCustom ? {'type': 'custom', 'uri': _uri} : {'type': 'default'};

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      _mode = prefs.getString(_prefMode) ?? 'default';
      _uri = prefs.getString(_prefUri);
      _displayPath = prefs.getString(_prefPath) ?? defaultDisplayPath;
      if (_mode == 'custom' && (_uri == null || _uri!.isEmpty)) {
        _mode = 'default';
      }
    } catch (e) {
      AppLog.warn('data_dir ignored error', e);
    }
  }

  /// 当前数据目录的存储抽象。
  static DataStore get store {
    if (testRoot != null) return LocalDataStore(testRoot!);
    return ChannelDataStore(rootDesc);
  }

  /// 建齐子目录 + 回收站 .nomedia。失败静默（后续写入会再试）。
  static Future<void> ensureStructure() =>
      DataOpQueue.run('dataDir.ensureStructure', () async {
        await load();
        try {
          await store.ensureStructure();
        } catch (e) {
          AppLog.error('[song_dedup] data dir ensure failed', e);
        }
      });

  /// 路径是否落在公共 Music 目录内（回收站歌会被扫回曲库，必须拦）。
  static bool isInMusicDir(String path) {
    final p = path.replaceAll('\\', '/');
    final segs = p.split('/').where((s) => s.isNotEmpty).toList();
    // /storage/emulated/0/Music/... 或相对路径 Music/...
    if (segs.length >= 4 &&
        segs[0] == 'storage' &&
        segs[1] == 'emulated' &&
        segs[3] == 'Music') {
      return true;
    }
    return segs.isNotEmpty && segs.first == 'Music';
  }

  /// 弹系统目录选择器，返回选中的 {uri, path}；取消返回 null。
  /// 只选不切换，切换（含搬移确认）由 [switchTo] 执行。
  static Future<({String uri, String path})?> pickDirectory() async {
    try {
      final r = await SystemChannel.channel.invokeMapMethod<String, dynamic>(
        'pickDirectory',
      );
      if (r == null) return null;
      return (uri: r['uri'] as String, path: r['path'] as String? ?? '');
    } catch (e) {
      AppLog.warn('data_dir error', e);
      return null;
    }
  }

  /// 切换数据目录根。[uri] 为 null 表示恢复默认 Download/清聆。
  /// [moveExisting] 为 true 时把旧根三个子目录的文件搬到新根
  /// （Dart 侧逐个复制、哈希校验、冲突改名/日志合并、
  /// journal 记录，全部成功才删旧，D6）；搬移失败返回 false
  /// 且不切换，旧数据原样保留。全局串行，与回收站/备份互斥。
  static Future<bool> switchTo({
    String? uri,
    String? path,
    required bool moveExisting,
  }) => DataOpQueue.run(
    'dataDir.switchTo',
    () => _switchTo(uri: uri, path: path, moveExisting: moveExisting),
  );

  static Future<bool> _switchTo({
    String? uri,
    String? path,
    required bool moveExisting,
  }) async {
    await load();
    final oldDesc = rootDesc;
    final newDesc = uri == null
        ? <String, dynamic>{'type': 'default'}
        : <String, dynamic>{'type': 'custom', 'uri': uri};
    if (oldDesc['type'] == newDesc['type'] &&
        oldDesc['uri'] == newDesc['uri']) {
      return true;
    }
    try {
      final newStore =
          testStoreForDesc?.call(newDesc) ?? ChannelDataStore(newDesc);
      await newStore.ensureStructure();
      if (moveExisting) {
        // 不再用原生 moveBetween（同大小当同内容、列目录
        // 失败当成功，DataDir.kt 创造者侧）；Dart 侧搬移
        // 做哈希校验与冲突处理，失败如实传播。
        final oldStore =
            testStoreForDesc?.call(oldDesc) ?? ChannelDataStore(oldDesc);
        final ok = await moveBetweenStores(oldStore, newStore);
        if (!ok) return false;
      }
      // 先落盘、全部成功才切内存（#7）：写失败内存保持旧根，
      // 已写一半的 prefs 尽力恢复旧值，内存与落盘不分叉。
      final prefs = await SharedPreferences.getInstance();
      Future<bool> writePref(String key, String? value) async {
        final hook = testPrefWriter;
        if (hook != null) return hook(key, value);
        return value == null
            ? prefs.remove(key)
            : prefs.setString(key, value);
      }

      final newMode = uri == null ? 'default' : 'custom';
      final newPath = uri == null
          ? defaultDisplayPath
          : (path == null || path.isEmpty)
          ? '自定义目录'
          : path;
      final ok =
          await writePref(_prefMode, newMode) &&
          await writePref(_prefUri, uri) &&
          await writePref(_prefPath, uri == null ? null : newPath);
      if (!ok) {
        await writePref(_prefMode, _mode);
        await writePref(_prefUri, _uri);
        await writePref(
          _prefPath,
          _mode == 'custom' ? _displayPath : null,
        );
        AppLog.error('[song_dedup] data dir switch prefs write failed');
        return false;
      }
      _mode = newMode;
      _uri = uri;
      _displayPath = newPath;
      legacyTrashFallback = false;
      return true;
    } catch (e) {
      AppLog.error('[song_dedup] data dir switch failed', e);
      return false;
    }
  }

  /// 两根之间搬移三个子目录（D6）：逐文件拷出算哈希、
  /// 目标已有同内容跳过、不同内容冲突改名（回收站日志/
  /// pending 例外：合并记录）、拷入后回读哈希校验；
  /// 全部校验通过才删旧文件。journal 写在目标清单子目录，
  /// 失败保留供排查/重试，成功删除。任一步失败返回 false，
  /// 旧文件原样保留（已拷到新位置的副本留着，重试按哈希跳过）。
  static Future<bool> moveBetweenStores(
    DataStore from,
    DataStore to, {
    Directory? tempDirOverride,
  }) async {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final journalName = '.move-journal-$stamp.json';
    final moved = <Map<String, dynamic>>[];
    Directory? tempDir;
    Future<void> writeJournal(String state) async {
      try {
        await to.writeTextVerified(
          listSub,
          journalName,
          jsonEncode({
            'version': 1,
            'state': state,
            'time': DateTime.now().toIso8601String(),
            'moved': moved,
          }),
        );
      } catch (e) {
        AppLog.error('data_dir move journal failed', e);
      }
    }

    try {
      await to.ensureStructure();
      tempDir =
          tempDirOverride ??
          await Directory.systemTemp.createTemp('qingling_move');
      await writeJournal('started');
      // 先列全部子目录：列失败直接抛、整体中止，不装空目录。
      final plan = <String, List<DataEntry>>{};
      for (final sub in subs) {
        final entries = await from.list(sub);
        // 原生 list 失败已向上抛；已知文件探针再兜一层，
        // 日志在却列不出即判失败。
        if (sub == trashSub &&
            entries.isEmpty &&
            await from.exists(sub, 'trash_log.json')) {
          throw StateError('list trash failed but log exists');
        }
        plan[sub] = entries
            .where(
              (e) =>
                  e.name != '.nomedia' &&
                  !e.name.startsWith('.tmp-') &&
                  !e.name.startsWith('.move-journal-'),
            )
            .toList();
      }
      // 回收站日志/pending 最后处理（#6）：音频冲突改名先定，
      // 日志记录再按改名 remap，不让记录指向旧名丢记录。
      final trashRemap = <String, String>{};
      for (final sub in subs) {
        final entries = [...plan[sub]!]..sort((a, b) {
          int rank(DataEntry e) =>
              (e.name == 'trash_log.json' || e.name == 'trash_pending.json')
              ? 1
              : 0;
          return rank(a).compareTo(rank(b));
        });
        for (final entry in entries) {
          final name = entry.name;
          final srcTmp = File('${tempDir.path}/src-$sub-$name');
          await srcTmp.parent.create(recursive: true);
          if (!await from.copyOut(sub, name, srcTmp.path)) {
            throw StateError('copyOut failed $sub/$name');
          }
          final srcHash = await hashFile(srcTmp);
          if (await srcTmp.length() != entry.size) {
            throw StateError('size mismatch $sub/$name');
          }
          var destName = name;
          if (await to.exists(sub, name)) {
            final destTmp = File('${tempDir.path}/dst-$sub-$name');
            if (!await to.copyOut(sub, name, destTmp.path)) {
              throw StateError('dest copyOut failed $sub/$name');
            }
            final destHash = await hashFile(destTmp);
            if (destHash == srcHash) {
              moved.add({
                'sub': sub,
                'name': name,
                'dest': name,
                'hash': srcHash,
                'action': 'already',
              });
              continue;
            }
            if (sub == trashSub &&
                (name == 'trash_log.json' || name == 'trash_pending.json')) {
              // 日志冲突合并记录，不改名（改名等于丢记录）；
              // 记录按音频冲突改名 remap（#6）。
              final mergedOk = await _mergeTrashJson(
                to,
                sub,
                name,
                await srcTmp.readAsString(),
                remap: trashRemap,
              );
              if (!mergedOk) throw StateError('log merge failed $name');
              moved.add({
                'sub': sub,
                'name': name,
                'dest': name,
                'hash': srcHash,
                'action': 'merged',
              });
              continue;
            }
            destName = await nextAvailableNameAsync(
              name,
              (c) => to.exists(sub, c),
              tag: '搬移冲突',
            );
            if (sub == trashSub) trashRemap[name] = destName;
          }
          if (sub == trashSub &&
              (name == 'trash_log.json' || name == 'trash_pending.json') &&
              trashRemap.isNotEmpty) {
            // 目标无日志但音频改了名：记录 remap 后写入，
            // 不原样拷入指向旧名（#6）。
            final records = tryParseTrashLog(await srcTmp.readAsString());
            if (records == null) {
              throw StateError('log parse failed $name');
            }
            _applyTrashRemap(records, trashRemap);
            if (!await to.writeTextVerified(
              sub,
              name,
              encodeTrashLog(records),
            )) {
              throw StateError('log remap write failed $name');
            }
            moved.add({
              'sub': sub,
              'name': name,
              'dest': name,
              'hash': srcHash,
              'action': 'remapped',
            });
            continue;
          }
          if (!await to.copyIn(sub, destName, srcTmp.path)) {
            throw StateError('copyIn failed $sub/$destName');
          }
          final verifyTmp = File('${tempDir.path}/verify-$sub-$destName');
          if (!await to.copyOut(sub, destName, verifyTmp.path) ||
              await hashFile(verifyTmp) != srcHash) {
            throw StateError('hash verify failed $sub/$destName');
          }
          moved.add({
            'sub': sub,
            'name': name,
            'dest': destName,
            'hash': srcHash,
            'action': 'copied',
          });
        }
      }
      await writeJournal('copied');
      // 全部校验通过才删旧；删不掉判失败，旧数据保留重试。
      for (final m in moved) {
        final sub = m['sub'] as String;
        final name = m['name'] as String;
        await from.delete(sub, name);
        if (await from.exists(sub, name)) {
          throw StateError('delete old failed $sub/$name');
        }
      }
      await to.delete(listSub, journalName);
      return true;
    } catch (e) {
      AppLog.error('[song_dedup] data dir move failed', e);
      await writeJournal('failed: $e');
      return false;
    } finally {
      try {
        if (tempDirOverride == null && tempDir != null) {
          await tempDir.delete(recursive: true);
        }
      } catch (e) {
        AppLog.warn('data_dir move temp cleanup failed', e);
      }
    }
  }

  /// 回收站日志/pending 合并：按 trashPath+time 并集，
  /// 校验写回。任一侧损坏判失败（不覆盖、不丢记录）。
  static void _applyTrashRemap(
    List<Map<String, dynamic>> records,
    Map<String, String> remap,
  ) {
    if (remap.isEmpty) return;
    for (final r in records) {
      final tp = r['trashPath'];
      if (tp is String) {
        final base = tp.split('/').last;
        final renamed = remap[base];
        if (renamed != null) r['trashPath'] = renamed;
      }
    }
  }

  static Future<bool> _mergeTrashJson(
    DataStore to,
    String sub,
    String name,
    String incomingRaw, {
    Map<String, String> remap = const {},
  }) async {
    final incoming = tryParseTrashLog(incomingRaw);
    if (incoming != null) _applyTrashRemap(incoming, remap);
    final existingRaw = await to.readText(sub, name);
    final existing = existingRaw == null
        ? <Map<String, dynamic>>[]
        : tryParseTrashLog(existingRaw);
    if (incoming == null || existing == null) return false;
    String keyOf(Map<String, dynamic> r) =>
        '${(r['trashPath'] as String).split('/').last}|${r['time']}';
    final known = existing.map(keyOf).toSet();
    for (final r in incoming) {
      if (known.add(keyOf(r))) existing.add(r);
    }
    return to.writeTextVerified(sub, name, encodeTrashLog(existing));
  }

  /// 旧回收站位置（Android/data/.../files/trash，回退内部文档 trash）。
  static Future<Directory> _legacyTrashDir() async {
    final base =
        await getExternalStorageDirectory() ??
        await getApplicationDocumentsDirectory();
    return Directory('${base.path}/trash');
  }

  static Future<void>? _migrating;

  /// 旧 trash/ 的音频 + 记录搬到 数据目录/回收站/。
  /// 逐个复制并校验大小，全部成功才删旧文件；任一步失败保留旧
  /// 文件、本会话继续用旧位置，后续启动/回前台/授权后重试。
  /// 绝不先删后拷。
  ///
  /// 完成标记 [_prefMigrated] 只作记录、**不作闸门**：每次都实查
  /// 旧目录有没有文件。原因是标记可能在旧文件当时不可见时被误置
  /// （卸载重装后 shell 造的旧目录、未授权时列目录失败等，2026-12-25
  /// 脚本实测迁移永不发生），若拿标记当闸门就永远不再重试。旧目录
  /// 为空的代价只是一次 list，可忽略。失败时清掉标记。
  ///
  /// [legacyDirOverride]/[storeOverride] 仅供单元测试注入。
  static Future<void> migrateLegacyTrash({
    Directory? legacyDirOverride,
    DataStore? storeOverride,
  }) {
    // 并发调用（启动 + 回前台 + 扫描授权后）只跑一份，
    // 且经全局串行队列与回收站/搬移互斥（D2）。
    return _migrating ??= DataOpQueue.run(
      'dataDir.migrateLegacyTrash',
      () => _migrateLegacyTrash(
        legacyDirOverride: legacyDirOverride,
        storeOverride: storeOverride,
      ),
    ).whenComplete(() => _migrating = null);
  }

  static Future<void> _migrateLegacyTrash({
    Directory? legacyDirOverride,
    DataStore? storeOverride,
  }) async {
    await load();
    if (testRoot != null && storeOverride == null) return;
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
      final legacy = legacyDirOverride ?? await _legacyTrashDir();
      List<File> files;
      try {
        files = await legacy.exists()
            ? await legacy.list().where((e) => e is File).cast<File>().toList()
            : <File>[];
      } catch (e) {
        // 列不了旧目录（属主/权限问题，2026-12-25 实测：shell 造的
        // Android/data/.../files/trash 应用 list 报 Permission denied）：
        // 不能当作「没有旧文件」置标记，否则永不重试；但也不能回退
        // 旧位置——列都列不了的目录当回收站存储只会让新删除也失败。
        // 旧文件原样保留、新回收站走新位置、每次启动重试，目录一旦
        // 可读（真实升级时旧目录是应用自己建的、本就可读）即迁移合并。
        legacyTrashFallback = false;
        await prefs.remove(_prefMigrated);
        AppLog.error(
          '[song_dedup] trash migration cannot list legacy '
          '${legacy.path}: $e, keep legacy and retry later',
        );
        return;
      }
      if (files.isEmpty) {
        legacyTrashFallback = false;
        await prefs.setBool(_prefMigrated, true);
        return;
      }
      AppLog.info(
        '[song_dedup] trash migration: ${files.length} legacy '
        'file(s) in ${legacy.path}',
      );
      if (storeOverride == null) await ensureStructure();
      final s = storeOverride ?? store;
      // 先搬音频（记录最后搬，记录在新位置出现即代表迁移完成）。
      // 哈希校验（D6）：同大小不同内容不算已搬好，冲突改名
      // 搬入并在日志合并时 remap 记录指向新名。
      final remap = <String, String>{};
      final tempDir = await Directory.systemTemp.createTemp('qingling_migrate');
      try {
        for (final f in files) {
          final name = f.path.split('/').last;
          if (name == 'trash_log.json' || name == '.nomedia') continue;
          final size = await f.length();
          final srcHash = await hashFile(f);
          var destName = name;
          if (await s.exists(trashSub, name)) {
            final destTmp = File('${tempDir.path}/dst-$name');
            if (!await s.copyOut(trashSub, name, destTmp.path)) {
              throw StateError('dest copyOut failed $name');
            }
            if (await hashFile(destTmp) == srcHash) continue; // 已搬好
            destName = await nextAvailableNameAsync(
              name,
              (c) => s.exists(trashSub, c),
              tag: '迁移冲突',
            );
            remap[name] = destName;
          }
          final ok = await s.copyIn(trashSub, destName, f.path);
          final verifyTmp = File('${tempDir.path}/verify-$destName');
          final verified =
              ok &&
              await s.sizeOf(trashSub, destName) == size &&
              await s.copyOut(trashSub, destName, verifyTmp.path) &&
              await hashFile(verifyTmp) == srcHash;
          if (!verified) {
            legacyTrashFallback = true;
            await prefs.remove(_prefMigrated);
            AppLog.error(
              '[song_dedup] trash migration failed at $name, '
              'keep legacy and retry later',
            );
            return;
          }
        }
      } finally {
        try {
          await tempDir.delete(recursive: true);
        } catch (e) {
          AppLog.warn('data_dir migrate temp cleanup failed', e);
        }
      }
      // 记录：转换 trashPath 为纯文件名后写新格式（带 version）
      final logFile = File('${legacy.path}/trash_log.json');
      if (await logFile.exists()) {
        final legacyRecords = tryParseTrashLog(await logFile.readAsString());
        if (legacyRecords == null) {
          // 旧日志损坏：不覆盖新日志、不删旧文件，保留重试。
          legacyTrashFallback = true;
          await prefs.remove(_prefMigrated);
          AppLog.error(
            '[song_dedup] trash migration legacy log corrupt, '
            'keep legacy and retry later',
          );
          return;
        }
        final converted = legacyRecords.map((r) {
          final m = Map<String, dynamic>.from(r);
          final base = (m['trashPath'] as String).split('/').last;
          m['trashPath'] = remap[base] ?? base;
          return m;
        }).toList();
        // 与新位置已有记录合并（按 trashPath+time 并集，
        // 任一侧损坏判失败不覆盖，D6）。
        final existingRaw = await s.readText(trashSub, 'trash_log.json');
        final existing = existingRaw == null
            ? <Map<String, dynamic>>[]
            : tryParseTrashLog(existingRaw);
        if (existing == null) {
          legacyTrashFallback = true;
          await prefs.remove(_prefMigrated);
          AppLog.error(
            '[song_dedup] trash migration dest log corrupt, '
            'keep legacy and retry later',
          );
          return;
        }
        String keyOf(Map<String, dynamic> r) =>
            '${(r['trashPath'] as String).split('/').last}|${r['time']}';
        final merged = <String, Map<String, dynamic>>{};
        for (final r in [...existing, ...converted]) {
          merged[keyOf(r)] = r;
        }
        // 校验写：临时名+正名回读哈希都过才算成功（D1/D6）。
        final ok = await s.writeTextVerified(
          trashSub,
          'trash_log.json',
          encodeTrashLog(merged.values.toList()),
        );
        final back = ok ? await s.readText(trashSub, 'trash_log.json') : null;
        final backRecords = back == null ? null : tryParseTrashLog(back);
        if (!ok || backRecords == null || backRecords.length < merged.length) {
          legacyTrashFallback = true;
          await prefs.remove(_prefMigrated);
          AppLog.error(
            '[song_dedup] trash migration log write unverified, '
            'keep legacy and retry later',
          );
          return;
        }
      }
      // 全部校验通过才删旧文件；删不掉清标记下次重试清理
      // （重试按哈希跳过已搬文件，不会重复或丢数据）。
      var allDeleted = true;
      for (final f in files) {
        try {
          await f.delete();
          if (await f.exists()) allDeleted = false;
        } catch (e) {
          AppLog.warn('data_dir ignored error', e);
          allDeleted = false;
        }
      }
      legacyTrashFallback = false;
      if (allDeleted) {
        await prefs.setBool(_prefMigrated, true);
      } else {
        await prefs.remove(_prefMigrated);
      }
      AppLog.info('[song_dedup] trash migrated to data dir');
    } catch (e) {
      legacyTrashFallback = true;
      try {
        await prefs?.remove(_prefMigrated);
      } catch (e) {
        AppLog.warn('data_dir ignored error', e);
      }
      AppLog.error('[song_dedup] trash migration error, retry later', e);
    }
  }

  /// 回收站实际用的存储与子目录名（迁移失败时回退旧位置）。
  static Future<({DataStore store, String sub})> trashStore() async {
    await load();
    if (testRoot != null) return (store: store, sub: trashSub);
    if (legacyTrashFallback) {
      final legacy = await _legacyTrashDir();
      return (store: LocalDataStore(legacy.parent), sub: 'trash');
    }
    return (store: store, sub: trashSub);
  }
}

/// trash_log.json 严格解析：兼容旧格式（纯数组）与新格式
/// （{version:1, records:[...]}）。损坏（JSON 坏、结构不对、
/// 条目不是对象、trashPath 非字符串）返回 null，与「空日志」
/// 严格区分——损坏时绝不能当空日志去清扫/覆盖（D1）。
List<Map<String, dynamic>>? tryParseTrashLog(String raw) {
  try {
    final decoded = jsonDecode(raw);
    final List list;
    if (decoded is List) {
      list = decoded;
    } else if (decoded is Map && decoded['records'] is List) {
      list = decoded['records'] as List;
    } else {
      return null;
    }
    final out = <Map<String, dynamic>>[];
    final seenNames = <String>{};
    for (final e in list) {
      if (e is! Map) return null;
      final m = Map<String, dynamic>.from(e);
      if (m['trashPath'] is! String) return null;
      // 同 trashName 重复记录只留第一份（M19 唯一性）；
      // 语义无效的条目保留在表里（清扫靠它认领文件不误删），
      // 使用处逐条校验隔离，见 isValidTrashRecordMap。
      final name = (m['trashPath'] as String).split('/').last;
      if (!seenNames.add(name)) continue;
      out.add(m);
    }
    return out;
  } catch (e) {
    AppLog.error('data_dir trash log corrupt', e);
    return null;
  }
}

/// 兼容旧调用的宽松解析：损坏按空列表。数据安全关键路径
/// （删除/清扫/覆盖写）必须用 [tryParseTrashLog] 区分损坏。
List<Map<String, dynamic>> parseTrashLog(String raw) =>
    tryParseTrashLog(raw) ?? [];

String encodeTrashLog(List<Map<String, dynamic>> records) =>
    jsonEncode({'version': 1, 'records': records});

class DataEntry {
  final String name;
  final int size;
  const DataEntry(this.name, this.size);
}

/// 数据目录存储抽象：子目录（回收站/备份/清单）+ 文件名寻址。
abstract class DataStore {
  Future<void> ensureStructure();
  Future<bool> writeText(String sub, String name, String content);
  Future<String?> readText(String sub, String name);
  Future<bool> copyIn(String sub, String name, String srcPath);
  Future<bool> copyOut(String sub, String name, String destPath);
  Future<bool> delete(String sub, String name);
  Future<bool> exists(String sub, String name);
  Future<int?> sizeOf(String sub, String name);
  Future<List<DataEntry>> list(String sub);

  /// 文件内容 sha256（复制后哈希校验用，M21）；读不到返回 null。
  Future<String?> hashOf(String sub, String name);
}

/// 校验写：先写临时名并回读比对哈希，再写正名并回读
/// 比对哈希，两步都过才算成功（D1）。原生 writeText
/// 已是临时名+改名替换的原子写，本地存储同理。
extension DataStoreVerifiedWrite on DataStore {
  Future<bool> writeTextVerified(
    String sub,
    String name,
    String content,
  ) async {
    final tmpName = '.tmp-$name-${DateTime.now().microsecondsSinceEpoch}';
    final expected = hashText(content);
    try {
      if (!await writeText(sub, tmpName, content)) return false;
      final tmpBack = await readText(sub, tmpName);
      if (tmpBack == null || hashText(tmpBack) != expected) return false;
      if (!await writeText(sub, name, content)) return false;
      final back = await readText(sub, name);
      return back != null && hashText(back) == expected;
    } finally {
      try {
        await delete(sub, tmpName);
      } catch (e) {
        AppLog.warn('data_dir tmp cleanup failed', e);
      }
    }
  }
}

/// 本地文件系统实现（单元测试与旧位置回退用）。
class LocalDataStore implements DataStore {
  final Directory root;
  LocalDataStore(this.root);

  Directory _dir(String sub) => Directory('${root.path}/$sub');
  File _file(String sub, String name) => File('${root.path}/$sub/$name');

  @override
  Future<void> ensureStructure() async {
    for (final sub in DataDir.subs) {
      await _dir(sub).create(recursive: true);
      // 与原生层一致：每个子目录一个 .nomedia，已有不重建
      final nomedia = _file(sub, '.nomedia');
      if (!await nomedia.exists()) await nomedia.create();
    }
  }

  /// 原子写：同目录临时文件写满刷盘后重命名覆盖，
  /// 写一半崩溃不留半截正名文件；目标是符号链接时拒绝
  /// （不跟随链接写到别处）。
  Future<bool> _atomicWrite(String sub, String name, List<int> bytes) async {
    try {
      final dir = _dir(sub);
      await dir.create(recursive: true);
      final dest = _file(sub, name);
      final type = await FileSystemEntity.type(dest.path, followLinks: false);
      if (type == FileSystemEntityType.link ||
          type == FileSystemEntityType.directory) {
        AppLog.warn('data_dir refuse write over $type');
        return false;
      }
      final tmp = File(
        '${dir.path}/.tmp-$name-${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        await tmp.writeAsBytes(bytes, flush: true);
        await tmp.rename(dest.path);
        return true;
      } finally {
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (e) {
          AppLog.warn('data_dir tmp cleanup failed', e);
        }
      }
    } catch (e) {
      AppLog.warn('data_dir error', e);
      return false;
    }
  }

  @override
  Future<bool> writeText(String sub, String name, String content) =>
      _atomicWrite(sub, name, utf8.encode(content));

  @override
  Future<String?> readText(String sub, String name) async {
    try {
      final f = _file(sub, name);
      if (!await f.exists()) return null;
      return await f.readAsString();
    } catch (e) {
      AppLog.warn('data_dir error', e);
      return null;
    }
  }

  @override
  Future<bool> copyIn(String sub, String name, String srcPath) async {
    File? tmp;
    try {
      final srcType = await FileSystemEntity.type(srcPath, followLinks: false);
      if (srcType != FileSystemEntityType.file) return false;
      final dir = _dir(sub);
      await dir.create(recursive: true);
      final dest = _file(sub, name);
      final type = await FileSystemEntity.type(dest.path, followLinks: false);
      if (type == FileSystemEntityType.link ||
          type == FileSystemEntityType.directory) {
        return false;
      }
      // 流式拷到同目录临时文件再重命名，大文件不进内存、
      // 写一半不留半截正名文件。
      tmp = File(
        '${dir.path}/.tmp-$name-${DateTime.now().microsecondsSinceEpoch}',
      );
      await File(srcPath).copy(tmp.path);
      await tmp.rename(dest.path);
      return true;
    } catch (e) {
      AppLog.warn('data_dir error', e);
      return false;
    } finally {
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (e) {
        AppLog.warn('data_dir tmp cleanup failed', e);
      }
    }
  }

  /// 拷出同样走临时文件+重命名：目标已有文件时整份替换，
  /// 不留半截；目标是符号链接/目录时拒绝，不跟随链接。
  /// 恢复流程会在调用前先做冲突改名，这里是最后防线。
  @override
  Future<bool> copyOut(String sub, String name, String destPath) async {
    File? tmp;
    try {
      final src = _file(sub, name);
      if (!await src.exists()) return false;
      final dest = File(destPath);
      await dest.parent.create(recursive: true);
      final type = await FileSystemEntity.type(destPath, followLinks: false);
      if (type == FileSystemEntityType.link ||
          type == FileSystemEntityType.directory) {
        AppLog.warn('data_dir refuse copyOut over $type');
        return false;
      }
      tmp = File(
        '$destPath.qingling-tmp-${DateTime.now().microsecondsSinceEpoch}',
      );
      await src.copy(tmp.path);
      await tmp.rename(destPath);
      return true;
    } catch (e) {
      AppLog.warn('data_dir error', e);
      return false;
    } finally {
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (e) {
        AppLog.warn('data_dir tmp cleanup failed', e);
      }
    }
  }

  @override
  Future<bool> delete(String sub, String name) async {
    try {
      final f = _file(sub, name);
      if (await f.exists()) await f.delete();
      return true;
    } catch (e) {
      AppLog.warn('data_dir error', e);
      return false;
    }
  }

  @override
  Future<bool> exists(String sub, String name) => _file(sub, name).exists();

  @override
  Future<int?> sizeOf(String sub, String name) async {
    try {
      final f = _file(sub, name);
      if (!await f.exists()) return null;
      return await f.length();
    } catch (e) {
      AppLog.warn('data_dir error', e);
      return null;
    }
  }

  @override
  Future<String?> hashOf(String sub, String name) async {
    try {
      final f = _file(sub, name);
      if (!await f.exists()) return null;
      return await hashFile(f);
    } catch (e) {
      AppLog.warn('data_dir hashOf failed', e);
      return null;
    }
  }

  /// 列目录失败向上抛（D6 失败传播）：目录不存在才返回空，
  /// 读不了绝不能装作空目录，否则清扫/搬移会误判成功。
  @override
  Future<List<DataEntry>> list(String sub) async {
    final out = <DataEntry>[];
    final dir = _dir(sub);
    // 不存在=空目录；存在但不是目录（根被文件占等）是
    // 读取失败，抛错不装空（#14）。
    final type = await FileSystemEntity.type(dir.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      final rootType = await FileSystemEntity.type(
        root.path,
        followLinks: false,
      );
      if (rootType != FileSystemEntityType.notFound &&
          rootType != FileSystemEntityType.directory) {
        throw FileSystemException('data root is not a directory', root.path);
      }
      return out;
    }
    if (type != FileSystemEntityType.directory) {
      throw FileSystemException('data sub is not a directory', dir.path);
    }
    await for (final e in dir.list()) {
      if (e is File) {
        out.add(DataEntry(e.path.split('/').last, await e.length()));
      }
    }
    return out;
  }
}

/// 原生通道实现：默认根走 MediaStore Downloads，自定义根走 SAF。
class ChannelDataStore implements DataStore {
  final Map<String, dynamic> rootDesc;
  ChannelDataStore(this.rootDesc);

  Future<T?> _call<T>(String method, [Map<String, dynamic>? args]) async {
    try {
      return await SystemChannel.channel.invokeMethod<T>(method, {
        'root': rootDesc,
        ...?args,
      });
    } catch (e) {
      AppLog.warn('[song_dedup] datadir $method failed', e);
      return null;
    }
  }

  @override
  Future<void> ensureStructure() async {
    await _call<bool>('ensureStructure', {'subs': DataDir.subs});
  }

  @override
  Future<bool> writeText(String sub, String name, String content) async =>
      await _call<bool>('writeText', {
        'sub': sub,
        'name': name,
        'content': content,
      }) ??
      false;

  @override
  Future<String?> readText(String sub, String name) =>
      _call<String>('readText', {'sub': sub, 'name': name});

  @override
  Future<bool> copyIn(String sub, String name, String srcPath) async =>
      await _call<bool>('copyIn', {
        'sub': sub,
        'name': name,
        'srcPath': srcPath,
      }) ??
      false;

  @override
  Future<bool> copyOut(String sub, String name, String destPath) async =>
      await _call<bool>('copyOut', {
        'sub': sub,
        'name': name,
        'destPath': destPath,
      }) ??
      false;

  @override
  Future<bool> delete(String sub, String name) async =>
      await _call<bool>('delete', {'sub': sub, 'name': name}) ?? false;

  @override
  Future<bool> exists(String sub, String name) async =>
      await _call<bool>('exists', {'sub': sub, 'name': name}) ?? false;

  @override
  Future<int?> sizeOf(String sub, String name) =>
      _call<int>('sizeOf', {'sub': sub, 'name': name});

  /// 通道存储无直接哈希：拷出到临时文件算哈希再删。
  /// 多一次整文件 IO，换复制内容可验证（M21）。
  @override
  Future<String?> hashOf(String sub, String name) async {
    File? tmp;
    try {
      tmp = File(
        '${Directory.systemTemp.path}/qingling-hash-${DateTime.now().microsecondsSinceEpoch}',
      );
      if (!await copyOut(sub, name, tmp.path)) return null;
      return await hashFile(tmp);
    } catch (e) {
      AppLog.warn('data_dir channel hashOf failed', e);
      return null;
    } finally {
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  /// 列目录失败向上抛：原生 list 失败走 error 通道，
  /// 这里绝不装作空目录，清扫/搬移据此中止。
  @override
  Future<List<DataEntry>> list(String sub) async {
    final r = await _call<List<dynamic>>('list', {'sub': sub});
    if (r == null) throw StateError('datadir list $sub failed');
    return r.map((e) {
      final m = Map<String, dynamic>.from(e as Map);
      return DataEntry(m['name'] as String, (m['size'] as num).toInt());
    }).toList();
  }
}
