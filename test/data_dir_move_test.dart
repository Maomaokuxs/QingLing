import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/data_dir.dart';

class _ListFailStore extends LocalDataStore {
  _ListFailStore(super.root);
  @override
  Future<List<DataEntry>> list(String sub) async =>
      throw const FileSystemException('cannot list');
}

void main() {
  late Directory base;
  late Directory fromRoot;
  late Directory toRoot;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('data_dir_move');
    fromRoot = Directory('${base.path}/from');
    toRoot = Directory('${base.path}/to');
  });
  tearDown(() async => base.delete(recursive: true));

  Future<void> plant(
    Directory root,
    String sub,
    String name,
    String content,
  ) async {
    final f = File('${root.path}/$sub/$name');
    await f.create(recursive: true);
    await f.writeAsString(content);
  }

  test('同大小不同内容冲突改名，两份都保留、旧文件删掉', () async {
    await plant(fromRoot, '回收站', '1_a.mp3', 'AAAA');
    await plant(toRoot, '回收站', '1_a.mp3', 'BBBB'); // 同大小异内容
    final ok = await DataDir.moveBetweenStores(
      LocalDataStore(fromRoot),
      LocalDataStore(toRoot),
    );
    expect(ok, isTrue);
    expect(File('${fromRoot.path}/回收站/1_a.mp3').existsSync(), isFalse);
    expect(File('${toRoot.path}/回收站/1_a.mp3').readAsStringSync(), 'BBBB');
    final names = Directory(
      '${toRoot.path}/回收站',
    ).listSync().map((e) => e.path.split('/').last).toList();
    final conflict = names.firstWhere((n) => n.contains('搬移冲突'));
    expect(File('${toRoot.path}/回收站/$conflict').readAsStringSync(), 'AAAA');
  });

  test('回收站日志冲突合并记录不改名', () async {
    Map<String, dynamic> rec(String name, String time) => {
      'originalPath': '/m/$name',
      'trashPath': name,
      'size': 4,
      'name': name,
      'time': time,
      'batchId': 'b',
    };
    await plant(
      fromRoot,
      '回收站',
      'trash_log.json',
      encodeTrashLog([rec('1_a.mp3', '2026-12-25T00:00:00.000')]),
    );
    await plant(
      toRoot,
      '回收站',
      'trash_log.json',
      encodeTrashLog([rec('2_b.mp3', '2026-12-26T00:00:00.000')]),
    );
    final ok = await DataDir.moveBetweenStores(
      LocalDataStore(fromRoot),
      LocalDataStore(toRoot),
    );
    expect(ok, isTrue);
    final merged = parseTrashLog(
      File('${toRoot.path}/回收站/trash_log.json').readAsStringSync(),
    );
    expect(merged.length, 2);
  });

  test('列目录失败整体中止，旧文件保留、journal 留痕', () async {
    await plant(fromRoot, '回收站', '1_a.mp3', 'AAAA');
    final ok = await DataDir.moveBetweenStores(
      _ListFailStore(fromRoot),
      LocalDataStore(toRoot),
    );
    expect(ok, isFalse);
    expect(File('${fromRoot.path}/回收站/1_a.mp3').existsSync(), isTrue);
    final journalNames = Directory('${toRoot.path}/清单')
        .listSync()
        .map((e) => e.path.split('/').last)
        .where((n) => n.startsWith('.move-journal-'));
    expect(journalNames, isNotEmpty);
    final journal = jsonDecode(
      File('${toRoot.path}/清单/${journalNames.first}').readAsStringSync(),
    );
    expect((journal['state'] as String).startsWith('failed'), isTrue);
  });

  test('同内容已存在跳过并删旧，成功不留 journal', () async {
    await plant(fromRoot, '备份', 'b.json', '{"x":1}');
    await plant(toRoot, '备份', 'b.json', '{"x":1}');
    final ok = await DataDir.moveBetweenStores(
      LocalDataStore(fromRoot),
      LocalDataStore(toRoot),
    );
    expect(ok, isTrue);
    expect(File('${fromRoot.path}/备份/b.json').existsSync(), isFalse);
    final names = Directory(
      '${toRoot.path}/清单',
    ).listSync().map((e) => e.path.split('/').last);
    expect(names.where((n) => n.startsWith('.move-journal-')), isEmpty);
  });
}
