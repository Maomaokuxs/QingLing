import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../app_log.dart';
import 'online_models.dart';

/// 音源插件存储：应用文档目录 plugins/ 下存 .js 本体，
/// index.json 存元数据（启用状态、用户变量值）。
/// [sources] 是界面唯一数据源：没导入任何音源时为空，
/// 边栏「在线」入口据此显隐，删光自动消失。
class PluginStore {
  PluginStore._();
  static final PluginStore instance = PluginStore._();

  /// 测试注入目录；生产为 null 走应用文档目录/plugins。
  @visibleForTesting
  static Directory? testDir;

  final ValueNotifier<List<OnlineSourceMeta>> sources = ValueNotifier(const []);

  /// 加载期问题（索引损坏/插件文件丢失）：管理页可见提示，
  /// 与「从未导入」的真空状态区分，不再只记日志装没事。
  final ValueNotifier<String?> loadIssue = ValueNotifier(null);

  /// 索引保存失败提示：变更已回滚，管理页可见。
  final ValueNotifier<String?> saveIssue = ValueNotifier(null);

  /// 全部变更串行执行，防并发保存/删除互相覆盖索引。
  Future<void> _mutex = Future.value();

  /// 文件暂时缺失的索引条目原样保留：下次写索引时
  /// 一并写回，存储暂不可用不把记录抹掉；重新导入
  /// 同名或删除时才清掉对应保留条目。
  List<Map<String, dynamic>> _preservedRaw = [];

  Future<T> _serialized<T>(Future<T> Function() op) {
    final completer = Completer<T>();
    _mutex = _mutex.then((_) async {
      try {
        completer.complete(await op());
      } catch (e) {
        completer.completeError(e);
      }
    });
    return completer.future;
  }

  bool get hasAny => sources.value.isNotEmpty;
  List<OnlineSourceMeta> get enabled =>
      sources.value.where((s) => s.enabled).toList();

