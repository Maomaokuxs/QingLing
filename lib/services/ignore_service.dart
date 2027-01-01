import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'app_log.dart';

/// 忽略分组：用户标记"这组不是重复"，持久化后以后扫描直接跳过。
/// key 取 DuplicateGroup.key（归一化标题/指纹等），跨扫描稳定。
/// label 只用于设置页逐条辨认，不参与分组判定；旧记录没有 label 时
/// 从 key 中解析标题/歌手，解析不出再显示键摘要。
class IgnoreService {
  static const _prefsKey = 'ignored_groups';
  static const _labelsPrefsKey = 'ignored_group_labels';
  static const _maxEntries = 5000;

  static final ValueNotifier<Set<String>> ignored = ValueNotifier({});
  static final ValueNotifier<Map<String, String>> labels = ValueNotifier({});
  static bool _loadFailed = false;

  /// 加载是否失败（备份严格读据此拒绝不完整备份，#5）。
  static bool get loadFailed => _loadFailed;

  static Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      ignored.value = (prefs.getStringList(_prefsKey) ?? []).toSet();
      labels.value = _decodeLabels(prefs.getString(_labelsPrefsKey));
      _loadFailed = false;
    } catch (e) { _loadFailed = true; AppLog.error('ignore_service load failed, save blocked', e); }
  }

  static Map<String, String> _decodeLabels(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return {
        for (final e in decoded.entries)
          if (e.key is String && e.value is String && e.value.trim().isNotEmpty)
            e.key as String: (e.value as String).trim(),
      };
    } catch (e) { AppLog.warn('ignore_service error', e);
      return {};
    }
  }

  static Future<bool> _save() async {
    if (_loadFailed) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      var list = ignored.value.toList();
      if (list.length > _maxEntries) {
        list = list.sublist(list.length - _maxEntries);
        ignored.value = list.toSet();
      }
      final kept = list.toSet();
      labels.value = {
        for (final e in labels.value.entries)
          if (kept.contains(e.key)) e.key: e.value,
      };
      if (!await prefs.setStringList(_prefsKey, list)) return false;
      if (!await prefs.setString(_labelsPrefsKey, jsonEncode(labels.value))) return false;
      return true;
    } catch (e) { AppLog.error('ignore_service save failed', e); return false; }
  }

  static bool isIgnored(String key) => ignored.value.contains(key);

  static Future<bool> ignore(String key, {String? label}) async {
    final cleanLabel = label?.trim();
    if (ignored.value.contains(key) &&
        (cleanLabel == null ||
            cleanLabel.isEmpty ||
            labels.value[key] == cleanLabel)) {
      return true;
    }
    final prevI = ignored.value; final prevL = labels.value;
    ignored.value = {...ignored.value, key};
    if (cleanLabel != null && cleanLabel.isNotEmpty) {
      labels.value = {...labels.value, key: cleanLabel};
    }
    if (!await _save()) { ignored.value = prevI; labels.value = prevL; return false; }
    return true;
  }

  static Future<void> unignore(String key) async {
    if (!ignored.value.contains(key)) return;
    final prevI = ignored.value; final prevL = labels.value;
    ignored.value = {...ignored.value}..remove(key);
    labels.value = {...labels.value}..remove(key);
    if (!await _save()) { ignored.value = prevI; labels.value = prevL; }
  }

  /// 备份恢复：整表覆盖忽略分组。旧备份没有 label 时传空表，
  /// 界面会从 key 解析显示名。
  static Future<void> replaceAll(
    Set<String> next, {
    Map<String, String> nextLabels = const {},
  }) async {
    final prevI = ignored.value;
    final prevL = labels.value;
    ignored.value = next;
    labels.value = {
      for (final e in nextLabels.entries)
        if (next.contains(e.key) && e.value.trim().isNotEmpty)
          e.key: e.value.trim(),
    };
    // 写失败回滚内存并抛错（#5）：备份导入/回滚据此如实判定，
    // 不把没落盘的整表覆盖报成成功。
    if (!await _save()) {
      ignored.value = prevI;
      labels.value = prevL;
      throw StateError('ignore save failed');
    }
  }

  static Future<void> clear() async {
    final prevI = ignored.value;
    final prevL = labels.value;
    ignored.value = {};
    labels.value = {};
    if (!await _save()) {
      ignored.value = prevI;
      labels.value = prevL;
      throw StateError('ignore save failed');
    }
  }

  /// 设置页逐条显示名。优先用忽略时保存的组名；旧记录从 key 解析。
  static String labelFor(String key) {
    final saved = labels.value[key]?.trim();
    if (saved != null && saved.isNotEmpty) return saved;
    return readableKey(key);
  }

  /// 把分组 key 转成可读摘要。
  ///
  /// 常见格式：
  /// - `标题::歌手::时长桶`
  /// - `dur::标题::歌手::时长桶`
  /// - `fuzzy::标题::歌手`
  /// - `hash::文件哈希`
  /// - 上述格式再带 `::metaN` / `::verN` 不同版本后缀
  static String readableKey(String key) {
    var value = key.trim();
    if (value.isEmpty) return '未命名分组';

    var suffix = '';
    final versionMatch = RegExp(r'::(meta|ver)\d+$').firstMatch(value);
    if (versionMatch != null) {
      suffix = '（不同版本）';
      value = value.substring(0, versionMatch.start);
    }

    if (value.startsWith('hash::')) {
      final hash = value.substring('hash::'.length).trim();
      final shortHash = hash.length > 8 ? hash.substring(0, 8) : hash;
      return shortHash.isEmpty
          ? '文件内容一致的分组$suffix'
          : '文件内容一致的分组（$shortHash…）$suffix';
    }

    for (final prefix in ['dur::', 'fuzzy::']) {
      if (value.startsWith(prefix)) {
        value = value.substring(prefix.length);
        break;
      }
    }

    final parts = value
        .split('::')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (parts.isEmpty) return '未命名分组$suffix';

    // 最后一截纯数字是时长桶，不是歌手。
    if (parts.length > 1 && int.tryParse(parts.last) != null) {
      parts.removeLast();
    }
    if (parts.isEmpty) return '未命名分组$suffix';
    if (parts.length == 1) return '${parts.first}$suffix';

    // key 内顺序是标题::歌手，界面按歌曲列表习惯显示歌手 - 标题。
    return '${parts[1]} - ${parts[0]}$suffix';
  }
}
