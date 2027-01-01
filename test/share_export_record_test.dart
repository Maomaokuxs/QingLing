import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/duplicate_group.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/screens/trash_screen.dart';
import 'package:song_dedup/services/export_list_service.dart';
import 'package:song_dedup/services/native_channels.dart';
import 'package:song_dedup/services/share_service.dart';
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

DuplicateGroup mkGroup(List<String> paths) => DuplicateGroup(
  key: paths.join(),
  songs: paths.map(song).toList(),
  displayTitle: 't',
  reason: 'same',
);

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
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory base;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('share_export');
    ExportListService.testDir = () async => Directory('${base.path}/docs');
    TrashService.testTrashDir = () async => Directory('${base.path}/data');
  });

  tearDown(() async {
    ExportListService.testDir = null;
    TrashService.testTrashDir = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ShareChannel.channel, null);
    if (await base.exists()) await base.delete(recursive: true);
  });

  group('shareText 返回成败', () {
    void mockShare(Future<Object?> Function(MethodCall) handler) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ShareChannel.channel, handler);
    }

    test('面板拉起成功返回 true，参数透传', () async {
      MethodCall? seen;
      mockShare((call) async {
        seen = call;
        return true;
      });
      expect(await ShareService.shareText('内容', title: '标题'), isTrue);
      expect(seen?.method, 'shareText');
      expect((seen?.arguments as Map)['text'], '内容');
      expect((seen?.arguments as Map)['title'], '标题');
    });

    test('通道抛错返回 false，不静默当成功', () async {
      mockShare((call) async => throw PlatformException(code: 'SHARE_ERROR'));
      expect(await ShareService.shareText('内容'), isFalse);
    });

    test('原生返回 null/false 时返回 false', () async {
      mockShare((call) async => null);
      expect(await ShareService.shareText('内容'), isFalse);
      mockShare((call) async => false);
      expect(await ShareService.shareText('内容'), isFalse);
    });
  });

  group('手动导出记录去重', () {
    test('同内容重试不重复保存，复用已有记录', () async {
      final first = await ExportListService.saveManualOnce([
        mkGroup(['/m/a.mp3', '/m/b.mp3']),
      ]);
      expect(first.created, isTrue);
      // 顺序不同、路径集合相同也算同一份
      final retry = await ExportListService.saveManualOnce([
        mkGroup(['/m/b.mp3', '/m/a.mp3']),
      ]);
      expect(retry.created, isFalse);
      expect(retry.list.id, first.list.id);
      expect((await ExportListService.loadAll()).length, 1);
    });

    test('内容不同新建；删除备份不参与去重', () async {
      await ExportListService.saveSongs([song('/m/a.mp3')], source: 'delete');
      final manual = await ExportListService.saveManualOnce([
        mkGroup(['/m/a.mp3']),
      ]);
      expect(manual.created, isTrue);
      final other = await ExportListService.saveManualOnce([
        mkGroup(['/m/a.mp3', '/m/c.mp3']),
      ]);
      expect(other.created, isTrue);
      expect((await ExportListService.loadAll()).length, 3);
    });
  });

  testWidgets('记录列表区分手动导出与删除备份来源', (tester) async {
    tester.view.physicalSize = const Size(900, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      await ExportListService.saveSongs([song('/m/a.mp3')]);
      await ExportListService.saveSongs([song('/m/b.mp3')], source: 'delete');
    });
    await tester.pumpWidget(const MaterialApp(home: TrashScreen()));
    await waitForText(tester, '手动导出');
    expect(find.textContaining('手动导出 · 1 首'), findsOneWidget);
    expect(find.textContaining('删除备份 · 1 首'), findsOneWidget);
    await tester.runAsync(() => TrashService.loadLog());
    await tester.pump();
  });
}
