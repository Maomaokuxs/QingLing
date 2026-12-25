import 'dart:async';
import 'dart:ui' show PlatformDispatcher;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'screens/home_screen.dart';
import 'services/app_log.dart';
import 'services/app_version.dart';
import 'services/cache_service.dart';
import 'services/data_dir_service.dart';
import 'services/ignore_service.dart';
import 'services/settings_service.dart';
import 'services/trash_service.dart';

/// 删除已下线功能的残留缓存文件（只跑一次，文件不存在则跳过）。
/// 注意：scan_cache.json 不在此列——它是增量扫描的依据，不能删。
Future<void> _cleanOrphanCaches() async {
  try {
    final dir = await getApplicationDocumentsDirectory();
    for (final name in [
      'acoustic_fp_cache.json', // 音频指纹（已移除）
      'spectrum_cache.json', // 假无损频谱检测（已移除）
    ]) {
      final f = File('${dir.path}/$name');
      if (await f.exists()) {
        await f.delete();
        AppLog.info('[song_dedup] removed orphan cache $name');
      }
    }
  } catch (e) { AppLog.warn('main ignored error', e); }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await AppLog.init();
  // 崩溃捕获：落盘含版本/时间/堆栈，下次启动不弹窗，只进诊断导出。
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    AppVersion.get().then((v) =>
        AppLog.recordCrash(v, details.exception, details.stack ?? StackTrace.current));
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    AppVersion.get().then((v) => AppLog.recordCrash(v, error, stack));
    return true;
  };
  AppLog.info('app start');
  await SettingsService.load();
  await IgnoreService.load();
  _cleanOrphanCaches();
  // 统一存放：旧缓存清掉重建；旧回收站迁移到数据目录（失败保留旧位置）
  CacheService.cleanLegacyCaches();
  await DataDir.load();
  await DataDir.migrateLegacyTrash();
  await DataDir.ensureStructure();
  // 清扫回收站孤儿文件（历史恢复 bug 留下的无记录副本），不阻塞启动
  TrashService.sweepOrphans();
  // 回收站过期自动清理（不阻塞启动）
  final retentionDays = SettingsService.trashRetentionDaysNotifier.value;
  if (retentionDays > 0) {
    TrashService.purgeExpired(Duration(days: retentionDays)).then((n) {
      if (n > 0) AppLog.info('[song_dedup] trash auto-purged $n records');
    });
  }
  runApp(const SongDedupApp());
}

class SongDedupApp extends StatefulWidget {
  const SongDedupApp({super.key});

  @override
  State<SongDedupApp> createState() => _SongDedupAppState();
}

class _SongDedupAppState extends State<SongDedupApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 回前台重试旧回收站迁移：首次启动时若因未授权/旧目录不可见
    // 失败，用户在系统设置里授完权切回来即可完成，不必杀进程重启。
    // 迁移内部有并发闸且旧目录为空时只是一次 list。
    if (state == AppLifecycleState.resumed) {
      DataDir.migrateLegacyTrash()
          .then((_) => DataDir.ensureStructure());
    }
  }

  @override
  Widget build(BuildContext context) {
    final lightScheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF616161),
      brightness: Brightness.light,
    );
    final darkScheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF616161),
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
      valueListenable: SettingsService.themeModeNotifier,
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
