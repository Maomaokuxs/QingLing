import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/app_log.dart';
import 'package:song_dedup/services/cache_service.dart';
import 'package:song_dedup/services/diagnostics_service.dart';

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

  test('自由文本写入层脱敏', () {
    AppLog.warn(
      'fetch https://a.example.com/x?token=abc /storage/emulated/0/Music/a.mp3 token=xyz',
    );
    final text = File('${dir.path}/app.log').readAsStringSync();
    expect(text, isNot(contains('abc')));
    expect(text, isNot(contains('xyz')));
    expect(text, isNot(contains('/storage/')));
    expect(text, contains('a.example.com'));
  });

  test('单条限长与凭据清洗', () {
    AppLog.warn('Authorization: Bearer SECRETBEARER0 ${'x' * 5000}');
    final text = File('${dir.path}/app.log').readAsStringSync();
    expect(text, isNot(contains('SECRETBEARER0')));
    expect(text, contains('<truncated>'));
    expect(text.length, lessThan(4400));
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

  test('诊断文本不含歌曲路径', () {
    const history =
        '清聆扫描记录\n'
        '扫描时间：2026-12-25 19:00:00\n'
        '扫描范围：/storage/emulated/0/Music\n'
        '歌曲总数：3187\n'
        '重复组数：25\n'
        '[组 1] 某首歌\n'
        '  保留：某首歌（歌手，320kbps）\n'
        '    路径：/storage/emulated/0/Music/secret.mp3\n';
    final summary = DiagnosticsService.summarizeScanHistory(history);
    final text = DiagnosticsService.buildText(
      version: '0.2.2',
      buildId: 'abc1234',
      system: 'Android 16',
      logTail: AppLog.tail(),
      crashText: AppLog.crashText(),
      scanSummary: summary,
      cacheSizes: const {'scan_cache.json': 1024},
    );
    expect(text, contains('歌曲总数：3187'));
    expect(text, contains('应用版本：0.2.2'));
    expect(text, isNot(contains('/storage/')));
    expect(text, isNot(contains('secret.mp3')));
    expect(text, isNot(contains('某首歌')));
  });

  test('缓存映射裁剪淘汰最旧', () {
    final map = {for (var i = 0; i < 10; i++) 'k$i': i};
    final trimmed = CacheService.trimMap(map, 3);
    expect(trimmed.keys.toList(), ['k7', 'k8', 'k9']);
    expect(CacheService.trimMap(map, 20).length, 10);
  });

  test('#31/#32 歌曲名不落盘', () {
    AppLog.info(
      'play title=SecretSong artist=SecretArtist file=SecretSong.flac',
    );
    AppLog.event(
      'play',
      'start',
      fields: {'title': 'SecretSong2', 'song': 'SecretSong3'},
    );
    final text = File('${dir.path}/app.log').readAsStringSync();
    expect(text, isNot(contains('SecretSong')));
    expect(text, isNot(contains('SecretArtist')));
    AppLog.info('fail: My Secret Song Name.flac missing');
    AppLog.info('fail: "Another Secret Song.mp3" missing');
    final text2 = File('${dir.path}/app.log').readAsStringSync();
    expect(text2, isNot(contains('Secret Song')));
    expect(text2, isNot(contains('My Secret')));
    final sim = File('lib/services/similarity_service.dart').readAsStringSync();
    for (final line in sim.split('\n')) {
      if (line.contains('[song_dedup]')) {
        expect(line.contains('displayTitle'), isFalse, reason: line);
      }
    }
  });

  test('#31/#32 旧漏网与scan歌名不落盘', () {
    AppLog.info("group songs=[SecretOld@320kbps, OtherOld@128kbps]");
    AppLog.info("name=SecretName displayName=SecretDisp 歌名=SecretCn");
    AppLog.info("fail: 'Single Quoted Secret.mp3' content://media/external/audio/123");
    AppLog.info("path /mnt/media_rw/1234/SecretDir/song.flac");
    final text = File('${dir.path}/app.log').readAsStringSync();
    for (final w in ['SecretOld','OtherOld','SecretName','SecretDisp','SecretCn','Single Quoted','content://','SecretDir']) {
      expect(text, isNot(contains(w)), reason: w);
    }
    final scan = File('lib/services/scan_coordinator.dart').readAsStringSync();
    for (final line in scan.split('\n')) {
      if (line.contains('[song_dedup] group')) {
        expect(line.contains('displayName'), isFalse, reason: line);
      }
    }
    expect(scan.contains('displayName@'), isFalse);
    final ps = File('lib/services/online/plugin_store.dart').readAsStringSync();
    expect(ps.contains('请检查存储空间'), isFalse);
  });

  test('#31/#32 脱敏五形态种子', () {
    AppLog.info('Authorization: Bearer SECRETBEARER1 {"access_token":"SECRETACCESS1","refresh_token":"SECRETREFRESH1"}');
    AppLog.info('{"token":"SECRETJSON1","secret":"SECRETJSON2"}');
    AppLog.info('Cookie: session=SECRETCOOKIE1; theme=SECRETCOOKIE2');
    AppLog.info('Authorization: Basic SECRETBASIC1');
    AppLog.info('{"token":123456789,"secret":987654321}');
    AppLog.info('title=My Spaced Secret Song, artist=Spaced Artist Name');
    AppLog.info('open /storage/emulated/0/My Music Folder/notes.txt failed');
    AppLog.info('open /data/data/com.qingling.app/files/SecretSong.flac');
    AppLog.recordCrash('0.4.0', StateError('x' * 6000), StackTrace.current);
    final text = File('${dir.path}/app.log').readAsStringSync();
    for (final w in [
      'SECRETBEARER1',
      'SECRETJSON1','SECRETACCESS1','SECRETREFRESH1',
      'SECRETJSON2',
      'SECRETCOOKIE1',
      'SECRETCOOKIE2','SECRETBASIC1','123456789','987654321','Spaced Secret','My Music Folder',
      '/data/data/',
      'SecretSong',
    ]) {
      expect(text, isNot(contains(w)), reason: w);
    }
    final crash = AppLog.crashFile!.readAsStringSync();
    expect(crash.length, lessThanOrEqualTo(4096 + 20));
    expect(crash, contains('<truncated>'));
  });
}
