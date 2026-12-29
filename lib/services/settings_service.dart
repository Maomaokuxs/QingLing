import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 设置服务：22 个设置项的唯一持有者。
///
/// 界面、扫描服务、备份都从这里读写，不再各自 import main.dart
/// 拿全局变量。每个设置是一个 [ValueNotifier]，改动自动落盘
/// （监听在 [load] 时挂一次）；启动与备份恢复后调 [load]/[reload]
/// 从 SharedPreferences 读回内存。
class SettingsService {
  /// 全局主题模式：system 自动跟随系统，light/dark 手动切换
  static final ValueNotifier<ThemeMode> themeModeNotifier = ValueNotifier(
    ThemeMode.system,
  );

  /// 高亮色（外观色点）：全界面单一高亮色，落盘为 #RRGGBB。
  static final ValueNotifier<Color> accentColorNotifier = ValueNotifier(
    const Color(0xFF1687FF),
  );

  /// 字体：'MiSans' 或 'system'（跟随系统字体）。
  static final ValueNotifier<String> fontFamilyNotifier = ValueNotifier(
    'MiSans',
  );

  /// 仪表盘样式：'geometry' 默认几何、'night' 深蓝夜空、'vinyl' 黑胶唱片。
  static final ValueNotifier<String> dashboardStyleNotifier = ValueNotifier(
    'geometry',
  );

  /// 预测性返回：默认关（普通返回动画流畅不跟手）；
  /// 开时启用 Android 预测性返回手势动画。
  static final ValueNotifier<bool> predictiveBackNotifier = ValueNotifier(
    false,
  );

  /// 封面加歌词（歌词样式二）：默认开。只控制点封面是否显示
  /// 中封面+歌词卡；关掉点封面直接进全屏歌词，横滑不受影响。
  static final ValueNotifier<bool> coverLyricsNotifier = ValueNotifier(true);

  /// 封面光效：'mirror' 镜面单束（默认）、'soft' 柔和多光。
  static final ValueNotifier<String> coverLightNotifier = ValueNotifier(
    'mirror',
  );

  /// 流光背景：默认关闭。开时播放页背景从封面取色流动，
  /// 关时播放页使用纯色背景。
  static final ValueNotifier<bool> fluidBackgroundNotifier = ValueNotifier(
    false,
  );

  /// 响度标准化：默认关闭。开时按每首歌的响度自动调音量，
  /// 安静的歌抬、响的歌压，切歌听感更齐。
  static final ValueNotifier<bool> loudnessNormalizationNotifier =
      ValueNotifier(false);

  /// 不被打断：默认关闭。开时不请求音频焦点、忽略其他应用的
  /// 焦点抢占，来电/视频/导航播报时音乐不暂停、不压低（与对方
  /// 声音叠加）；关时按系统惯例被打断暂停、对方结束自动续播。
  static final ValueNotifier<bool> uninterruptedNotifier = ValueNotifier(
    false,
  );

  /// 声纹开关（设置页可自由开启）
  static final ValueNotifier<bool> fingerprintEnabledNotifier = ValueNotifier(
    true,
  );

  /// 跨语言版本匹配开关：默认开启，防同名不同版本/语言被当重复误删；
  /// chroma 计算重、扫描变慢，介意速度可手动关。用户显式关过则保持关。
  static final ValueNotifier<bool> crossLingualEnabledNotifier = ValueNotifier(
    true,
  );

  /// 扫描范围：true=扫描全部目录（默认）；false=仅扫描 scanDirs 中的目录（前缀匹配）。
  /// 清单语义：勾上就是扫，不勾就是不扫。
  static final ValueNotifier<bool> scanAllDirsNotifier = ValueNotifier(true);
  static final ValueNotifier<List<String>> scanDirsNotifier = ValueNotifier([]);

  /// 扫描短音频开关：默认关闭（短于 30 秒的不扫）；打开后也扫描 30 秒以下的
  /// 短音频（游戏 BGM、片段等），扫描总数会变多。
  static final ValueNotifier<bool> includeShortSongsNotifier = ValueNotifier(
    false,
  );

  /// 假无损检测开关：默认关闭。打开后扫描时对组内无损文件做频谱分析，
  /// 截止明显低于奈奎斯特的判疑似假无损、有效音质分降级；扫描变慢
  /// （组内无损文件每首多解码 3 段，首扫约 +26s，后续走缓存）。
  static final ValueNotifier<bool> spectralEnabledNotifier = ValueNotifier(
    false,
  );

