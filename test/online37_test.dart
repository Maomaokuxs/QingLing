import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/online_models.dart';
import 'package:song_dedup/services/online/online_service.dart';
import 'package:song_dedup/services/online/platform_search.dart';
import 'package:song_dedup/services/online/plugin_host.dart';
import 'package:song_dedup/services/online/plugin_store.dart';

OnlineSong _song(String id) => OnlineSong(
  sourceId: 'builtin_kw',
  sourceName: 'kw',
  onlineId: id,
  title: '歌$id',
);

void main() {
  group('#2 封面短超时经 clamp', () {
    test('插件路径保留 15 秒下限与 60 秒上限', () {
      expect(PluginHost.clampHostTimeoutMs(5000), 15000);
      expect(PluginHost.clampHostTimeoutMs(null), 15000);
      expect(PluginHost.clampHostTimeoutMs(999999), 60000);
    });

    test('内置可信调用允许短于 15 秒，上限仍在', () {
      expect(
        PluginHost.clampHostTimeoutMs(3000, allowShortTimeout: true),
        3000,
      );
      expect(PluginHost.clampHostTimeoutMs(0, allowShortTimeout: true), 1);
      expect(
        PluginHost.clampHostTimeoutMs(999999, allowShortTimeout: true),
        60000,
      );
    });
  });

  group('#9 聚合搜索无结果与全失败区分', () {
    test('全部失败抛错，至少一平台成功不抛', () {
      expect(
        () => throwIfAggregateAllFailed(0, '搜索没完成'),
        throwsA(isA<OnlineException>()),
      );
      throwIfAggregateAllFailed(1, '搜索没完成');
    });
  });

  group('#12 分页拉完与部分保留', () {
    test('循环拉完所有页', () async {
      final pages = <int, OnlinePage<OnlineSong>>{
        1: OnlinePage(items: [_song('1')], isEnd: false),
        2: OnlinePage(items: [_song('2')], isEnd: false),
        3: OnlinePage(items: [_song('3')], isEnd: true),
      };
      final result = await collectPagedSongs((page) async => pages[page]!);
      expect(result.items.map((e) => e.onlineId), ['1', '2', '3']);
      expect(result.complete, isTrue);
    });

    test('后页失败保留已拉部分并标不完整', () async {
      final result = await collectPagedSongs((page) async {
        if (page == 1) {
          return OnlinePage(items: [_song('1')], isEnd: false);
        }
        throw const OnlineException('后页失败');
      });
      expect(result.items.map((e) => e.onlineId), ['1']);
      expect(result.complete, isFalse);
    });

    test('第一页失败原样抛，不拿空冒充拉完', () async {
      await expectLater(
        collectPagedSongs((page) async => throw const OnlineException('首屏失败')),
        throwsA(isA<OnlineException>()),
      );
    });

    test('未完却返回空页标不完整，不死循环', () async {
      final result = await collectPagedSongs(
        (page) async => const OnlinePage(items: [], isEnd: false),
      );
      expect(result.items, isEmpty);
      expect(result.complete, isFalse);
    });

    test('total 缺失时满页不算拉完', () {
      expect(
        playlistPageIsEnd(
          itemCount: 1000,
          pageSize: 1000,
          fetched: 1000,
          total: 0,
        ),
        isFalse,
      );
      expect(
        playlistPageIsEnd(
          itemCount: 10,
          pageSize: 1000,
          fetched: 1010,
          total: 0,
        ),
        isTrue,
      );
      expect(
        playlistPageIsEnd(
          itemCount: 100,
          pageSize: 100,
          fetched: 300,
          total: 300,
        ),
        isTrue,
      );
      expect(
        playlistPageIsEnd(
          itemCount: 100,
          pageSize: 100,
          fetched: 200,
          total: 300,
        ),
        isFalse,
      );
    });
  });

  group('#6 插件变更成败返回', () {
    late Directory tmp;
    late Directory pluginsDir;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('ql_online37');
      pluginsDir = Directory('${tmp.path}/plugins');
      PluginStore.testDir = tmp;
      PluginStore.instance.resetForTest();
    });

    tearDown(() async {
      PluginStore.testDir = null;
      PluginStore.instance.resetForTest();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    OnlineSourceMeta meta(String id, String platform) => OnlineSourceMeta(
      id: id,
      platform: platform,
      fileName: '$id.js',
      enabled: true,
    );

    test('成功返回 true，不存在的 id 返回 false', () async {
      await PluginStore.instance.save(meta('src_1', '源一'), 'code1');
      await PluginStore.instance.save(meta('src_2', '源二'), 'code2');
      expect(await PluginStore.instance.setEnabled('src_1', false), isTrue);
      expect(await PluginStore.instance.setEnabled('src_x', true), isFalse);
      expect(
        await PluginStore.instance.setUserVariableValues('src_1', {'k': 'v'}),
        isTrue,
      );
      expect(await PluginStore.instance.reorder(0, 1), isTrue);
      expect(await PluginStore.instance.reorder(9, 0), isFalse);
      expect(await PluginStore.instance.delete('src_x'), isFalse);
      expect(await PluginStore.instance.delete('src_2'), isTrue);
    });

    test('索引写不进去时返回 false 且状态回滚', () async {
      await PluginStore.instance.save(meta('src_1', '源一'), 'code1');
      // index.json 换成目录，rename 覆盖必失败。
      await File('${pluginsDir.path}/index.json').delete();
      await Directory('${pluginsDir.path}/index.json').create();
      expect(await PluginStore.instance.setEnabled('src_1', false), isFalse);
      expect(PluginStore.instance.sources.value.single.enabled, isTrue);
      expect(
        await PluginStore.instance.setUserVariableValues('src_1', {'k': 'v'}),
        isFalse,
      );
      expect(
        PluginStore.instance.sources.value.single.userVariableValues,
        isEmpty,
      );
      expect(await PluginStore.instance.delete('src_1'), isFalse);
      expect(PluginStore.instance.sources.value.length, 1);
    });
  });

  test('#34 插件原话不上屏', () {
    final s = File('lib/services/online/online_service.dart').readAsStringSync();
    expect(s.contains("解析失败（\$short）"), isFalse);
    expect(s.contains("throw OnlineException(last == null"), isFalse);
    expect(s, contains('cleanPluginErrorForDisplay'));
  });

  test('#36 用户文案无猜因可能', () {
    for (final f in [
      'lib/services/online/online_models.dart',
      'lib/services/online/platform_search.dart',
    ]) {
      final s = File(f).readAsStringSync();
      for (final line in s.split('\n')) {
        if (line.trimLeft().startsWith('//')) continue;
        expect(line.contains('可能'), isFalse, reason: '\$f: \$line');
      }
    }
  });
}
