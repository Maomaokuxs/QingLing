import 'dart:async';
import 'dart:ui' show PlatformDispatcher;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'screens/prism_shell.dart';
import 'ui/qingling_ui.dart';
import 'services/player_service.dart';
import 'widgets/prism_l10n.dart';
import 'services/app_log.dart';
import 'services/app_version.dart';
import 'services/cache_service.dart';
import 'services/data_dir.dart';
import 'services/ignore_service.dart';
import 'services/online/online_service.dart';
import 'services/playlist_service.dart';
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
  } catch (e) {
    AppLog.warn('main ignored error', e);
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 全面屏：内容延伸到状态栏与导航栏下方，栏体透明。
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  await AppLog.init();
  // 崩溃捕获：落盘含版本/时间/堆栈，下次启动不弹窗，只进诊断导出。
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    AppVersion.get().then(
      (v) => AppLog.recordCrash(
        v,
        details.exception,
        details.stack ?? StackTrace.current,
      ),
    );
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    AppVersion.get().then((v) => AppLog.recordCrash(v, error, stack));
    return true;
  };
  AppLog.event('app', 'start');
  await SettingsService.load();
  await IgnoreService.load();
  await PlaylistService.load();
  // 音源插件索引：没导入时为空，全应用无在线入口。
  await OnlineService.load();
  _cleanOrphanCaches();
  // 统一存放：旧缓存清掉重建；旧回收站迁移到数据目录（失败保留旧位置）
  CacheService.cleanLegacyCaches();
  await DataDir.load();
  await DataDir.migrateLegacyTrash();
  await DataDir.ensureStructure();
  // 清扫孤儿与过期清理不阻塞启动，但严格串行（D2）：
  // 先对账 pending/清扫、再过期清理，且都经全局数据队列
  // 与用户删除互斥，绝不并发改同一份日志。
  final retentionDays = SettingsService.trashRetentionDaysNotifier.value;
  () async {
    await TrashService.sweepOrphans();
    if (retentionDays > 0) {
      final n = await TrashService.purgeExpired(Duration(days: retentionDays));
      if (n > 0) AppLog.info('[song_dedup] trash auto-purged $n records');
    }
  }();
  AppLog.event('app', 'services_loaded');
  await PlayerService.init();
  AppLog.event('app', 'player_ready');
  runApp(const SongDedupApp());
  AppLog.event('app', 'run_app');
}

/// 列表静态：不满屏不可拖，超屏到顶/到底直接停住，去掉拉伸与回弹，
/// 避免列表脱离背景。页面横向平移与按钮弹性按压不受影响。
class _NoStretchScrollBehavior extends MaterialScrollBehavior {
  const _NoStretchScrollBehavior();
  @override
  ScrollPhysics getScrollPhysics(BuildContext context) =>
      const QScrollPhysics();
  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => child;
}

class SongDedupApp extends StatefulWidget {
  const SongDedupApp({super.key});

  @override
  State<SongDedupApp> createState() => _SongDedupAppState();
}