  /// 每组保留的音质最佳版本数（1~3）
  static final ValueNotifier<int> keepBestNotifier = ValueNotifier(1);

  /// 保留规则：quality=音质优先，lossless=优先无损，dir=优先指定目录
  static final ValueNotifier<String> keepRuleNotifier = ValueNotifier(
    'quality',
  );

  /// 优先保留的目录（keepRule=dir 时生效）
  static final ValueNotifier<String> keepDirNotifier = ValueNotifier('');

  /// 自动扫描：启动时若距离上次扫描超过 N 天则自动扫描
  static final ValueNotifier<bool> autoScanNotifier = ValueNotifier(false);
  static final ValueNotifier<int> autoScanDaysNotifier = ValueNotifier(7);

  /// 回收站自动清理：超过 N 天的记录自动删除，0=永不
  static final ValueNotifier<int> trashRetentionDaysNotifier = ValueNotifier(
    30,
  );

  /// 启动时检查更新：默认开启。有新版时启动后弹更新提示；关闭则不检查、不提示。
  static final ValueNotifier<bool> updateCheckOnStartupNotifier = ValueNotifier(
    true,
  );

  static bool _listenersAttached = false;

  /// 备份用的设置键表（与落盘 key 一一对应）。
  static const boolKeys = [
    'fingerprint_enabled',
    'crosslingual_enabled',
    'include_short_songs',
    'spectral_enabled',
    'scan_all_dirs',
    'auto_scan',
    'update_check_on_startup',
    'predictive_back',
    'cover_lyrics',
    'fluid_background',
    'loudness_normalization',
    'uninterrupted_playback',
  ];
  static const intKeys = [
    'keep_best',
    'auto_scan_days',
    'trash_retention_days',
  ];
  static const stringKeys = [
    'theme_mode',
    'keep_rule',
    'keep_dir',
    'accent_color',
    'font_family',
    'dashboard_style',
    'cover_light',
  ];
  static const stringListKeys = ['scan_dirs'];

  /// 全部设置键的默认值，与各 notifier 初值一致。
  /// 设置只在用户改动时才落盘，备份导出必须把默认值也写出，
  /// 否则恢复时无值可覆盖、开关变不回去。
  static const defaultSettings = <String, dynamic>{
    'fingerprint_enabled': true,
    'crosslingual_enabled': true,
    'include_short_songs': false,
    'spectral_enabled': false,
    'scan_all_dirs': true,
    'auto_scan': false,
    'update_check_on_startup': true,
    'predictive_back': false,
    'cover_lyrics': true,
    'fluid_background': false,
    'loudness_normalization': false,
    'uninterrupted_playback': false,
    'keep_best': 1,
    'auto_scan_days': 7,
    'trash_retention_days': 30,
    'theme_mode': 'system',
    'accent_color': '#1687FF',
    'font_family': 'MiSans',
    'dashboard_style': 'geometry',
    'cover_light': 'mirror',
    'keep_rule': 'quality',
    'keep_dir': '',
    'scan_dirs': <String>[],
  };

