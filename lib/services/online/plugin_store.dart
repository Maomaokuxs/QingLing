import 'dart:convert';
import 'dart:io';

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
  Future<void> load() async {
    try {
      final dir = await _dir();
      final index = File('${dir.path}/index.json');
      if (!await index.exists()) {
        sources.value = const [];
        loadIssue.value = null;
        return;
      }
      final decoded = jsonDecode(await index.readAsString());
      if (decoded is! Map || decoded['sources'] is! List) {
        sources.value = const [];
        loadIssue.value = '插件索引已损坏，现有插件未加载。重新导入插件即可恢复。';
        AppLog.warn('plugin store index malformed');
        return;
      }
      final list = <OnlineSourceMeta>[];
      var missing = 0;
      var invalid = 0;
      for (final e in decoded['sources'] as List) {
        if (e is! Map) {
          invalid++;
          continue;
        }
        final meta = OnlineSourceMeta.fromJson(Map<String, dynamic>.from(e));
        if (meta.id.isEmpty || meta.platform.isEmpty) {
          invalid++;
          continue;
        }
        // 插件文件丢了的条目不展示，免得点进去才报错；
        // 但计数提示，不静默消失。
        if (!await File('${dir.path}/${meta.fileName}').exists()) {
          missing++;
          continue;
        }
        list.add(meta);
      }
      sources.value = list;
      final issues = [
        if (missing > 0) '有 $missing 个插件文件丢失，已隐藏，重新导入可恢复',
        if (invalid > 0) '有 $invalid 条插件记录损坏，已跳过',
      ];
      loadIssue.value = issues.isEmpty ? null : '${issues.join('；')}。';
    } catch (e) {
      AppLog.warn('plugin store load failed', e);
      sources.value = const [];
      loadIssue.value = '插件索引读取失败，现有插件未加载。重新导入插件即可恢复。';
    }
  }

  /// 写索引；失败记 [saveIssue] 并返回 false，调用方
  /// 回滚内存状态，不让界面显示已保存、重启却丢了。
  Future<bool> _saveIndex() async {
    try {
      final dir = await _dir();
      await File('${dir.path}/index.json').writeAsString(
        jsonEncode({
          'version': 1,
          'sources': [for (final s in sources.value) s.toJson()],
        }),
        flush: true,
      );
      saveIssue.value = null;
      return true;
    } catch (e) {
      AppLog.warn('plugin store save failed', e);
      saveIssue.value = '插件索引保存失败，刚才的变更已撤销，请检查存储空间后重试。';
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
  /// 同类型同 platform 已有旧的视为更新替换（保留启用状态与
  /// 用户变量值），不堆重复音源；落雪源与 MusicFree 同名
  /// 互不影响（按 kind + platform 区分）。
  Future<({OnlineSourceMeta saved, OnlineSourceMeta? replaced})> save(
    OnlineSourceMeta meta,
    String code,
  ) async {
    final dir = await _dir();
    await File('${dir.path}/${meta.fileName}').writeAsString(code, flush: true);
    bool sameSource(OnlineSourceMeta s) =>
        s.kind == meta.kind && s.platform == meta.platform;
    OnlineSourceMeta? existing;
    for (final s in sources.value) {
      if (sameSource(s) && s.id != meta.id) existing = s;
    }
    var saved = meta;
    if (existing != null) {
      saved = meta.copyWith(
        enabled: existing.enabled,
        userVariableValues: existing.userVariableValues,
      );
    }
    // 更新替换保留原优先级位置，新导入追加末尾。
    final ok = await _commit(
      existing == null
          ? [...sources.value, saved]
          : [
              for (final s in sources.value)
                if (sameSource(s)) saved else s,
            ],
    );
    if (!ok) {
      // 索引没写进去：新文件也清掉，不留半成品，
      // 旧插件原样保留，导入方拿到明确失败原因。
      try {
        await File('${dir.path}/${meta.fileName}').delete();
      } catch (_) {}
      throw const OnlineException('插件保存失败：索引写不进去，请检查存储空间后重试');
    }
    if (existing != null) {
      // 索引落盘成功后再清旧文件，索引里只留新的一份。
      try {
        await File('${dir.path}/${existing.fileName}').delete();
      } catch (_) {}
    }
    return (saved: saved, replaced: existing);
  }

  Future<String?> readCode(String id) async {
    final meta = byId(id);
    if (meta == null) return null;
    try {
      final dir = await _dir();
      return await File('${dir.path}/${meta.fileName}').readAsString();
    } catch (e) {
      AppLog.warn('plugin read failed', e);
      return null;
    }
  }

  Future<void> setEnabled(String id, bool enabled) async {
    await _commit([
      for (final s in sources.value)
        if (s.id == id) s.copyWith(enabled: enabled) else s,
    ]);
  }

  /// 拖动调整手动顺序：把 [oldIndex] 移到 [newIndex]
  /// （ReorderableListView.onReorderItem 口径，newIndex
  /// 已是移动后最终索引）。顺序即手动优先级，落盘保持
  /// 不变，退出应用不丢失；调完即时生效。
  Future<void> reorder(int oldIndex, int newIndex) async {
    final list = [...sources.value];
    if (oldIndex < 0 || oldIndex >= list.length) return;
    final target = newIndex.clamp(0, list.length - 1);
    if (target == oldIndex) return;
    list.insert(target, list.removeAt(oldIndex));
    await _commit(list);
  }

  Future<void> setUserVariableValues(
    String id,
    Map<String, String> values,
  ) async {
    await _commit([
      for (final s in sources.value)
        if (s.id == id) s.copyWith(userVariableValues: values) else s,
    ]);
  }

  /// 删除音源：索引与 .js 一并清掉。队列/歌单里已有的
  /// 在线歌保留快照，播放时因音源不存在解析失败跳过不崩。
  Future<void> delete(String id) async {
    final meta = byId(id);
    final ok = await _commit(sources.value.where((s) => s.id != id).toList());
    if (!ok) return; // 索引没写进去就不删文件，状态已回滚。
    if (meta != null) {
      try {
        final dir = await _dir();
        await File('${dir.path}/${meta.fileName}').delete();
      } catch (_) {}
    }
  }

  @visibleForTesting
  void resetForTest() {
    sources.value = const [];
    loadIssue.value = null;
    saveIssue.value = null;
  }
}
