import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/screens/export_list_detail_screen.dart';
import 'package:song_dedup/screens/trash_screen.dart';
import 'package:song_dedup/services/export_list_service.dart';
import 'package:song_dedup/services/media_tags_service.dart';
import 'package:song_dedup/services/native_channels.dart';
import 'package:song_dedup/services/trash_service.dart';

Future<void> waitForText(WidgetTester tester, String text) async {
  for (var i = 0; i < 100; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
    if (find.textContaining(text).evaluate().isNotEmpty) return;
  }
  fail('等待文本出现超时：$text');
}

void main() {
  late Directory base;
  late File original;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('trash_restore_refresh');
    TrashService.testTrashDir = () async => Directory('${base.path}/data');
    ExportListService.testDir = () async => Directory('${base.path}/docs');
    final music = Directory('${base.path}/music')..createSync(recursive: true);
    original = File('${music.path}/a.mp3')
      ..writeAsStringSync('audio' * 200);
    CoverArtService.debugDiskDir = Directory('${base.path}/covers');
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ScanChannel.channel, (call) async => null);
    await TrashService.moveToTrash([original.path]);
    original.deleteSync();
  });

  tearDown(() async {
    CoverArtService.debugDiskDir = null;
    TrashService.testTrashDir = null;
    ExportListService.testDir = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ScanChannel.channel, null);
    if (await base.exists()) await base.delete(recursive: true);
  });

  void bigSurface(WidgetTester tester) {
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  testWidgets('回收站恢复后触发曲库刷新并明示', (tester) async {
    bigSurface(tester);
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: TrashScreen(
          onRestored: () {
            calls++;
            return true;
          },
        ),
      ),
    );
    await waitForText(tester, 'a.mp3');
    await tester.tap(find.byTooltip('恢复'));
    await waitForText(tester, '正在刷新曲库');
    expect(calls, 1);
    expect(original.existsSync(), isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => TrashService.loadLog());
    await tester.pump(const Duration(seconds: 20));
  });

  testWidgets('无刷新回调时恢复后明示下拉刷新', (tester) async {
    bigSurface(tester);
    await tester.pumpWidget(const MaterialApp(home: TrashScreen()));
    await waitForText(tester, 'a.mp3');
    await tester.tap(find.byTooltip('恢复'));
    await waitForText(tester, '回曲库下拉刷新后可见');
    expect(original.existsSync(), isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => TrashService.loadLog());
    await tester.pump(const Duration(seconds: 20));
  });

  testWidgets('清单详情恢复后同样触发曲库刷新', (tester) async {
    bigSurface(tester);
    var calls = 0;
    final list = ExportList(
      id: 'l1',
      savedAt: DateTime(2027, 1, 1),
      songs: [
        SongFile(
          id: 1,
          path: original.path,
          displayName: 'a.mp3',
          title: 't',
          artist: 'a',
          album: '',
          durationMs: 1000,
          sizeBytes: 1000,
          extension: 'mp3',
        ),
      ],
      source: 'delete',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: ExportListDetailScreen(
          list: list,
          onRestored: () {
            calls++;
            return true;
          },
        ),
      ),
    );
    await waitForText(tester, '恢复');
    await tester.tap(find.text('恢复'));
    await waitForText(tester, '正在刷新曲库');
    expect(calls, 1);
    expect(original.existsSync(), isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => TrashService.loadLog());
    await tester.pump(const Duration(seconds: 20));
  });
}