  /// 备份导出：读落盘值，缺失的键补默认值，23 键全写出。
  static Future<Map<String, dynamic>> exportSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final settings = <String, dynamic>{};
    for (final k in boolKeys) {
      settings[k] = prefs.getBool(k) ?? defaultSettings[k];
    }
    for (final k in intKeys) {
      settings[k] = prefs.getInt(k) ?? defaultSettings[k];
    }
    for (final k in stringKeys) {
      settings[k] = prefs.getString(k) ?? defaultSettings[k];
    }
    for (final k in stringListKeys) {
      settings[k] = prefs.getStringList(k) ?? defaultSettings[k];
    }
    return settings;
  }

  /// 备份校验：已存在的键类型必须对，缺失的键导入时按默认值补。
  static bool validateSettings(Map<dynamic, dynamic> settings) {
    for (final k in boolKeys) {
      if (settings.containsKey(k) && settings[k] is! bool) return false;
    }
    for (final k in intKeys) {
      if (settings.containsKey(k) && settings[k] is! int) return false;
    }
    for (final k in stringKeys) {
      if (settings.containsKey(k) && settings[k] is! String) return false;
    }
    for (final k in stringListKeys) {
      final val = settings[k];
      if (settings.containsKey(k) &&
          (val is! List || val.any((e) => e is! String))) {
        return false;
      }
    }
    return true;
  }

  /// 备份导入：全覆盖写回落盘，缺失/类型不对的键按默认值，
  /// 返回实际写入的键数。写完后调用方调 [reload] 使内存值生效。
  static Future<int> applySettings(Map<String, dynamic> settings) async {
    final prefs = await SharedPreferences.getInstance();
    var applied = 0;
    // 全覆盖恢复：备份里缺失的键按默认值写回，
    // 旧版导出的空 settings 导入后也能把开关恢复为默认。
    for (final k in boolKeys) {
      final v = settings[k] is bool
          ? settings[k] as bool
          : defaultSettings[k] as bool;
      await prefs.setBool(k, v);
      applied++;
    }
    for (final k in intKeys) {
      final v = settings[k] is int
          ? settings[k] as int
          : defaultSettings[k] as int;
      await prefs.setInt(k, v);
      applied++;
    }
    for (final k in stringKeys) {
      final v = settings[k] is String
          ? settings[k] as String
          : defaultSettings[k] as String;
      await prefs.setString(k, v);
      applied++;
    }
    for (final k in stringListKeys) {
      final v = settings[k] is List
          ? (settings[k] as List).cast<String>()
          : (defaultSettings[k] as List).cast<String>();
      await prefs.setStringList(k, v);
      applied++;
    }
    return applied;
  }

  /// 备份恢复后重载设置状态，使导入的设置立即生效。
  static Future<void> reload() => load();

  /// 启动时从 SharedPreferences 读全部设置，并挂落盘监听（只挂一次）。
  static Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    fingerprintEnabledNotifier.value =
        prefs.getBool('fingerprint_enabled') ?? true;
    crossLingualEnabledNotifier.value =
        prefs.getBool('crosslingual_enabled') ?? true;
    includeShortSongsNotifier.value =
        prefs.getBool('include_short_songs') ?? false;
    spectralEnabledNotifier.value = prefs.getBool('spectral_enabled') ?? false;
    themeModeNotifier.value = switch (prefs.getString('theme_mode')) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    // 新 key 优先；没有则从老版本 key 迁移
    if (prefs.containsKey('scan_all_dirs')) {
      scanAllDirsNotifier.value = prefs.getBool('scan_all_dirs') ?? true;
      scanDirsNotifier.value = prefs.getStringList('scan_dirs') ?? [];
    } else if (prefs.containsKey('scan_scope_mode')) {
      // 三段式版本的迁移：exclude 无法表示，回退为全部（超集，最安全）
      final m = prefs.getString('scan_scope_mode');
      if (m == 'include') {
        scanAllDirsNotifier.value = false;
        scanDirsNotifier.value = prefs.getStringList('scan_scope_dirs') ?? [];
      } else {
        scanAllDirsNotifier.value = true;
      }
      await prefs.remove('scan_scope_mode');
      await prefs.remove('scan_scope_dirs');
    } else {
      final oldDirs = prefs.getStringList('scan_dirs') ?? [];
      if (oldDirs.isNotEmpty) {
        scanAllDirsNotifier.value = false;
        scanDirsNotifier.value = oldDirs;
      } else {
        scanAllDirsNotifier.value = true;
        scanDirsNotifier.value = [];
      }
      await prefs.remove('scan_dirs');
      await prefs.remove('excluded_dirs');
    }
    final kb = prefs.getInt('keep_best');
    keepBestNotifier.value = (kb != null && kb >= 1 && kb <= 3) ? kb : 1;
    final kr = prefs.getString('keep_rule');
    keepRuleNotifier.value = (kr == 'lossless' || kr == 'dir')
        ? kr!
        : 'quality';
    keepDirNotifier.value = prefs.getString('keep_dir') ?? '';
    autoScanNotifier.value = prefs.getBool('auto_scan') ?? false;
    final asd = prefs.getInt('auto_scan_days');
    autoScanDaysNotifier.value =
        (asd == 1 || asd == 3 || asd == 7 || asd == 14 || asd == 30 || asd == 60 || asd == 90)
        ? asd!
        : 7;
    final tr = prefs.getInt('trash_retention_days');
    trashRetentionDaysNotifier.value = (tr != null && tr >= 0) ? tr : 30;
    updateCheckOnStartupNotifier.value =
        prefs.getBool('update_check_on_startup') ?? true;
    accentColorNotifier.value =
        parseAccentColor(prefs.getString('accent_color')) ??
        const Color(0xFF1687FF);
    fontFamilyNotifier.value = prefs.getString('font_family') == 'system'
        ? 'system'
        : 'MiSans';
    final ds = prefs.getString('dashboard_style');
    dashboardStyleNotifier.value = (ds == 'night' || ds == 'vinyl')
        ? ds!
        : 'geometry';
    predictiveBackNotifier.value = prefs.getBool('predictive_back') ?? false;
    coverLyricsNotifier.value = prefs.getBool('cover_lyrics') ?? true;
    coverLightNotifier.value = prefs.getString('cover_light') == 'soft'
        ? 'soft'
        : 'mirror';
    fluidBackgroundNotifier.value = prefs.getBool('fluid_background') ?? false;
    loudnessNormalizationNotifier.value =
        prefs.getBool('loudness_normalization') ?? false;
    uninterruptedNotifier.value =
        prefs.getBool('uninterrupted_playback') ?? false;
    if (_listenersAttached) return;
    _listenersAttached = true;
    fingerprintEnabledNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) =>
            p.setBool('fingerprint_enabled', fingerprintEnabledNotifier.value),
      );
    });
    crossLingualEnabledNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setBool(
          'crosslingual_enabled',
          crossLingualEnabledNotifier.value,
        ),
      );
    });
    includeShortSongsNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) =>
            p.setBool('include_short_songs', includeShortSongsNotifier.value),
      );
    });
    spectralEnabledNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setBool('spectral_enabled', spectralEnabledNotifier.value),
      );
    });
    themeModeNotifier.addListener(() {
      final v = switch (themeModeNotifier.value) {
        ThemeMode.light => 'light',
        ThemeMode.dark => 'dark',
        ThemeMode.system => 'system',
      };
      SharedPreferences.getInstance().then((p) => p.setString('theme_mode', v));
    });
    scanAllDirsNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setBool('scan_all_dirs', scanAllDirsNotifier.value),
      );
    });
    scanDirsNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setStringList('scan_dirs', scanDirsNotifier.value),
      );
    });
    keepBestNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setInt('keep_best', keepBestNotifier.value),
      );
    });
    keepRuleNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setString('keep_rule', keepRuleNotifier.value),
      );
    });
    keepDirNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setString('keep_dir', keepDirNotifier.value),
      );
    });
    autoScanNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setBool('auto_scan', autoScanNotifier.value),
      );
    });
    autoScanDaysNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setInt('auto_scan_days', autoScanDaysNotifier.value),
      );
    });
    trashRetentionDaysNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) =>
            p.setInt('trash_retention_days', trashRetentionDaysNotifier.value),
      );
    });
    updateCheckOnStartupNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setBool(
          'update_check_on_startup',
          updateCheckOnStartupNotifier.value,
        ),
      );
    });
    accentColorNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setString(
          'accent_color',
          formatAccentColor(accentColorNotifier.value),
        ),
      );
    });
    fontFamilyNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setString('font_family', fontFamilyNotifier.value),
      );
    });
    dashboardStyleNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setString('dashboard_style', dashboardStyleNotifier.value),
      );
    });
    predictiveBackNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setBool('predictive_back', predictiveBackNotifier.value),
      );
    });
    coverLyricsNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setBool('cover_lyrics', coverLyricsNotifier.value),
      );
    });
    coverLightNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setString('cover_light', coverLightNotifier.value),
      );
    });
    fluidBackgroundNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setBool('fluid_background', fluidBackgroundNotifier.value),
      );
    });
    loudnessNormalizationNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setBool(
          'loudness_normalization',
          loudnessNormalizationNotifier.value,
        ),
      );
    });
    uninterruptedNotifier.addListener(() {
      SharedPreferences.getInstance().then(
        (p) => p.setBool('uninterrupted_playback', uninterruptedNotifier.value),
      );
    });
  }

  /// 高亮色落盘格式 #RRGGBB；解析失败返回 null（回退默认蓝）。
  static Color? parseAccentColor(String? v) {
    if (v == null) return null;
    final hex = v.replaceFirst('#', '');
    if (hex.length != 6) return null;
    final n = int.tryParse(hex, radix: 16);
    return n == null ? null : Color(0xFF000000 | n);
  }

  static String formatAccentColor(Color c) =>
      '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';
}
