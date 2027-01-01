import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/screens/settings_screen.dart';
import 'package:song_dedup/services/audio_scanner.dart';
import 'package:song_dedup/services/scan_coordinator.dart';
import 'package:song_dedup/services/service_error.dart';
import 'package:song_dedup/services/settings_service.dart';
import 'package:song_dedup/ui/qingling_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsService.load();
  });

  tearDown(() {
    SettingsService.scanAllDirsNotifier.value = true;
    SettingsService.scanDirsNotifier.value = [];
  });

  test('空范围判定：限定目录且无有效目录才算空', () {
    expect(SettingsService.isEmptyScanScope(true, []), isFalse);
    expect(SettingsService.isEmptyScanScope(false, []), isTrue);
    expect(SettingsService.isEmptyScanScope(false, [' ']), isTrue);
    expect(SettingsService.isEmptyScanScope(false, ['/music']), isFalse);
  });

  test('协调器空范围守卫：不调用扫描、不覆盖上次结果、回调报错', () async {
    SettingsService.scanAllDirsNotifier.value = false;
    SettingsService.scanDirsNotifier.value = [];
    var calls = 0;
    final coordinator = ScanCoordinator(
      scanAll:
          ({
            bool includeShort = false,
            scanAllDirs,
            scanDirs,
            cachedSongs,
            onMediaProgress,
          }) async {
            calls++;
            return ScanAllResult(const []);
          },
    );
    final old = SongFile(
      id: 1,
      path: '/music/旧歌.mp3',
      displayName: '旧歌.mp3',
      title: '旧歌',
      artist: '歌手',
      album: '',
      durationMs: 60000,
      sizeBytes: 1000,
      extension: 'mp3',
    );
    coordinator.allSongs = [old];
    coordinator.totalSongs = 1;
    coordinator.status = '未发现重复（共 1 首）';
    Object? reported;
    coordinator.onScanError = (e) => reported = e;

    final outcome = await coordinator.scan();

    expect(outcome, ScanOutcome.failed);
    expect(calls, 0, reason: '空范围不得进入扫描');
    expect(coordinator.scanning, isFalse);
    expect(coordinator.allSongs, [old], reason: '上次完整结果不得被 0 首覆盖');
    expect(coordinator.totalSongs, 1);
    expect(coordinator.status, '未发现重复（共 1 首）');
    expect(
      (coordinator.lastScanError as ServiceError).code,
      ServiceErrorCode.scanScopeEmpty,
    );
    expect(reported, same(coordinator.lastScanError));
    coordinator.dispose();
  });

  test('扫描器入口空范围直接抛错，不走权限与原生扫描', () async {
    await expectLater(
      AudioScanner().scanAll(scanAllDirs: false, scanDirs: const []),
      throwsA(
        isA<ServiceError>().having(
          (e) => e.code,
          'code',
          ServiceErrorCode.scanScopeEmpty,
        ),
      ),
    );
  });

  testWidgets('扫描范围弹窗：空选禁用确定，选了目录才可确定', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: SettingsScreen()));
    await tester.pump();

    await tester.tap(find.text('扫描范围'));
    await tester.pumpAndSettle();
    // 勾「以下目录」但不选任何目录
    await tester.tap(find.text('以下目录'));
    await tester.pumpAndSettle();

    expect(find.text('请至少选择一个目录'), findsOneWidget);
    QButton confirm() => tester
        .widgetList<QButton>(find.byType(QButton))
        .firstWhere((b) => b.label == '确定');
    expect(confirm().onTap, isNull, reason: '空选时确定必须禁用');

    await tester.tap(find.text('Music'));
    await tester.pumpAndSettle();
    expect(find.text('请至少选择一个目录'), findsNothing);
    expect(confirm().onTap, isNotNull);

    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(SettingsService.scanAllDirsNotifier.value, isFalse);
    expect(SettingsService.scanDirsNotifier.value, [
      '/storage/emulated/0/Music',
    ]);
  });
}
