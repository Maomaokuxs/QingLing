import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/export_list_service.dart';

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

void main() {
  late Directory base;
  setUp(() async {
    base = await Directory.systemTemp.createTemp('export_list_safety');
    ExportListService.testDir = () async => base;
  });
  tearDown(() async {
    ExportListService.testDir = null;
    await base.delete(recursive: true);
  });

  test('pending 先行保存、定案只留确认删掉的', () async {
    final pending = await ExportListService.savePendingDelete([
      song('/m/a.mp3'),
      song('/m/b.mp3'),
    ]);
    var all = await ExportListService.loadAll();
    expect(all.single.source, 'delete-pending');
    expect(all.single.songs.length, 2);
    await ExportListService.finalizePendingDelete(pending.id, {'/m/a.mp3'});
    all = await ExportListService.loadAll();
    expect(all.single.source, 'delete');
    expect(all.single.songs.map((s) => s.path), ['/m/a.mp3']);
  });

  test('pending 全取消整条移除', () async {
    final pending = await ExportListService.savePendingDelete([
      song('/m/a.mp3'),
    ]);
    await ExportListService.cancelPendingDelete(pending.id);
    expect(await ExportListService.loadAll(), isEmpty);
  });

  test('清单损坏：保存拒绝覆盖、隔离副本、原文保留', () async {
    await ExportListService.saveSongs([song('/m/a.mp3')]);
    final f = File('${base.path}/export_lists.json');
    f.writeAsStringSync('{corrupt');
    await expectLater(
      ExportListService.savePendingDelete([song('/m/b.mp3')]),
      throwsA(isA<ExportListCorruptException>()),
    );
    expect(f.readAsStringSync(), '{corrupt');
    final names = base.listSync().map((e) => e.path.split('/').last);
    expect(
      names.where((n) => n.startsWith('export_lists.corrupt-')),
      isNotEmpty,
    );
    // 界面读返回空不崩
    expect(await ExportListService.loadAll(), isEmpty);
  });

  test('同毫秒连续保存 id 不碰撞', () async {
    final a = await ExportListService.saveSongs([song('/m/a.mp3')]);
    final b = await ExportListService.saveSongs([song('/m/b.mp3')]);
    expect(a.id == b.id, isFalse);
    expect((await ExportListService.loadAll()).length, 2);
  });
}