  OnlineSourceMeta? byId(String id) {
    for (final s in sources.value) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// 应用私有目录（在线缓存等独立存放用）。
  Future<Directory> baseDir() => _dir();

  Future<Directory> _dir() async {
    final base = testDir ?? await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/plugins');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// 启动加载索引；索引坏了不阻塞启动，但把问题记进
  /// [loadIssue] 让管理页提示（与真空状态区分），插件
  /// 文件还在目录里但不自动认领（避免认错半成品），
  /// 重新导入即可恢复。文件丢失的条目隐藏并计数提示。
  Future<void> load() => _serialized(_load);

  Future<void> _load() async {
    try {
      final dir = await _dir();
      final index = File('${dir.path}/index.json');
      if (!await index.exists()) {
        sources.value = const [];
        _preservedRaw = [];
        loadIssue.value = null;
        return;
      }
      final decoded = jsonDecode(await index.readAsString());
      if (decoded is! Map || decoded['sources'] is! List) {
        await _backupCorruptIndex(dir);
        sources.value = const [];
        _preservedRaw = [];
        loadIssue.value = '插件索引已损坏，现有插件未加载。重新导入插件即可恢复。';
        AppLog.error('plugin store index malformed');
        return;
      }
      final list = <OnlineSourceMeta>[];
      final preserved = <Map<String, dynamic>>[];
      final seenIds = <String>{};
      final seenFiles = <String>{};
      var missing = 0;
      var invalid = 0;
      for (final e in (decoded['sources'] as List).take(256)) {
        if (e is! Map) {
          invalid++;
          continue;
        }
        final rawEntry = Map<String, dynamic>.from(e);
        final meta = OnlineSourceMeta.fromJson(rawEntry);
        // 字段校验：id 形态、文件名只能是目录内 .js
        // 基名（防 ../ 穿越）、重复 id/文件名只留首个。
        if (!_isValidId(meta.id) ||
            meta.platform.isEmpty ||
            !_isSafeFileName(meta.fileName) ||
            !seenIds.add(meta.id) ||
            !seenFiles.add(meta.fileName)) {
          invalid++;
          continue;
        }
        // 插件文件暂缺的条目不展示，但原样保留进
        // 索引，存储恢复后自动回来，不静默抹掉。
        if (!await File('${dir.path}/${meta.fileName}').exists()) {
          missing++;
          preserved.add(rawEntry);
          continue;
        }
        list.add(meta);
      }
      _preservedRaw = preserved;
      sources.value = list;
      final issues = [
        if (missing > 0) '有 $missing 个插件文件丢失，已隐藏，重新导入可恢复',
        if (invalid > 0) '有 $invalid 条插件记录损坏，已跳过',
      ];
      loadIssue.value = issues.isEmpty ? null : '${issues.join('；')}。';
    } catch (e) {
      AppLog.error('plugin store load failed', e);
      try {
        await _backupCorruptIndex(await _dir());
      } catch (_) {}
      sources.value = const [];
      _preservedRaw = [];
      loadIssue.value = '插件索引读取失败，现有插件未加载。重新导入插件即可恢复。';
    }
  }

  static bool _isValidId(String id) =>
      id.isNotEmpty &&
      id.length <= 128 &&
      RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(id);

  static bool _isSafeFileName(String name) =>
      name.isNotEmpty &&
      name.length <= 255 &&
      name.endsWith('.js') &&
      !name.startsWith('.') &&
      !name.contains('/') &&
      !name.contains('\\') &&
      !name.contains('..') &&
      RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(name);

  static String _randomSuffix() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 8; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  /// 索引损坏时先留一份副本再允许后续覆盖，
  /// 不把唯一记录直接抹掉。
  Future<void> _backupCorruptIndex(Directory dir) async {
    final index = File('${dir.path}/index.json');
    if (!await index.exists()) return;
    final backup = File('${dir.path}/index.json.corrupt-${_randomSuffix()}');
    if (!await backup.exists()) await index.copy(backup.path);
  }

  /// 原子写索引：先写同目录临时文件 flush，再
  /// rename 覆盖，写一半断电不留半截索引。
  /// 失败记 [saveIssue] 并返回 false，调用方回滚
  /// 内存状态。暂缺保留条目一并写回不抹。
  Future<bool> _saveIndex() async {
    File? tmp;
    try {
      final dir = await _dir();
      tmp = File('${dir.path}/index.json.tmp-${_randomSuffix()}');
      await tmp.writeAsString(
        jsonEncode({
          'version': 1,
          'sources': [
            for (final s in sources.value) s.toJson(),
            ..._preservedRaw,
          ],
        }),
        flush: true,
      );
      await tmp.rename('${dir.path}/index.json');
      saveIssue.value = null;
      return true;
    } catch (e) {
      AppLog.error('plugin store save failed', e);
      saveIssue.value = '插件索引保存失败，刚才的变更已撤销，请检查存储空间后重试。';
      try {
        await tmp?.delete();
      } catch (_) {}
      return false;
    }
  }

  /// 变更 sources 并落盘；落盘失败回滚到变更前。
  Future<bool> _commit(List<OnlineSourceMeta> next) async {
    final prev = sources.value;
    sources.value = next;
    if (await _saveIndex()) return true;
    sources.value = prev;
    return false;
  }

  /// 保存新导入的插件（探针已通过）：写 .js + 进索引。
  /// 同类型同 platform 已有旧的视为更新替换，不堆
  /// 重复；替换默认不继承旧启用状态与用户变量值
  /// （同名冒充导入不能静默接管旧凭证与启用），
  /// 调用方经用户确认后传 [inheritFromReplaced]
  /// 才继承。id/文件名与现存冲突时重新生成，
  /// 不覆盖别人的文件；半成品文件失败即清理。
  Future<({OnlineSourceMeta saved, OnlineSourceMeta? replaced})> save(
    OnlineSourceMeta meta,
    String code, {
    bool inheritFromReplaced = false,
  }) => _serialized(
    () => _save(meta, code, inheritFromReplaced: inheritFromReplaced),
  );

  Future<({OnlineSourceMeta saved, OnlineSourceMeta? replaced})> _save(
    OnlineSourceMeta meta,
    String code, {
    required bool inheritFromReplaced,
  }) async {
    if (!_isValidId(meta.id) ||
        meta.platform.isEmpty ||
        !_isSafeFileName(meta.fileName)) {
      throw const OnlineException('插件记录不正确，已拒绝保存');
    }
    if (code.length > 8 * 1024 * 1024) {
      throw const OnlineException('插件文件过大，已拒绝保存');
    }
    final dir = await _dir();
    bool sameSource(OnlineSourceMeta s) =>
        s.kind == meta.kind && s.platform == meta.platform;
    OnlineSourceMeta? existing;
    for (final s in sources.value) {
      if (sameSource(s)) existing = s;
    }
    var saved = meta;
    // id 或文件名撞上别的条目：换新 id/文件名，
    // 绝不覆盖现存插件文件。
    final idTaken = sources.value.any(
      (s) => s.id == saved.id && !sameSource(s),
    );
    final fileTaken =
        sources.value.any(
          (s) => s.fileName == saved.fileName && s.id != existing?.id,
        ) ||
        (existing == null &&
            await File('${dir.path}/${saved.fileName}').exists() &&
            !sources.value.any((s) => s.fileName == saved.fileName));
    if (idTaken || fileTaken) {
      final newId = 'src_${_randomSuffix()}';
      saved = saved.copyWith(id: newId, fileName: '$newId.js');
    }
    if (existing != null) {
      saved = inheritFromReplaced
          ? saved.copyWith(
              enabled: existing.enabled,
              userVariableValues: existing.userVariableValues,
            )
          : saved.copyWith(enabled: false, userVariableValues: const {});
    }
    // 先写临时文件再 rename 到最终名，写一半失败
    // 不留半成品；最终名与旧文件同名时 rename
    // 原子覆盖，索引失败则旧内容已换——所以同名
    // 时先把旧文件挪作备份，失败还原。
    final tmpFile = File(
      '${dir.path}/${saved.fileName}.tmp-${_randomSuffix()}',
    );
    final finalFile = File('${dir.path}/${saved.fileName}');
    File? backupFile;
    try {
      await tmpFile.writeAsString(code, flush: true);
      if (await finalFile.exists()) {
        backupFile = File('${finalFile.path}.bak-${_randomSuffix()}');
        await finalFile.rename(backupFile.path);
      }
      await tmpFile.rename(finalFile.path);
    } catch (e) {
      try {
        await tmpFile.delete();
      } catch (_) {}
      if (backupFile != null && !await finalFile.exists()) {
        try {
          await backupFile.rename(finalFile.path);
        } catch (_) {}
      }
      throw const OnlineException('插件保存失败：文件写不进去，请检查存储空间后重试');
    }
    // 保留条目里同名/同 id 的被这次导入取代，清掉。
    final preservedBefore = _preservedRaw;
    _preservedRaw = [
      for (final raw in _preservedRaw)
        if (!(raw['id'] == saved.id ||
            (raw['platform'] == saved.platform &&
                (raw['kind'] ?? 'musicfree') == saved.kind.name)))
          raw,
    ];
    final ok = await _commit(
      existing == null
          ? [...sources.value, saved]
          : [
              for (final s in sources.value)
                if (sameSource(s)) saved else s,
            ],
    );
    if (!ok) {
      _preservedRaw = preservedBefore;
      // 索引没写进去：新文件清掉、旧文件还原，
      // 不留半成品，旧插件原样保留。
      try {
        await finalFile.delete();
      } catch (_) {}
      if (backupFile != null) {
        try {
          await backupFile.rename(finalFile.path);
        } catch (_) {}
      }
      throw const OnlineException('插件保存失败：索引写不进去，请检查存储空间后重试');
    }
    if (backupFile != null) {
      try {
        await backupFile.delete();
      } catch (_) {}
    }
    if (existing != null && existing.fileName != saved.fileName) {
      try {
        await File('${dir.path}/${existing.fileName}').delete();
      } catch (_) {}
    }
    return (saved: saved, replaced: existing);
  }

  Future<String?> readCode(String id) async {
    final meta = byId(id);
    if (meta == null || !_isSafeFileName(meta.fileName)) return null;
    try {
      final dir = await _dir();
      return await File('${dir.path}/${meta.fileName}').readAsString();
    } catch (e) {
      AppLog.error('plugin read failed', e);
      return null;
    }
  }

  /// 返回是否落盘成功：失败已回滚，界面据此提示，
  /// 不再静默装作改好了。id 不存在同样算失败。
  Future<bool> setEnabled(String id, bool enabled) => _serialized(() async {
    if (byId(id) == null) return false;
    return _commit([
      for (final s in sources.value)
        if (s.id == id) s.copyWith(enabled: enabled) else s,
    ]);
  });

  /// 拖动调整手动顺序：把 [oldIndex] 移到 [newIndex]
  /// （ReorderableListView.onReorderItem 口径，newIndex
  /// 已是移动后最终索引）。顺序即手动优先级，落盘保持
  /// 不变，退出应用不丢失；调完即时生效。
  Future<bool> reorder(int oldIndex, int newIndex) =>
      _serialized(() => _reorder(oldIndex, newIndex));

  Future<bool> _reorder(int oldIndex, int newIndex) async {
    final list = [...sources.value];
    if (oldIndex < 0 || oldIndex >= list.length) return false;
    final target = newIndex.clamp(0, list.length - 1);
    if (target == oldIndex) return true;
    list.insert(target, list.removeAt(oldIndex));
    return _commit(list);
  }

  Future<bool> setUserVariableValues(String id, Map<String, String> values) =>
      _serialized(() async {
        if (byId(id) == null) return false;
        final capped = {
          for (final e in values.entries.take(32))
            if (e.key.length <= 128 && e.value.length <= 4096) e.key: e.value,
        };
        return _commit([
          for (final s in sources.value)
            if (s.id == id) s.copyWith(userVariableValues: capped) else s,
        ]);
      });

  /// 删除音源：索引与 .js 一并清掉。队列/歌单里已有的
  /// 在线歌保留快照，播放时因音源不存在解析失败跳过不崩。
  Future<bool> delete(String id) => _serialized(() => _delete(id));

  Future<bool> _delete(String id) async {
    final meta = byId(id);
    final hadPreserved = _preservedRaw.any((raw) => raw['id'] == id);
    if (meta == null && !hadPreserved) return false;
    final preservedBefore = _preservedRaw;
    _preservedRaw = [
      for (final raw in _preservedRaw)
        if (raw['id'] != id) raw,
    ];
    final ok = await _commit(sources.value.where((s) => s.id != id).toList());
    if (!ok) {
      _preservedRaw = preservedBefore;
      return false; // 索引没写进去就不删文件，状态已回滚。
    }
    if (meta != null && _isSafeFileName(meta.fileName)) {
      try {
        final dir = await _dir();
        await File('${dir.path}/${meta.fileName}').delete();
      } catch (e) {
        // 索引已删、插件已不可见，残留文件只是孤儿，
        // 记日志即可，不把已完成的删除报成失败。
        AppLog.warn('plugin file delete failed', e);
      }
    }
    return true;
  }

  @visibleForTesting
  void resetForTest() {
    _preservedRaw = [];
    sources.value = const [];
    loadIssue.value = null;
    saveIssue.value = null;
  }
}
