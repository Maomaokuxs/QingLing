import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String read(String p) => File(p).readAsStringSync();
Iterable<File> dartFiles(String dir) =>
    Directory(dir).listSync(recursive: true).whereType<File>().where(
      (f) => f.path.endsWith('.dart'),
    );

void main() {
  test('不变量：提示不透传原始异常', () {
    for (final f in dartFiles('lib/screens')) {
      final s = f.readAsStringSync();
      expect(
        RegExp(r"qSnack\(context, '[^']*\$e").hasMatch(s),
        isFalse,
        reason: '${f.path} 原始异常直出',
      );
    }
  });

  test('不变量：扩展运行时不传原生库不支持的堆上限', () {
    for (final f in dartFiles('lib')) {
      expect(
        f.readAsStringSync().contains('memoryLimit:'),
        isFalse,
        reason: f.path,
      );
    }
  });

  test('不变量：歌词解码保留换行、日志写入层脱敏', () {
    expect(
      read('lib/services/online/platform_search.dart'),
      contains('keepNewlines: true'),
    );
    final log = read('lib/services/app_log.dart');
    expect(log, contains('static String sanitize'));
    expect(log, contains('sanitize(rawMsg)'));
  });

  test('不变量：用户文案无技术词直链/运行时已终止', () {
    for (final f in dartFiles('lib')) {
      final s = f.readAsStringSync();
      for (final line in s.split('\n')) {
        if (line.trimLeft().startsWith('//')) continue;
        expect(line.contains('直链地址'), isFalse, reason: f.path);
        expect(line.contains('运行时已终止'), isFalse, reason: f.path);
      }
    }
  });
}
