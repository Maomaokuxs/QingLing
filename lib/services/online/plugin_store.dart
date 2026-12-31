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

  /// 启动加载索引；索引坏了按无音源处理，不阻塞启动，
  /// 插件文件还在目录里但不自动认领（避免认错半成品）。
  Future<void> load() async {
    try {
      final dir = await _dir();
      final index = File('${dir.path}/index.json');
      if (!await index.exists()) {
        sources.value = const [];
        return;
      }
      final decoded = jsonDecode(await index.readAsString());
      final list = <OnlineSourceMeta>[];
      if (decoded is Map && decoded['sources'] is List) {
        for (final e in decoded['sources'] as List) {
          if (e is! Map) continue;
          final meta = OnlineSourceMeta.fromJson(Map<String, dynamic>.from(e));
          if (meta.id.isEmpty || meta.platform.isEmpty) continue;
          // 插件文件丢了的条目不展示，免得点进去才报错。
          if (!await File('${dir.path}/${meta.fileName}').exists()) continue;
          list.add(meta);
        }
      }
      sources.value = list;
    } catch (e) {
      AppLog.warn('plugin store load failed', e);
      sources.value = const [];
    }
  }

  Future<void> _saveIndex() async {
    try {
      final dir = await _dir();
      await File('${dir.path}/index.json').writeAsString(
        jsonEncode({
          'version': 1,
          'sources': [for (final s in sources.value) s.toJson()],
        }),
        flush: true,
      );
    } catch (e) {
      AppLog.warn('plugin store save failed', e);
    }
  }

  /// 保存新导入的插件（探针已通过）：写 .js + 进索引。
  /// 同类型同 platform 已有旧的视为更新替换（保留启用状态与
  /// 用户变量值），不堆重复音源；落雪源与 MusicFree 同名
  /// 互不影响（按 kind + platform 区分）。
  Future<OnlineSourceMeta> save(OnlineSourceMeta meta, String code) async {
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
      // 旧文件清掉，索引里只留新的一份。
      try {
        await File('${dir.path}/${existing.fileName}').delete();
      } catch (_) {}
    }
    // 更新替换保留原优先级位置，新导入追加末尾。
    sources.value = existing == null
        ? [...sources.value, saved]
        : [
            for (final s in sources.value)
              if (sameSource(s)) saved else s,
          ];
    await _saveIndex();
    return saved;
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
    sources.value = [
      for (final s in sources.value)
        if (s.id == id) s.copyWith(enabled: enabled) else s,
    ];
    await _saveIndex();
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
    sources.value = list;
    await _saveIndex();
  }

  Future<void> setUserVariableValues(
    String id,
    Map<String, String> values,
  ) async {
    sources.value = [
      for (final s in sources.value)
        if (s.id == id) s.copyWith(userVariableValues: values) else s,
    ];
    await _saveIndex();
  }

  /// 删除音源：索引与 .js 一并清掉。队列/歌单里已有的
  /// 在线歌保留快照，播放时因音源不存在解析失败跳过不崩。
  Future<void> delete(String id) async {
    final meta = byId(id);
    sources.value = sources.value.where((s) => s.id != id).toList();
    await _saveIndex();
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
  }
}
