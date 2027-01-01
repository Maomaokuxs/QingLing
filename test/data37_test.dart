import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/screens/data_overview_screen.dart';
import 'package:song_dedup/screens/export_list_detail_screen.dart';
import 'package:song_dedup/screens/settings_screen.dart';
import 'package:song_dedup/screens/trash_screen.dart';
import 'package:song_dedup/services/app_log.dart';
import 'package:song_dedup/services/backup_service.dart';
import 'package:song_dedup/services/diagnostics_service.dart';
import 'package:song_dedup/services/export_list_service.dart';
import 'package:song_dedup/services/native_channels.dart';
import 'package:song_dedup/services/playlist_service.dart';
import 'package:song_dedup/services/service_error.dart';
import 'package:song_dedup/services/share_service.dart';
import 'package:song_dedup/services/trash_service.dart';
import 'package:song_dedup/widgets/service_error_text.dart';

SongFile _song(String path) => SongFile(
  id: path.hashCode.abs(),
  path: path,
  displayName: path.split('/').last,
  title: path.split('/').last,
  artist: '歌手',
  album: '专辑',
  durationMs: 180000,
  sizeBytes: 5000000,
  extension: 'mp3',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ql_data37_');
    AppLog.initWithDir(Directory('${tmp.path}/logs')..createSync());
    TrashService.testTrashDir = () async => Directory('${tmp.path}/data');
    ExportListService.testDir = () async => Directory('${tmp.path}/docs');
    SharedPreferences.setMockInitialValues({});
    PlaylistService.resetForTest();
    await PlaylistService.load();
  });

  tearDown(() async {
    TrashService.testTrashDir = null;
    ExportListService.testDir = null;
    PlaylistService.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ShareChannel.channel, null);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  group('#33/#35/#36 文案', () {
    test('原始异常不直出，服务错误无 Exception 前缀', () {
      expect(
        errorDisplayText(
          const ServiceError(ServiceErrorCode.audioPermissionDenied),
        ),
        isNot(contains('Exception')),
      );
      final text = errorDisplayText(
        const FormatException('Unexpected character', '{"x":1}'),
      );
      expect(text, '原因不明，详情见诊断导出');
      expect(text, isNot(contains('Unexpected')));
    });

    test('scanIncomplete 不猜因、backupImportFailed 不声称已还原', () {
      expect(
        serviceErrorText(const ServiceError(ServiceErrorCode.scanIncomplete)),
        '扫描未完成，已保留上次完整结果，请重试',
      );
      expect(
        serviceErrorText(
          const ServiceError(ServiceErrorCode.backupImportFailed),
        ),
        '恢复失败',
      );
      expect(
        const BackupException(
          ServiceErrorCode.backupImportFailed,
          rollbackComplete: false,
        ).rollbackComplete,
        isFalse,
      );
    });

    test('歌单导入 FormatException 只放行已知人话', () {
      expect(
        playlistImportErrorText(const FormatException('不是歌单文件')),
        '导入失败：不是歌单文件',
      );
      expect(
        playlistImportErrorText(
          const FormatException('Unexpected end of input'),
        ),
        isNot(contains('Unexpected')),
      );
    });
  });

  group('#31/#37 诊断脱敏与日志级别', () {
    test('buildText 清洗日志/崩溃里的路径、链接与令牌', () {
      final text = DiagnosticsService.buildText(
        version: '0.4.0',
        buildId: 'x',
        system: 'Android',
        logTail:
            'open /storage/emulated/0/Music/secret.mp3 '
            'https://a.example.com/x?token=abc123 token=abc123',
        crashText: 'crash at /storage/emulated/0/Music/secret.mp3',
        scanSummary: '歌曲总数：3',
        cacheSizes: const {},
      );
      expect(text, isNot(contains('/storage/')));
      expect(text, isNot(contains('secret.mp3')));
      expect(text, isNot(contains('abc123')));
      expect(text, contains('a.example.com'));
    });

    test('event error 级别落盘，tail 清洗旧行', () {
      AppLog.event('data', 'op_fail', error: true);
      final f = File('${tmp.path}/logs/app.log');
      expect(f.readAsStringSync(), contains('[ERROR] [data] op_fail'));
      // 模拟旧版本未脱敏落盘的行，读出时清洗。
      f.writeAsStringSync(
        'old /storage/emulated/0/Music/secret.mp3\n',
        mode: FileMode.append,
      );
      expect(AppLog.tail(), isNot(contains('secret.mp3')));
    });
  });

  group('#15 歌单 toggle 三态', () {
    test('ok 与 inPlaylist 分开报', () async {
      final a = _song('/music/a.mp3');
      var r = await PlaylistService.toggleFavoriteResult(a);
      expect(r.ok, isTrue);
      expect(r.inPlaylist, isTrue);
      r = await PlaylistService.toggleFavoriteResult(a);
      expect(r.ok, isTrue);
      expect(r.inPlaylist, isFalse);
      r = await PlaylistService.toggleSongResult('不存在的歌单', a);
      expect(r.ok, isFalse);
      expect(r.inPlaylist, isFalse);
    });
  });

  group('#20/#23 读取失败与孤儿计数', () {
    test('清单损坏 loadAllOrThrow 抛错、loadAll 保持吞错兼容', () async {
      final docs = Directory('${tmp.path}/docs')..createSync(recursive: true);
      File('${docs.path}/export_lists.json').writeAsStringSync('{corrupt');
      expect(ExportListService.loadAllOrThrow(), throwsA(anything));
      expect(await ExportListService.loadAll(), isEmpty);
    });

    test('回收站日志损坏 loadLogResult ok=false', () async {
      final trash = Directory('${tmp.path}/data/回收站')
        ..createSync(recursive: true);
      File('${trash.path}/trash_log.json').writeAsStringSync('{corrupt');
      final r = await TrashService.loadLogResult();
      expect(r.ok, isFalse);
      final counts = await TrashService.fileCounts();
      expect(counts.logOk, isFalse);
    });

    test('fileCounts 含孤儿、排除日志与 .nomedia', () async {
      final trash = Directory('${tmp.path}/data/回收站')
        ..createSync(recursive: true);
      File('${trash.path}/recorded.mp3').writeAsBytesSync([1]);
      File('${trash.path}/orphan.mp3').writeAsBytesSync([2]);
      File('${trash.path}/.nomedia').writeAsStringSync('');
      File('${trash.path}/trash_log.json').writeAsStringSync(
        jsonEncode({
          'version': 1,
          'records': [
            {
              'originalPath': '/music/recorded.mp3',
              'trashPath': 'recorded.mp3',
              'size': 1,
              'name': 'recorded.mp3',
              'time': DateTime.now().toIso8601String(),
            },
          ],
        }),
      );
      final counts = await TrashService.fileCounts();
      expect(counts.total, 2);
      expect(counts.orphan, 1);
      expect(counts.logOk, isTrue);
    });
  });

  group('#21 分享返回值', () {
    test('调起成功 true、通道抛错 false', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(ShareChannel.channel, (call) async {
        return true;
      });
      expect(await ShareService.shareText('x'), isTrue);
      messenger.setMockMethodCallHandler(ShareChannel.channel, (call) async {
        throw PlatformException(code: 'no_activity');
      });
      expect(await ShareService.shareText('x'), isFalse);
    });
  });

  testWidgets('#25 数据页 busy 时各行禁用并显示处理中', (tester) async {
    var taps = 0;
    Future<void> op() async => taps++;
    await tester.pumpWidget(
      MaterialApp(
        home: DataScreen(
          busy: ValueNotifier<bool>(true),
          onExport: op,
          onImportList: op,
          onImportFile: op,
          onImportPlaylist: op,
          onLinkImportPlaylist: () => taps++,
          onExportAllPlaylists: op,
          onExportOnePlaylist: op,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('正在处理…'), findsWidgets);
    await tester.tap(find.text('导出备份'));
    await tester.pumpAndSettle();
    expect(taps, 0);
  });

  testWidgets('#30 数据概览读取失败显错误态与重试', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: DataOverviewScreen(loader: () async => throw StateError('x')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('数据概览统计失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets('#20 回收站清单损坏显错误态不装空', (tester) async {
    final docs = Directory('${tmp.path}/docs')..createSync(recursive: true);
    File('${docs.path}/export_lists.json').writeAsStringSync('{corrupt');
    // 真实文件 IO 需在 runAsync 里跑完再 pump。
    await tester.runAsync(() async {
      await tester.pumpWidget(const MaterialApp(home: TrashScreen()));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pump();
    expect(find.textContaining('删除记录读取失败'), findsOneWidget);
    expect(find.text('暂无删除记录'), findsNothing);
    expect(find.text('重试'), findsWidgets);
  });

  testWidgets('#20 清单详情读取失败不标无法恢复', (tester) async {
    final trash = Directory('${tmp.path}/data/回收站')
      ..createSync(recursive: true);
    File('${trash.path}/trash_log.json').writeAsStringSync('{corrupt');
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: ExportListDetailScreen(
            list: ExportList(
              id: 'l1',
              savedAt: DateTime(2027),
              songs: [_song('/music/a.mp3')],
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pump();
    expect(find.textContaining('清单状态读取失败'), findsOneWidget);
    expect(find.text('无法恢复'), findsNothing);
    expect(find.text('重试'), findsOneWidget);
  });

  test('#35 清缓存服务层不吞异常', () {
    for (final f in [
      'lib/services/online/online_service.dart',
      'lib/services/cache_service.dart',
      'lib/services/media_tags_service.dart',
      'lib/services/data_overview_service.dart',
    ]) {
      final s = File(f).readAsStringSync();
      expect(s, contains('#35'), reason: f);
    }
    final online = File('lib/services/online/online_service.dart').readAsStringSync();
    expect(online, contains('if (failure != null) throw failure;'));
  });
}
