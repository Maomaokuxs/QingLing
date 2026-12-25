import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/app_log.dart';

void main() {
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('qingling_log_test');
    AppLog.initWithDir(dir, limit: 2048);
  });
  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('日志分级落盘', () {
    AppLog.info('hello');
    AppLog.warn('careful', 'oops');
    AppLog.error('bad', 'err');
    final text = File('${dir.path}/app.log').readAsStringSync();
    expect(text, contains('[INFO] hello'));
    expect(text, contains('[WARN] careful: oops'));
    expect(text, contains('[ERROR] bad: err'));
  });

  test('日志滚动不超上限且保留最新', () {
    for (var i = 0; i < 200; i++) {
      AppLog.info('line-$i ${'x' * 40}');
    }
    final f = File('${dir.path}/app.log');
    expect(f.lengthSync(), lessThanOrEqualTo(2048));
    expect(f.readAsStringSync(), contains('line-199'));
  });

  test('崩溃落盘含版本时间堆栈', () {
    AppLog.recordCrash('0.2.2', StateError('boom'), StackTrace.current);
    final text = AppLog.crashText();
    expect(text, contains('版本：0.2.2'));
    expect(text, contains('boom'));
    expect(text, contains('堆栈'));
  });

}
