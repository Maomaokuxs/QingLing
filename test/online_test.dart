import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/models/song_file.dart';
import 'package:song_dedup/services/lyrics_service.dart';
import 'package:song_dedup/services/online/link_platform.dart';
import 'package:song_dedup/services/online/online_models.dart';
import 'package:song_dedup/services/online/online_service.dart';
import 'package:song_dedup/services/online/plugin_store.dart';
import 'package:song_dedup/services/player_service.dart';
import 'package:song_dedup/services/playlist_service.dart';

SongFile localSong(String title, String artist) => SongFile(
  id: title.hashCode.abs(),
  path: '/music/$title.mp3',
  displayName: '$title.mp3',
  title: title,
  artist: artist,
  album: '专辑',
  durationMs: 180000,
  sizeBytes: 5000000,
  extension: 'mp3',
);

void main() {
  group('链接平台识别', () {
    test('分享文字里抽链接并判平台', () {
      final r = detectLinkPlatform(
        '分享歌单【夜跑】https://music.163.com/playlist?id=123 一起来听',
      );
      expect(r?.platform, LinkPlatform.netease);
      expect(r?.url, 'https://music.163.com/playlist?id=123');
    });

    test('各平台域名', () {
      expect(
        detectLinkPlatform('https://y.qq.com/n/ryqq/playlist/1')?.platform,
        LinkPlatform.qq,
      );
      expect(
        detectLinkPlatform('https://www.kuwo.cn/playlist_detail/1')?.platform,
        LinkPlatform.kuwo,
      );
      expect(
        detectLinkPlatform(
          'https://www.kugou.com/yy/special/single/1.html',
        )?.platform,
        LinkPlatform.kugou,
      );
      expect(
        detectLinkPlatform(
          'https://music.migu.cn/v3/music/playlist/1',
        )?.platform,
        LinkPlatform.migu,
      );
    });

    test('无链接或不认识的域名返回 null', () {
      expect(detectLinkPlatform('没有链接'), isNull);
      expect(detectLinkPlatform('https://example.com/playlist/1'), isNull);
    });

    test('插件名匹配', () {
      expect(LinkPlatform.netease.matchesPluginName('网易云音乐'), isTrue);
      expect(LinkPlatform.qq.matchesPluginName('QQ音乐'), isTrue);
      expect(LinkPlatform.qq.matchesPluginName('酷我音乐'), isFalse);
    });
  });

  group('统一模型映射', () {
    test('媒体项映射，扩展字段整项保留', () {
      final song = OnlineSong.fromRaw(
        {
          'id': 42,
          'title': '歌名',
          'artist': '歌手',
          'album': '专辑',
          'artwork': 'https://img.example.com/a.jpg',
          'duration': 213,
          'customField': '插件私有',
        },
        sourceId: 'src_1',
        sourceName: '测试源',
      );
      expect(song, isNotNull);
      expect(song!.onlineId, '42');
      expect(song.durationMs, 213000);
      expect(song.path, 'online://src_1/42');
      expect(song.raw['customField'], '插件私有');
      final file = song.toSongFile();
      expect(file.isOnline, isTrue);
      expect(jsonDecode(file.rawJson!)['customField'], '插件私有');
    });

    test('缺 id 跳过，坏 artwork 丢弃，毫秒时长识别', () {
      expect(
        OnlineSong.fromRaw({'title': '无 id'}, sourceId: 's', sourceName: '源'),
        isNull,
      );
      final song = OnlineSong.fromRaw(
        {
          'id': 'x',
          'title': '歌',
          'artwork': 'file:///etc/passwd',
          'duration': 213000,
        },
        sourceId: 's',
        sourceName: '源',
      );
      expect(song!.artworkUrl, isNull);
      expect(song.durationMs, 213000);
    });

    test('歌单映射与播放量', () {
      final sheet = OnlinePlaylist.fromRaw(
        {
          'id': 'pl1',
          'title': '推荐歌单',
          'artwork': 'https://img.example.com/p.jpg',
          'playCount': '1.2亿',
          'worksNum': 35,
        },
        sourceId: 's',
        sourceName: '源',
      );
      expect(sheet!.playCount, 120000000);
      expect(sheet.songCount, 35);
      expect(formatPlayCount(120000000), '1.2亿');
      expect(formatPlayCount(34500), '3.5万');
      expect(formatPlayCount(999), '999');
      expect(parsePlayCount('12,345'), 12345);
      expect(parsePlayCount('abc'), isNull);
    });

    test('插件探针元数据：能力与用户变量', () {
      final meta = OnlineSourceMeta.fromProbe(
        id: 'src_1',
        fileName: 'src_1.js',
        probe: {
          'platform': '测试源',
          'version': '1.0.0',
          'author': '作者',
          'methods': ['search', 'getMediaSource', 'importMusicSheet'],
          'userVariables': [
            {'key': 'token', 'name': '令牌', 'hint': '填这里'},
          ],
        },
      );
      expect(meta.has(SourceCapability.search), isTrue);
      expect(meta.has(SourceCapability.mediaSource), isTrue);
      expect(meta.has(SourceCapability.lyric), isFalse);
      expect(meta.userVariables.single.key, 'token');
      expect(
        () => OnlineSourceMeta.fromProbe(
          id: 'x',
          fileName: 'x.js',
          probe: {'methods': []},
        ),
        throwsFormatException,
      );
    });
  });

  group('在线歌曲序列化兼容', () {
    test('SongFile 在线字段往返，旧 JSON 无在线字段照常读', () {
      final online = OnlineSong.fromRaw(
        {'id': '9', 'title': '歌', 'artist': '歌手', 'duration': 100},
        sourceId: 'src_1',
        sourceName: '测试源',
      )!.toSongFile();
      final restored = SongFile.fromJson(
        jsonDecode(jsonEncode(online.toJson())) as Map<String, dynamic>,
      );
      expect(restored.isOnline, isTrue);
      expect(restored.sourceId, 'src_1');
      expect(restored.onlineId, '9');
      expect(restored.existsSync(), isTrue);

      final old = SongFile.fromJson({
        'id': 1,
        'path': '/music/a.mp3',
        'displayName': 'a.mp3',
        'title': 'a',
        'artist': '',
        'album': '',
        'durationMs': 1000,
        'sizeBytes': 100,
        'extension': 'mp3',
      });
      expect(old.isOnline, isFalse);
    });

    test('播放状态含在线歌可解码恢复', () {
      final online = OnlineSong.fromRaw(
        {'id': '9', 'title': '歌', 'duration': 100},
        sourceId: 'src_1',
        sourceName: '测试源',
      )!.toSongFile();
      final encoded = jsonEncode(
        PlayerService.encodePlaybackState(
          queue: [localSong('本地歌', '歌手'), online],
          index: 1,
          position: const Duration(seconds: 5),
          mode: PlayMode.sequential,
        ),
      );
      final decoded = PlayerService.decodePlaybackState(encoded);
      expect(decoded, isNotNull);
      expect(decoded!.queue.length, 2);
      expect(decoded.queue[1].isOnline, isTrue);
      expect(decoded.index, 1);
    });

    test('歌单条目在线快照往返，旧条目照常读', () {
      final online = OnlineSong.fromRaw(
        {'id': '9', 'title': '歌', 'artist': '歌手', 'duration': 100},
        sourceId: 'src_1',
        sourceName: '测试源',
      )!.toSongFile();
      final entry = PlaylistEntry.fromSong(online);
      expect(entry.isOnline, isTrue);
      final restored = PlaylistEntry.fromJson(
        jsonDecode(jsonEncode(entry.toJson())) as Map<String, dynamic>,
      );
      expect(restored.isOnline, isTrue);
      expect(restored.toSongFile().isOnline, isTrue);
      expect(restored.toSongFile().rawJson, entry.rawJson);

      final old = PlaylistEntry.fromJson({'path': '/music/a.mp3'});
      expect(old.isOnline, isFalse);
    });
  });

  group('插件存储与入口显隐', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('ql_online_test');
      PluginStore.testDir = tmp;
      PluginStore.instance.resetForTest();
    });

    tearDown(() async {
      PluginStore.testDir = null;
      PluginStore.instance.resetForTest();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('没导入无入口，导入出现，删光消失', () async {
      await PluginStore.instance.load();
      expect(OnlineService.hasAnySource, isFalse);

      final meta = OnlineSourceMeta.fromProbe(
        id: 'src_1',
        fileName: 'src_1.js',
        probe: {
          'platform': '测试源',
          'methods': ['search'],
        },
      );
      await PluginStore.instance.save(meta, 'module.exports = {};');
      expect(OnlineService.hasAnySource, isTrue);
      expect(OnlineService.enabledSources.length, 1);

      await PluginStore.instance.setEnabled('src_1', false);
      expect(OnlineService.hasAnySource, isTrue);
      expect(OnlineService.enabledSources, isEmpty);

      await PluginStore.instance.delete('src_1');
      expect(OnlineService.hasAnySource, isFalse);
    });

    test('索引损坏与真空区分：loadIssue 有提示', () async {
      final dir = Directory('${tmp.path}/plugins');
      await dir.create(recursive: true);
      await File('${dir.path}/index.json').writeAsString('not json');
      await PluginStore.instance.load();
      expect(PluginStore.instance.sources.value, isEmpty);
      expect(PluginStore.instance.loadIssue.value, isNotNull);
    });

    test('插件文件丢失计数提示，不静默消失', () async {
      final meta = OnlineSourceMeta.fromProbe(
        id: 'src_1',
        fileName: 'src_1.js',
        probe: {
          'platform': '测试源',
          'methods': ['search'],
        },
      );
      await PluginStore.instance.save(meta, 'code');
      await File('${tmp.path}/plugins/src_1.js').delete();
      await PluginStore.instance.load();
      expect(PluginStore.instance.sources.value, isEmpty);
      expect(PluginStore.instance.loadIssue.value, contains('文件丢失'));
    });

    test('索引写不进去时导入回滚并抛错，不留半成品', () async {
      final dir = Directory('${tmp.path}/plugins');
      await dir.create(recursive: true);
      // index.json 占成目录，写入必失败。
      await Directory('${dir.path}/index.json').create();
      final meta = OnlineSourceMeta.fromProbe(
        id: 'src_1',
        fileName: 'src_1.js',
        probe: {
          'platform': '测试源',
          'methods': ['search'],
        },
      );
      await expectLater(
        PluginStore.instance.save(meta, 'code'),
        throwsA(isA<OnlineException>()),
      );
      expect(PluginStore.instance.sources.value, isEmpty);
      expect(PluginStore.instance.saveIssue.value, isNotNull);
      expect(await File('${dir.path}/src_1.js').exists(), isFalse);
    });

    test('同 platform 再导入视为更新替换不堆重复', () async {
      OnlineSourceMeta meta(String id) => OnlineSourceMeta.fromProbe(
        id: id,
        fileName: '$id.js',
        probe: {
          'platform': '测试源',
          'methods': ['search'],
        },
      );
      final first = await PluginStore.instance.save(meta('src_1'), 'code1');
      expect(first.replaced, isNull);
      final second = await PluginStore.instance.save(meta('src_2'), 'code2');
      expect(second.replaced?.id, 'src_1');
      expect(PluginStore.instance.sources.value.length, 1);
      expect(PluginStore.instance.sources.value.single.id, 'src_2');
    });
  });

  group('本地对齐与译文合并', () {
    test('歌名+歌手对上本地文件，其余为 null', () {
      final library = [localSong('晴天', '周杰伦'), localSong('夜曲', '周杰伦')];
      final songs = [
        OnlineSong.fromRaw(
          {'id': '1', 'title': '晴天', 'artist': '周杰伦'},
          sourceId: 's',
          sourceName: '源',
        )!,
        OnlineSong.fromRaw(
          {'id': '2', 'title': '不存在的歌', 'artist': '某人'},
          sourceId: 's',
          sourceName: '源',
        )!,
      ];
      final matches = OnlineService.matchLocal(songs, library);
      expect(matches[0]?.path, '/music/晴天.mp3');
      expect(matches[1], isNull);
    });

    test('译文按时间戳并入 subs', () {
      final lines = LyricsService.parseLyrics(
        '[00:01.00]hello\n[00:05.00]world',
      );
      final translation = LyricsService.parseLyrics(
        '[00:01.00]你好\n[00:05.20]世界',
      );
      final merged = LyricsService.mergeTranslation(lines, translation);
      expect(merged[0].subs, contains('你好'));
      expect(merged[1].subs, contains('世界'));
    });
  });

  test('批量导入汇总：成功失败分开列原因', () {
    final text = summarizePluginImports(const [
      PluginImportOutcome(fileName: 'a.js', importedName: '源甲'),
      PluginImportOutcome(fileName: 'b.js', error: '无法识别'),
      PluginImportOutcome(fileName: 'c.js', importedName: '源乙'),
    ]);
    expect(text, contains('成功导入 2 个'));
    expect(text, contains('失败 1 个'));
    expect(text, contains('b.js：无法识别'));
  });

  group('直链 https 升级', () {
    test('http 直链只改 scheme，path/query 签名原样', () {
      final up = upgradeMediaUrl(
        'http://cdn.example.com/a/b.mp3?sign=AbC%2F123&exp=99',
      );
      expect(up.upgraded, isTrue);
      expect(up.url, 'https://cdn.example.com/a/b.mp3?sign=AbC%2F123&exp=99');
    });

    test('默认 80 端口去掉，非 80 端口不升', () {
      expect(
        upgradeMediaUrl('http://cdn.example.com:80/a.mp3').url,
        'https://cdn.example.com/a.mp3',
      );
      final custom = upgradeMediaUrl('http://cdn.example.com:8080/a.mp3');
      expect(custom.upgraded, isFalse);
      expect(custom.url, 'http://cdn.example.com:8080/a.mp3');
    });

    test('https/IP/localhost/相对链接不升', () {
      for (final u in [
        'https://cdn.example.com/a.mp3',
        'http://192.168.1.2/a.mp3',
        'http://localhost/a.mp3',
        'http://nas.local/a.mp3',
        '/a.mp3',
      ]) {
        final up = upgradeMediaUrl(u);
        expect(up.upgraded, isFalse, reason: u);
        expect(up.url, u);
      }
    });

    test('还原 http 只改 scheme', () {
      expect(
        downgradeMediaUrl('https://cdn.example.com/a.mp3?x=1'),
        'http://cdn.example.com/a.mp3?x=1',
      );
      expect(
        downgradeMediaUrl('http://cdn.example.com/a.mp3'),
        'http://cdn.example.com/a.mp3',
      );
    });
  });

  group('下载段', () {
    test('http 明文直链可下载，进度与字节数正确', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final payload = List<int>.filled(100000, 7);
      server.listen((req) {
        req.response.headers.contentType = ContentType('audio', 'mpeg');
        req.response.contentLength = payload.length;
        req.response.add(payload);
        req.response.close();
      });
      final dir = await Directory.systemTemp.createTemp('ql_dl_test');
      try {
        final file = File('${dir.path}/a.mp3');
        var lastReceived = 0;
        var lastTotal = 0;
        final bytes = await OnlineService.fetchToFile(
          Uri.parse('http://127.0.0.1:${server.port}/a.mp3'),
          null,
          file,
          onProgress: (received, total) {
            lastReceived = received;
            lastTotal = total;
          },
          allowLoopbackForTest: true,
        );
        expect(bytes, payload.length);
        expect(await file.length(), payload.length);
        expect(lastReceived, payload.length);
        expect(lastTotal, payload.length);
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });

    test('空内容与 HTTP 错误判失败', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {
        if (req.uri.path == '/empty') {
          req.response.close();
        } else {
          req.response.statusCode = 403;
          req.response.close();
        }
      });
      final dir = await Directory.systemTemp.createTemp('ql_dl_test');
      try {
        await expectLater(
          OnlineService.fetchToFile(
            Uri.parse('http://127.0.0.1:${server.port}/empty'),
            null,
            File('${dir.path}/e.mp3'),
            allowLoopbackForTest: true,
          ),
          throwsA(isA<OnlineException>()),
        );
        await expectLater(
          OnlineService.fetchToFile(
            Uri.parse('http://127.0.0.1:${server.port}/no'),
            null,
            File('${dir.path}/n.mp3'),
            allowLoopbackForTest: true,
          ),
          throwsA(isA<OnlineException>()),
        );
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });
  });

  group('插件原话分类与健康页清洗', () {
    test('原话按类换人话，不带链接令牌堆栈', () {
      expect(
        pluginFailureText(
          'Error: timeout at https://x.example/?token=abc',
          '兜底',
        ),
        '音源响应超时，请稍后再试',
      );
      expect(pluginFailureText('HTTP 503 backend', '兜底'), '音源服务暂时不可用，请稍后再试');
      expect(
        pluginFailureText('TypeError: x is not a function', '兜底'),
        '音源脚本出错，可能已失效，请更新或换一个音源',
      );
      expect(pluginFailureText('某种没见过的说法', '兜底文案'), '兜底文案');
    });

    test('健康页旧原话清洗，人话保留', () {
      expect(
        cleanPluginErrorForDisplay('boom https://x.example/?token=abc'),
        '音源调用失败，详情见诊断导出',
      );
      expect(cleanPluginErrorForDisplay('后端 503'), '音源服务暂时不可用，请稍后再试');
      expect(cleanPluginErrorForDisplay('音源「某源」响应超时'), '音源「某源」响应超时');
      expect(cleanPluginErrorForDisplay(''), '');
    });
  });
}
