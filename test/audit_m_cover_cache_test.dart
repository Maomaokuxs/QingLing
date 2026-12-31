import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/online_service.dart';

Uint8List img(List<int> magic, int size) {
  final b = Uint8List(size);
  b.setRange(0, magic.length, magic);
  return b;
}

void main() {
  test('M24 图片魔数校验', () {
    expect(
      OnlineService.isValidCoverImage(img([0xFF, 0xD8, 0xFF, 0xE0], 100)),
      isTrue,
    );
    expect(
      OnlineService.isValidCoverImage(
        img([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], 100),
      ),
      isTrue,
    );
    final webp = img('RIFF'.codeUnits, 100);
    webp.setRange(8, 12, 'WEBP'.codeUnits);
    expect(OnlineService.isValidCoverImage(webp), isTrue);
    expect(
      OnlineService.isValidCoverImage(
        Uint8List.fromList('<html>404</html> padding'.codeUnits),
      ),
      isFalse,
    );
    expect(OnlineService.isValidCoverImage(Uint8List(4)), isFalse);
  });

  test('M24 磁盘超上限按最旧淘汰到 90%', () async {
    final dir = await Directory.systemTemp.createTemp('cover_prune');
    addTearDown(() => dir.delete(recursive: true));
    // 6 x 10MB = 60MB > 50MB 上限
    for (var i = 0; i < 6; i++) {
      final f = File('${dir.path}/c$i');
      await f.writeAsBytes(Uint8List(10 * 1024 * 1024));
      await f.setLastModified(DateTime(2026, 1, 1).add(Duration(days: i)));
    }
    final deleted = await OnlineService.pruneCoverDisk(dir);
    expect(deleted, greaterThanOrEqualTo(2));
    expect(await File('${dir.path}/c0').exists(), isFalse);
    expect(await File('${dir.path}/c5').exists(), isTrue);
    var total = 0;
    await for (final e in dir.list()) {
      if (e is File) total += await e.length();
    }
    expect(total, lessThanOrEqualTo(OnlineService.maxCoverDiskBytes));
  });
}
