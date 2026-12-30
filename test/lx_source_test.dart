import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/js_shims.dart';
import 'package:song_dedup/services/online/lx_shims.dart';
import 'package:song_dedup/services/online/lx_source.dart';
import 'package:song_dedup/services/online/online_models.dart';
import 'package:song_dedup/services/online/plugin_host.dart';
import 'package:song_dedup/services/online/plugin_store.dart';

const lxScript = '''
/**
 * @name 测试落雪源
 * @description 一个测试脚本
 * @version 1.2.3
 * @author 测试作者
 * @homepage https://example.com
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => 'https://example.com/a.mp3');
send(EVENT_NAMES.inited, { sources: {} });
''';

const musicFreeScript = '''
module.exports = {
  platform: '测试曲库源',
  search: async () => ({ isEnd: true, data: [] }),
};
''';

void main() {
  group('落雪头注释解析', () {
    test('解析 @name 等字段', () {
      final info = parseLxHeader(lxScript);
      expect(info.name, '测试落雪源');
      expect(info.description, '一个测试脚本');
      expect(info.version, '1.2.3');
      expect(info.author, '测试作者');
      expect(info.homepage, 'https://example.com');
    });

    test('/*! 开头的头注释也能解析', () {
      final info = parseLxHeader(
        '/*!\n * @name 星海音乐源\n'
        ' * @version v3.2.23\n */\nconst {} = globalThis.lx;',
      );
      expect(info.name, '星海音乐源');
      expect(info.version, 'v3.2.23');
    });

    test('缺 @name 用文件名兜底', () {
      expect(lxNameOrFallback('', '/sdcard/Download/某音源 v1.js'), '某音源 v1');
      expect(lxNameOrFallback('  ', 'a/b/c.js'), 'c');
      expect(lxNameOrFallback('真名', '/x/y.js'), '真名');
      expect(lxNameOrFallback('', ''), '落雪源');
    });

    test('无块注释返回空', () {
      expect(parseLxHeader(musicFreeScript).name, isEmpty);
      expect(parseLxHeader('').name, isEmpty);
    });
  });

  group('插件类型识别', () {
    test('落雪脚本识别为 lx', () {
      expect(detectSourceKind(lxScript), SourceKind.lx);
      expect(
        detectSourceKind(
          "/** @name x */\nwindow.lx.on('request', async () => '');"
          "window.lx.send('inited', {});",
        ),
        SourceKind.lx,
      );
    });

    test('MusicFree 识别为 musicfree', () {
      expect(detectSourceKind(musicFreeScript), SourceKind.musicfree);
    });

    test('都不像返回 null', () {
      expect(detectSourceKind('console.log(1);'), isNull);
    });
  });

  group('inited 白名单过滤', () {
    test('只收官方平台、musicUrl 与协议音质', () {
      final filtered = filterLxInitedSources({
        'sources': {
          'wy': {
            'name': '网易云',
            'type': 'music',
            'actions': ['musicUrl'],
            'qualitys': ['128k', '320k', 'flac', 'bogus', '320k'],
          },
          'tx': {
            'type': 'music',
            'actions': ['musicUrl', 'lyric'],
            'qualitys': ['128k'],
          },
          'local': {
            'type': 'music',
            'actions': ['musicUrl', 'lyric', 'pic'],
            'qualitys': <String>[],
          },
          'xx': {
            'type': 'music',
            'actions': ['musicUrl'],
            'qualitys': ['128k'],
          },
          'kg': {
            'type': 'music',
            'actions': ['lyric'],
            'qualitys': ['128k'],
          },
          'kw': {
            'type': 'video',
            'actions': ['musicUrl'],
            'qualitys': ['128k'],
          },
        },
      });
      expect(filtered.keys, containsAll(['wy', 'tx', 'local']));
      expect(filtered.containsKey('xx'), isFalse);
      expect(filtered.containsKey('kg'), isFalse);
      expect(filtered.containsKey('kw'), isFalse);
      expect(filtered['wy'], ['128k', '320k', 'flac']);
      expect(filtered['local'], isEmpty);
    });

    test('坏数据返回空表', () {
      expect(filterLxInitedSources(null), isEmpty);
      expect(filterLxInitedSources({'sources': 'nope'}), isEmpty);
      expect(filterLxInitedSources({}), isEmpty);
    });
  });

  group('平台推断', () {
    test('插件名关键词', () {
      expect(inferLxPlatform(sourceName: '网易云音乐', raw: {}), 'wy');
      expect(inferLxPlatform(sourceName: 'QQ音乐', raw: {}), 'tx');
      expect(inferLxPlatform(sourceName: '腾讯音乐', raw: {}), 'tx');
      expect(inferLxPlatform(sourceName: '酷我', raw: {}), 'kw');
      expect(inferLxPlatform(sourceName: '酷狗音乐', raw: {}), 'kg');
      expect(inferLxPlatform(sourceName: '咪咕音乐', raw: {}), 'mg');
    });

    test('raw platform 字段优先于插件名', () {
      expect(
        inferLxPlatform(sourceName: '聚合源', raw: {'platform': 'netease'}),
        'wy',
      );
      expect(inferLxPlatform(sourceName: '网易云', raw: {'source': 'tx'}), 'tx');
    });

    test('hash 兜底酷狗，推断不出为 null', () {
      expect(inferLxPlatform(sourceName: '聚合源', raw: {'hash': 'ABC123'}), 'kg');
      expect(inferLxPlatform(sourceName: '聚合源', raw: {}), isNull);
      // 短代码只认整串，不误伤含字母的名字。
      expect(inferLxPlatform(sourceName: 'WyMusic', raw: {}), isNull);
    });
  });

  group('音质选择', () {
    test('优先 320k 其次 128k，不默认 flac', () {
      expect(pickLxQuality(['128k', '320k', 'flac', 'flac24bit']), '320k');
      expect(pickLxQuality(['128k', 'flac']), '128k');
      expect(pickLxQuality(['flac', 'flac24bit']), 'flac');
      expect(pickLxQuality([]), '128k');
    });
  });

  group('musicInfo 组装', () {
    test('协议字段齐全且 raw 私有字段透传', () {
      final info = buildLxMusicInfo(
        lxPlatform: 'kg',
        onlineId: '42',
        title: '歌名',
        artist: '歌手',
        album: '专辑',
        artworkUrl: 'https://img.example.com/a.jpg',
        durationMs: 213000,
        raw: {
          'id': 42,
          'title': '歌名',
          'artist': '歌手',
          'album': '专辑',
          'hash': 'ABC123',
          'albumId': 7,
          'strMediaMid': 'mid-1',
          'huge': 'x' * 5000,
        },
      );
      expect(info['songmid'], 42);
      expect(info['name'], '歌名');
      expect(info['singer'], '歌手');
      expect(info['albumName'], '专辑');
      expect(info['albumId'], 7);
      expect(info['interval'], '03:33');
      expect(info['img'], 'https://img.example.com/a.jpg');
      expect(info['hash'], 'ABC123');
      expect(info['strMediaMid'], 'mid-1');
      expect(info['source'], 'kg');
      expect(info.containsKey('huge'), isFalse);
    });

    test('songmid 优先 raw.songmid，interval 认原始字符串', () {
      final info = buildLxMusicInfo(
        lxPlatform: 'tx',
        onlineId: '9',
        title: 't',
        artist: 'a',
        album: '',
        artworkUrl: null,
        durationMs: 0,
        raw: {'id': '9', 'songmid': 'mid-9', 'interval': '04:05'},
      );
      expect(info['songmid'], 'mid-9');
      expect(info['interval'], '04:05');
      expect(info['img'], '');
    });
  });

  group('musicUrl 返回校验', () {
    test('http(s) 且长度合格才认', () {
      expect(
        validateLxMusicUrl('https://example.com/a.mp3'),
        'https://example.com/a.mp3',
      );
      expect(validateLxMusicUrl('http://example.com/a.mp3'), isNotNull);
      expect(validateLxMusicUrl('file:///etc/passwd'), isNull);
      expect(validateLxMusicUrl('not a url'), isNull);
      expect(validateLxMusicUrl(''), isNull);
      expect(validateLxMusicUrl(null), isNull);
      expect(validateLxMusicUrl(42), isNull);
      expect(validateLxMusicUrl('https://example.com/${'a' * 2048}'), isNull);
    });
  });

  group('模型类型与持久化', () {
    test('旧索引无 kind 默认 MusicFree', () {
      final meta = OnlineSourceMeta.fromJson({
        'id': 'src_1',
        'platform': '旧源',
        'fileName': 'src_1.js',
      });
      expect(meta.kind, SourceKind.musicfree);
      expect(meta.isLibrary, isTrue);
      expect(meta.lxSources, isEmpty);
    });

    test('落雪元数据往返保留 kind 与平台声明', () {
      final meta = OnlineSourceMeta.fromLx(
        id: 'src_2',
        fileName: 'src_2.js',
        name: '测试落雪源',
        version: '1.0',
        lxSources: {
          'wy': ['128k', '320k'],
          'tx': ['128k'],
        },
      );
      final restored = OnlineSourceMeta.fromJson(
        jsonDecode(jsonEncode(meta.toJson())) as Map<String, dynamic>,
      );
      expect(restored.kind, SourceKind.lx);
      expect(restored.isLx, isTrue);
      expect(restored.platform, '测试落雪源');
      expect(restored.lxSources['wy'], ['128k', '320k']);
      expect(restored.has(SourceCapability.mediaSource), isTrue);
      expect(restored.has(SourceCapability.search), isFalse);
    });
  });

  group('纯落雪入口逻辑', () {
    OnlineSourceMeta lx({bool enabled = true}) => OnlineSourceMeta.fromLx(
      id: 'lx1',
      fileName: 'lx1.js',
      name: '落雪源甲',
      lxSources: {
        'wy': ['320k'],
      },
    ).copyWith(enabled: enabled);
    OnlineSourceMeta mf() => OnlineSourceMeta.fromProbe(
      id: 'mf1',
      fileName: 'mf1.js',
      probe: {
        'platform': '曲库源',
        'methods': ['search'],
      },
    );

    test('只有落雪源时曲库列表为空、落雪列表非空', () {
      expect(librarySourcesOf([lx()]), isEmpty);
      expect(lxSourcesOf([lx()]).length, 1);
    });

    test('停用的不计入，混合时各归其类', () {
      expect(lxSourcesOf([lx(enabled: false)]), isEmpty);
      expect(librarySourcesOf([lx(), mf()]).single.platform, '曲库源');
      expect(lxSourcesOf([lx(), mf()]).single.platform, '落雪源甲');
    });
  });

  group('同名不同类型存储', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('ql_lx_test');
      PluginStore.testDir = tmp;
      PluginStore.instance.resetForTest();
    });

    tearDown(() async {
      PluginStore.testDir = null;
      PluginStore.instance.resetForTest();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('落雪与 MusicFree 同名互不替换，同类型同名替换', () async {
      final mf = OnlineSourceMeta.fromProbe(
        id: 'mf1',
        fileName: 'mf1.js',
        probe: {
          'platform': '同名源',
          'methods': ['search'],
        },
      );
      final lx = OnlineSourceMeta.fromLx(
        id: 'lx1',
        fileName: 'lx1.js',
        name: '同名源',
        lxSources: {
          'wy': ['320k'],
        },
      );
      await PluginStore.instance.save(mf, 'mf code');
      await PluginStore.instance.save(lx, 'lx code');
      expect(PluginStore.instance.sources.value.length, 2);

      final lx2 = OnlineSourceMeta.fromLx(
        id: 'lx2',
        fileName: 'lx2.js',
        name: '同名源',
        lxSources: {
          'wy': ['128k'],
        },
      );
      await PluginStore.instance.save(lx2, 'lx code v2');
      final sources = PluginStore.instance.sources.value;
      expect(sources.length, 2);
      expect(sources.where((s) => s.isLx).single.id, 'lx2');
      expect(sources.where((s) => s.isLibrary).single.id, 'mf1');
    });
  });

  group('宿主 zlib 向量', () {
    // 向量与 Node zlib.deflateSync('hello lx') 对照。
    const deflatedHex = '789ccb48cdc9c957c8a900000e1b0319';

    List<int> hexToBytes(String hex) => [
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ];

    test('deflate 出 zlib 格式，inflate 还原', () {
      final out = PluginHost.zlibTransform('deflate', utf8.encode('hello lx'));
      expect(
        out.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
        deflatedHex,
      );
      final back = PluginHost.zlibTransform('inflate', hexToBytes(deflatedHex));
      expect(utf8.decode(back), 'hello lx');
    });

    test('inflate 兼容 gzip 与 raw deflate', () {
      const gzipHex =
          '1f8b0800000000000203cb48cdc9c957c8a90000582ec85008000000';
      expect(
        utf8.decode(PluginHost.zlibTransform('inflate', hexToBytes(gzipHex))),
        'hello lx',
      );
      const rawHex = 'cb48cdc9c957c8a90000';
      expect(
        utf8.decode(PluginHost.zlibTransform('inflate', hexToBytes(rawHex))),
        'hello lx',
      );
    });

    test('未知操作抛错不假成功', () {
      expect(
        () => PluginHost.zlibTransform('brotli', [1, 2, 3]),
        throwsA(isA<OnlineException>()),
      );
    });
  });

  group('asciiEscapeJs', () {
    test('中文转 \\uXXXX 且纯 ASCII', () {
      final out = asciiEscapeJs("var s = '星海'; // 注释\n");
      expect(out.codeUnits.every((u) => u < 0x80), isTrue);
      expect(out, contains(r'\u661f\u6d77'));
      expect(out, contains(r'\u6ce8\u91ca'));
    });

    test('ASCII 原样、代理对逐码元转义', () {
      expect(asciiEscapeJs('abc123'), 'abc123');
      final out = asciiEscapeJs('𝄞');
      expect(out, r'\ud834\udd1e');
    });
  });

  group('垫片 QuickJS 兼容', () {
    test('全局 axios 与 require 同实例（不写 require 的插件可用）', () {
      expect(musicFreeShimJs, contains('g.axios = axiosModule;'));
      expect(musicFreeShimJs, contains("'axios': axiosModule"));
    });
    test('垫片不用 BigInt（设备 QuickJS 未编 BIGNUM）', () {
      // flutter_js_runtime 的 QuickJS 2020-11-08 无
      // CONFIG_BIGNUM：0n 字面量直接 SyntaxError，
      // 星海导入曾卡在垫片第 373 行。
      for (final shim in [musicFreeShimJs, lxShimJs]) {
        expect(shim.contains('BigInt('), isFalse);
        expect(RegExp(r'[0-9]n[^a-zA-Z0-9_]').hasMatch(shim), isFalse);
      }
    });
  });
}
