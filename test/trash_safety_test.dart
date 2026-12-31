import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/trash_service.dart';

void main() {
  late Directory base;
  late Directory musicDir;
  late Directory dataDir;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('trash_safety');
    musicDir = Directory('${base.path}/music')..createSync();
    dataDir = Directory('${base.path}/data');
    TrashService.testTrashDir = () async => dataDir;
  });

  tearDown(() async {
    TrashService.testTrashDir = null;
    // 恢复权限以便清理
    await Process.run('chmod', ['-R', 'u+w', base.path]);
    if (await base.exists()) await base.delete(recursive: true);
  });

  File mkSong(String name, {String content = 'audio'}) {
    final f = File('${musicDir.path}/$name');
    f.writeAsStringSync(content * 100);
    return f;
  }

  Directory trashDir() => Directory('${dataDir.path}/回收站');

  test('记录带身份与内容哈希', () async {
    final a = mkSong('a.mp3');
    final records = await TrashService.moveToTrash([a.path]);
    expect(records.length, 1);
    expect(records.first.mtimeMs, greaterThan(0));
    expect(records.first.contentHash.length, 64);
  });

  test('日志损坏：拒绝移入与清扫，隔离副本，原文件与备份都不动', () async {
    final a = mkSong('a.mp3');
    final records = await TrashService.moveToTrash([a.path]);
    expect(records.length, 1);
    a.deleteSync(); // 模拟原文件已删，回收站是唯一副本
    final logFile = File('${trashDir().path}/trash_log.json');
    logFile.writeAsStringSync('{corrupt');
    // 清扫绝不能删无记录备份
    expect(await TrashService.sweepOrphans(), 0);
    expect(
      File('${trashDir().path}/${records.first.trashName}').existsSync(),
      isTrue,
    );
    // 新移入被拒绝，返回空表示原文件不能删
    final b = mkSong('b.mp3');
    expect(await TrashService.moveToTrash([b.path]), isEmpty);
    expect(b.existsSync(), isTrue);
    // 隔离副本已生成，损坏日志原样保留
    final names = trashDir().listSync().map((e) => e.path.split('/').last);
    expect(names.where((n) => n.startsWith('trash_log.corrupt-')), isNotEmpty);
    expect(logFile.readAsStringSync(), '{corrupt');
  });

  test('pending 对账：崩溃留下的副本收编进日志不清扫', () async {
    final a = mkSong('a.mp3', content: 'PENDING');
    // 手工模拟崩溃现场：副本+pending 在，日志没有记录
    await trashDir().create(recursive: true);
    final copy = File('${trashDir().path}/111_0_a.mp3');
    copy.writeAsBytesSync(a.readAsBytesSync());
    File('${trashDir().path}/trash_pending.json').writeAsStringSync(
      jsonEncode({
        'version': 1,
        'records': [
          {
            'originalPath': a.path,
            'trashPath': '111_0_a.mp3',
            'size': a.lengthSync(),
            'name': 'a.mp3',
            'time': DateTime.now().toIso8601String(),
            'batchId': 'crash',
          },
        ],
      }),
    );
    await TrashService.sweepOrphans();
    expect(copy.existsSync(), isTrue);
    final log = await TrashService.loadLog();
    expect(log.map((r) => r.trashName), contains('111_0_a.mp3'));
  });

  test('恢复不覆盖：目标已有不同内容改名落盘', () async {
    final a = mkSong('a.mp3', content: 'ORIGINAL');
    final records = await TrashService.moveToTrash([a.path]);
    a.writeAsStringSync('REPLACED' * 100); // 原路径已有新文件
    final result = await TrashService.restoreOneDetailed(records.first);
    expect(result.ok, isTrue);
    expect(result.renamed, isTrue);
    expect(a.readAsStringSync(), contains('REPLACED'));
    expect(File(result.restoredPath!).readAsStringSync(), contains('ORIGINAL'));
    expect(await TrashService.loadLog(), isEmpty);
  });

  test('恢复目标已有同内容：视为已恢复并清理副本', () async {
    final a = mkSong('a.mp3', content: 'SAME');
    final records = await TrashService.moveToTrash([a.path]);
    // 原文件还在且内容相同（删除被取消后点恢复）
    final result = await TrashService.restoreOneDetailed(records.first);
    expect(result.ok, isTrue);
    expect(result.renamed, isFalse);
    expect(result.restoredPath, a.path);
    expect(await TrashService.loadLog(), isEmpty);
  });

  test('恢复目标是符号链接：不跟随，改名落盘', () async {
    final a = mkSong('a.mp3', content: 'REAL');
    final records = await TrashService.moveToTrash([a.path]);
    a.deleteSync();
    final victim = File('${base.path}/victim.mp3')..writeAsStringSync('keep');
    await Link(a.path).create(victim.path);
    final result = await TrashService.restoreOneDetailed(records.first);
    expect(result.ok, isTrue);
    expect(result.renamed, isTrue);
    expect(victim.readAsStringSync(), 'keep');
    expect(File(result.restoredPath!).readAsStringSync(), contains('REAL'));
  });

  test('数据目录内的文件拒绝移入回收站', () async {
    await trashDir().create(recursive: true);
    final inside = File('${trashDir().path}/already.mp3')
      ..writeAsStringSync('x' * 100);
    expect(await TrashService.moveToTrash([inside.path]), isEmpty);
    expect(inside.existsSync(), isTrue);
  });

  test('目录与符号链接不备份', () async {
    final a = mkSong('a.mp3');
    final link = Link('${musicDir.path}/link.mp3');
    await link.create(a.path);
    expect(await TrashService.moveToTrash([musicDir.path, link.path]), isEmpty);
  });
}
