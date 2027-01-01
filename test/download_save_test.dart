import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/data_dir.dart';
import 'package:song_dedup/services/online/online_service.dart';

void main() {
  late Directory base;
  late LocalDataStore store;
  setUp(() async {
    base = await Directory.systemTemp.createTemp('download_save');
    store = LocalDataStore(Directory('${base.path}/data'));
    await store.ensureStructure();
  });
  tearDown(() async => base.delete(recursive: true));

  File tmpFile(String content) =>
      File('${base.path}/tmp_${DateTime.now().microsecondsSinceEpoch}.mp3')
        ..writeAsStringSync(content);

  test('同名不同内容加后缀，已有文件不动，返回实际落名', () async {
    final first = await OnlineService.saveDownloadedFile(
      store,
      '下载',
      '歌手 - 歌.mp3',
      tmpFile('AAAA'),
    );
    expect(first, '歌手 - 歌.mp3');
    final second = await OnlineService.saveDownloadedFile(
      store,
      '下载',
      '歌手 - 歌.mp3',
      tmpFile('BBBB'),
    );
    expect(second, '歌手 - 歌 (1).mp3');
    expect(File('${base.path}/data/下载/歌手 - 歌.mp3').readAsStringSync(), 'AAAA');
    expect(
      File('${base.path}/data/下载/歌手 - 歌 (1).mp3').readAsStringSync(),
      'BBBB',
    );
  });

  test('同名同内容复用，不重复存一份', () async {
    await OnlineService.saveDownloadedFile(
      store,
      '下载',
      'a.mp3',
      tmpFile('SAME'),
    );
    final again = await OnlineService.saveDownloadedFile(
      store,
      '下载',
      'a.mp3',
      tmpFile('SAME'),
    );
    expect(again, 'a.mp3');
    final names = Directory('${base.path}/data/下载')
        .listSync()
        .map((e) => e.path.split('/').last)
        .where((n) => n != '.nomedia');
    expect(names, ['a.mp3']);
  });
}
