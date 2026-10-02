import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'screens/home_screen.dart';
import 'services/ignore_service.dart';

/// 全局主题模式：system 自动跟随系统，light/dark 手动切换
final ValueNotifier<ThemeMode> themeModeNotifier = ValueNotifier(ThemeMode.system);
/// 声纹开关（设置页可自由开启）
final ValueNotifier<bool> fingerprintEnabledNotifier = ValueNotifier(true);
/// 扫描范围：true=扫描全部目录（默认）；false=仅扫描 scanDirs 中的目录（前缀匹配）。
/// 清单语义：勾上就是扫，不勾就是不扫。
final ValueNotifier<bool> scanAllDirsNotifier = ValueNotifier(true);
final ValueNotifier<List<String>> scanDirsNotifier = ValueNotifier([]);
/// 每组保留的音质最佳版本数（1~3）
final ValueNotifier<int> keepBestNotifier = ValueNotifier(1);

Future<void> _loadSettings() async {
  final prefs = await SharedPreferences.getInstance();
  final fp = prefs.getBool('fingerprint_enabled');
  if (fp != null) fingerprintEnabledNotifier.value = fp;
  final tm = prefs.getString('theme_mode');
  if (tm != null) {
    themeModeNotifier.value = switch (tm) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
  }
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
    }
    await prefs.remove('scan_dirs');
    await prefs.remove('excluded_dirs');
  }
  final kb = prefs.getInt('keep_best');
  if (kb != null && kb >= 1 && kb <= 3) keepBestNotifier.value = kb;
  fingerprintEnabledNotifier.addListener(() {
    SharedPreferences.getInstance().then((p) => p.setBool('fingerprint_enabled', fingerprintEnabledNotifier.value));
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
    SharedPreferences.getInstance().then((p) => p.setBool('scan_all_dirs', scanAllDirsNotifier.value));
  });
  scanDirsNotifier.addListener(() {
    SharedPreferences.getInstance().then((p) => p.setStringList('scan_dirs', scanDirsNotifier.value));
  });
  keepBestNotifier.addListener(() {
    SharedPreferences.getInstance().then((p) => p.setInt('keep_best', keepBestNotifier.value));
  });
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await _loadSettings();
  await IgnoreService.load();
  runApp(const SongDedupApp());
}

class SongDedupApp extends StatelessWidget {
  const SongDedupApp({super.key});

  @override
  Widget build(BuildContext context) {
    final lightScheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF6C4DFF),
      brightness: Brightness.light,
    );
    final darkScheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF6C4DFF),
      brightness: Brightness.dark,
    );

    ThemeData theme(ColorScheme scheme) => ThemeData(
          colorScheme: scheme,
          useMaterial3: true,
          scaffoldBackgroundColor: scheme.surface,
          appBarTheme: AppBarTheme(
            backgroundColor: scheme.surface,
            surfaceTintColor: Colors.transparent,
            elevation: 0,
            scrolledUnderElevation: 0,
          ),
          cardTheme: CardThemeData(
            elevation: 0,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          ),
          filledButtonTheme: FilledButtonThemeData(
            style: FilledButton.styleFrom(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
            ),
          ),
        );

    return ValueListenableBuilder<ThemeMode>(
      valueListenable: themeModeNotifier,
      builder: (context, mode, _) => MaterialApp(
        title: '清聆',
        debugShowCheckedModeBanner: false,
        theme: theme(lightScheme),
        darkTheme: theme(darkScheme),
        themeMode: mode,
        home: const HomeScreen(),
      ),
    );
  }
}
