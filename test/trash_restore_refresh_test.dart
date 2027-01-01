import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/trash_service.dart';

// 恢复后曲库刷新契约：回收站/清单详情恢复成功必须触发
// onRestored 并明示状态，入口必须接线。点按真实 IO 在
// testWidgets fake async 下会死锁（2027-01-01 实证挂死），
// 故用源码契约 + 服务层恢复真测钉住。
void main() {
  test('恢复刷新接线契约', () {
    final trash = File('lib/screens/trash_screen.dart').readAsStringSync();
    final detail = File(
      'lib/screens/export_list_detail_screen.dart',
    ).readAsStringSync();
    final home = File('lib/screens/home_screen.dart').readAsStringSync();
    final shell = File('lib/screens/prism_shell.dart').readAsStringSync();
    for (final src in [trash, detail]) {
      expect(src, contains('onRestored'));
      expect(src, contains('正在刷新曲库'));
      expect(src, contains('回曲库下拉刷新后可见'));
    }
    expect(trash, contains('onRestored: widget.onRestored'));
    expect(home, contains('onRestored:'));
    expect(shell, contains('onRestored:'));
  });

  test('服务层恢复成功且文件回原位', () async {
    final base = await Directory.systemTemp.createTemp('trash_restore');
    addTearDown(() async {
      TrashService.testTrashDir = null;
      if (await base.exists()) await base.delete(recursive: true);
    });
    TrashService.testTrashDir = () async => Directory('${base.path}/data');
    final music = Directory('${base.path}/music')..createSync(recursive: true);
    final original = File('${music.path}/a.mp3')
      ..writeAsStringSync('audio' * 200);
    await TrashService.moveToTrash([original.path]);
    original.deleteSync();
    final records = await TrashService.loadLog();
    expect(records, hasLength(1));
    final result = await TrashService.restoreOneDetailed(records.single);
    expect(result.ok, isTrue);
    expect(original.existsSync(), isTrue);
  });
}