class _SongDedupAppState extends State<SongDedupApp>
    with WidgetsBindingObserver {
  final _messengerKey = GlobalKey<ScaffoldMessengerState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 播放换源全失败才提示（播放层已自动重试过）。
    PlayerService.instance.playbackErrorNotifier.addListener(_onPlaybackError);
  }

  void _onPlaybackError() {
    final err = PlayerService.instance.playbackErrorNotifier.value;
    final messenger = _messengerKey.currentState;
    if (err == null || messenger == null) return;
    qSnackMessenger(messenger, err.message);
  }

  @override
  void dispose() {
    PlayerService.instance.playbackErrorNotifier.removeListener(
      _onPlaybackError,
    );
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 回前台重试旧回收站迁移：首次启动时若因未授权/旧目录不可见
    // 失败，用户在系统设置里授完权切回来即可完成，不必杀进程重启。
    // 迁移内部有并发闸且旧目录为空时只是一次 list。
    if (state == AppLifecycleState.resumed) {
      DataDir.migrateLegacyTrash().then((_) => DataDir.ensureStructure());
    }
    // 切后台/被杀前把播放队列与进度落盘，下次进入恢复暂停态。
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      PlayerService.instance.persistNow();
    }
  }

  @override
  Widget build(BuildContext context) {
    ThemeData theme(ColorScheme scheme) {
      final dark = scheme.brightness == Brightness.dark;
      // 令牌值与 QTokens 同源：页面/卡片/文字色阶照 mock。
      final tokens = QTokens.forBrightness(dark);
      final page = tokens.page;
      final card = tokens.card;
      final text = tokens.text;
      final muted = tokens.muted;
      final primary = tokens.primary;
      final selected = tokens.selected;
      final r28 = RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(30),
      );
      final r20 = RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(999),
      );
      return ThemeData(
        colorScheme: scheme.copyWith(
          surface: card,
          onSurface: text,
          primary: primary,
        ),
        useMaterial3: true,
        fontFamily: SettingsService.fontFamilyNotifier.value == 'system'
            ? null
            : 'MiSans',
        fontFamilyFallback: const ['sans-serif'],
        scaffoldBackgroundColor: page,
        canvasColor: page,
        dividerColor: text.withValues(alpha: 0.06),
        appBarTheme: AppBarTheme(
          backgroundColor: page,
          foregroundColor: text,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
        ),
        cardTheme: CardThemeData(
          color: card,
          elevation: 0,
          shape: r28,
          margin: EdgeInsets.zero,
        ),
        dialogTheme: DialogThemeData(
          backgroundColor: card,
          surfaceTintColor: Colors.transparent,
          shape: r28,
        ),
        bottomSheetTheme: BottomSheetThemeData(
          backgroundColor: card,
          surfaceTintColor: Colors.transparent,
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
          ),
        ),
        snackBarTheme: SnackBarThemeData(
          backgroundColor: dark
              ? const Color(0xFFF2F3F5)
              : const Color(0xFF15181C),
          contentTextStyle: TextStyle(
            color: dark ? const Color(0xFF15181C) : Colors.white,
          ),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            backgroundColor: primary,
            foregroundColor: Colors.white,
            shape: r20,
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            textStyle: const TextStyle(fontWeight: FontWeight.w800),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            foregroundColor: primary,
            side: BorderSide.none,
            backgroundColor: selected,
            shape: r20,
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            textStyle: const TextStyle(fontWeight: FontWeight.w800),
          ),
        ),
        textButtonTheme: TextButtonThemeData(
          style: TextButton.styleFrom(
            foregroundColor: primary,
            shape: r20,
            textStyle: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
        chipTheme: ChipThemeData(
          backgroundColor: card,
          selectedColor: selected,
          side: BorderSide.none,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(999),
          ),
        ),
        listTileTheme: ListTileThemeData(
          iconColor: primary,
          textColor: text,
          subtitleTextStyle: TextStyle(fontSize: 12, color: muted),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
        ),
        checkboxTheme: CheckboxThemeData(
          fillColor: WidgetStateProperty.resolveWith(
            (st) => st.contains(WidgetState.selected)
                ? primary
                : Colors.transparent,
          ),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        ),
        switchTheme: SwitchThemeData(
          thumbColor: WidgetStateProperty.all(Colors.white),
          trackColor: WidgetStateProperty.resolveWith(
            (st) => st.contains(WidgetState.selected)
                ? primary
                : (dark ? const Color(0xFF2A2D33) : const Color(0xFFDFE3E8)),
          ),
          trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: card,
          hintStyle: TextStyle(color: muted),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(999),
            borderSide: BorderSide.none,
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(999),
            borderSide: BorderSide.none,
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(999),
            borderSide: BorderSide.none,
          ),
        ),
        popupMenuTheme: PopupMenuThemeData(
          color: card,
          surfaceTintColor: Colors.transparent,
          shape: r20,
        ),
        progressIndicatorTheme: ProgressIndicatorThemeData(
          color: primary,
          linearTrackColor: selected,
        ),
        pageTransitionsTheme: PageTransitionsTheme(
          builders: {
            TargetPlatform.android: SettingsService.predictiveBackNotifier.value
                ? const PredictiveBackPageTransitionsBuilder()
                : const ZoomPageTransitionsBuilder(),
          },
        ),
        textTheme: ThemeData(brightness: scheme.brightness).textTheme.apply(
          bodyColor: text,
          displayColor: text,
          fontFamily: SettingsService.fontFamilyNotifier.value == 'system'
              ? null
              : 'MiSans',
        ),
      );
    }

    return ListenableBuilder(
      listenable: Listenable.merge([
        SettingsService.themeModeNotifier,
        SettingsService.accentColorNotifier,
        SettingsService.fontFamilyNotifier,
        SettingsService.predictiveBackNotifier,
      ]),
      builder: (context, _) {
        final mode = SettingsService.themeModeNotifier.value;
        final lightScheme = ColorScheme.fromSeed(
          seedColor: QTokens.accent,
          brightness: Brightness.light,
        );
        final darkScheme = ColorScheme.fromSeed(
          seedColor: QTokens.accent,
          brightness: Brightness.dark,
        );
        return MaterialApp(
          scaffoldMessengerKey: _messengerKey,
          title: '清聆',
          scrollBehavior: const _NoStretchScrollBehavior(),
          debugShowCheckedModeBanner: false,
          theme: theme(lightScheme),
          darkTheme: theme(darkScheme),
          themeMode: mode,
          localizationsDelegates: const [PrismZhLocalizations.delegate],
          // prism_ui 试水：MaterialApp 外层保旧页面，内层注入 prism
          // 主题（单一摄取高亮色种子，深浅跟随现有设置）与 ViewScope。
          builder: (context, child) {
            final brightness = switch (mode) {
              ThemeMode.light => Brightness.light,
              ThemeMode.dark => Brightness.dark,
              ThemeMode.system => MediaQuery.platformBrightnessOf(context),
            };
            final size = MediaQuery.sizeOf(context);
            return prism.Theme(
              data: prism.ThemeData(
                colorScheme: prism.ColorScheme.fromSeed(
                  seedColor: QTokens.accent,
                  brightness: brightness,
                  style: prism.ColorStyle.tinted,
                ),
              ),
              child: prism.ViewScope(
                size: size,
                isMobile: size.width < 600,
                child: prism.MeasureScope(
                  measure: prism.Measure.of(
                    context,
                    MediaQuery.textScalerOf(context).scale(1),
                  ),
                  child: child!,
                ),
              ),
            );
          },
          // 根页也走堆叠滑入路由：进设置二级页时曲库/我的页
          // 同步左移变暗，新页从右侧整页滑入盖住。
          initialRoute: '/',
          onGenerateRoute: (settings) => QSlidePageRoute(
            settings: settings,
            builder: (_) => const PrismShell(),
          ),
        );
      },
    );
  }
}
