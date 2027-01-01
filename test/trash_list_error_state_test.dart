import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/screens/export_list_detail_screen.dart';
import 'package:song_dedup/screens/trash_screen.dart';
import 'package:song_dedup/services/export_list_service.dart';
import 'package:song_dedup/services/trash_service.dart';

SongFile song(String path) => SongFile(
  id: 1,
  path: path,
  displayName: path.split('/').last,
  title: 't',
  artist: 'a',
  album: '',
  durationMs: 1000,
  sizeBytes: 123,
  extension: 'mp3',
);

/// 真实文件 IO 在 testWidgets 的 fake async 下不推进，
/// 用 runAsync 放行 IO 再 pump，直到目标文本出现。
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

/// 数据队列是静态串行链：widget 测试结束前在真实 zone
/// 入队一个标记操作并等它完成，免得 fake async 里未排空
/// 的链尾卡住下一个测试的读取。
Future<void> drainQueue(WidgetTester tester) async {
  await tester.runAsync(() => TrashService.loadLog());
  await tester.pump();
}

void main() {
  late Directory base;
  late File trashLog;
  late File exportLists;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('trash_list_error');
    TrashService.testTrashDir = () async => Directory('${base.path}/data');
    ExportListService.testDir = () async => Directory('${base.path}/docs');
    trashLog = File('${base.path}/data/回收站/trash_log.json');
    exportLists = File('${base.path}/docs/export_lists.json');
    await trashLog.parent.create(recursive: true);
    await exportLists.parent.create(recursive: true);
  });

  tearDown(() async {
    TrashService.testTrashDir = null;
    ExportListService.testDir = null;
    if (await base.exists()) await base.delete(recursive: true);
  });

  test('严格读：日志/清单损坏抛错，后台读仍返回空不崩', () async {
    trashLog.writeAsStringSync('{corrupt');
    exportLists.writeAsStringSync('{corrupt');
    await expectLater(
      TrashService.loadLogStrict(),
      throwsA(isA<TrashLogCorruptException>()),
    );
    await expectLater(
      ExportListService.loadAllStrict(),
      throwsA(isA<ExportListCorruptException>()),
    );
    expect(await TrashService.loadLog(), isEmpty);
    expect(await ExportListService.loadAll(), isEmpty);
    // 原文保留，不被覆盖
    expect(trashLog.readAsStringSync(), '{corrupt');
    expect(exportLists.readAsStringSync(), '{corrupt');
  });

  void bigSurface(WidgetTester tester) {
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  testWidgets('回收站页：两区读取失败显示错误态+重试，不渲染空状态', (tester) async {
    bigSurface(tester);
    trashLog.writeAsStringSync('{corrupt');
    exportLists.writeAsStringSync('{corrupt');
    await tester.pumpWidget(const MaterialApp(home: TrashScreen()));
    await waitForText(tester, '回收站记录读取失败');

    expect(find.textContaining('回收站记录读取失败'), findsOneWidget);
    expect(find.textContaining('删除记录读取失败'), findsOneWidget);
    expect(find.text('回收站为空'), findsNothing);
    expect(find.text('暂无删除记录'), findsNothing);
    expect(find.text('重试'), findsNWidgets(2));

    // 修好数据后重试：回到真空状态
    trashLog.deleteSync();
    exportLists.deleteSync();
    await tester.tap(find.text('重试').first);
    await waitForText(tester, '回收站为空');
    expect(find.text('回收站为空'), findsOneWidget);
    expect(find.text('暂无删除记录'), findsOneWidget);
    expect(find.textContaining('读取失败'), findsNothing);
    await drainQueue(tester);
  });

  testWidgets('回收站页：一区失败另一区照常显示', (tester) async {
    bigSurface(tester);
    exportLists.writeAsStringSync('{corrupt');
    await tester.pumpWidget(const MaterialApp(home: TrashScreen()));
    await waitForText(tester, '删除记录读取失败');
    expect(find.text('回收站为空'), findsOneWidget);
    expect(find.textContaining('删除记录读取失败'), findsOneWidget);
    expect(find.text('暂无删除记录'), findsNothing);
    await drainQueue(tester);
  });

  testWidgets('清单详情：状态读取失败显示错误态+重试，不误判无法恢复', (tester) async {
    bigSurface(tester);
    trashLog.writeAsStringSync('{corrupt');
    final list = ExportList(
      id: 'l1',
      savedAt: DateTime(2027, 1, 1),
      songs: [song('/nonexistent/gone.mp3')],
    );
    await tester.pumpWidget(
      MaterialApp(home: ExportListDetailScreen(list: list)),
    );
    await waitForText(tester, '清单状态读取失败');
    expect(find.textContaining('清单状态读取失败'), findsOneWidget);
    expect(find.text('无法恢复'), findsNothing);
    expect(find.text('清单为空'), findsNothing);

    // 修好后重试：原路径与回收站都没有，才判无法恢复
    trashLog.deleteSync();
    await tester.tap(find.text('重试'));
    await waitForText(tester, '无法恢复');
    expect(find.text('无法恢复'), findsOneWidget);
    expect(find.textContaining('读取失败'), findsNothing);
    await drainQueue(tester);
  });
}
