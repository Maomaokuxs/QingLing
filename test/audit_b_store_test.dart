import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/online_models.dart';
import 'package:song_dedup/services/online/plugin_store.dart';

OnlineSourceMeta meta(
  String id, {
  String platform = '测试源',
  bool enabled = true,
  Map<String, String> vars = const {},
}) => OnlineSourceMeta(
  id: id,
  platform: platform,
  fileName: '$id.js',
  enabled: enabled,
  userVariableValues: vars,
);

void main() {
  late Directory tmp;
  late Directory pluginsDir;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ql_audit_b');
    pluginsDir = Directory('${tmp.path}/plugins');
    PluginStore.testDir = tmp;
    PluginStore.instance.resetForTest();
  });

  tearDown(() async {
    PluginStore.testDir = null;
    PluginStore.instance.resetForTest();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('同名替换默认不继承启用与变量，确认后才继承', () async {
    await PluginStore.instance.save(
      meta('src_1', vars: {'token': 'secret'}),
      'code1',
    );
    final second = await PluginStore.instance.save(meta('src_2'), 'code2');
    expect(second.replaced?.id, 'src_1');
    expect(second.saved.enabled, isFalse);
    expect(second.saved.userVariableValues, isEmpty);

    final third = await PluginStore.instance.save(
      meta('src_3'),
      'code3',
      inheritFromReplaced: true,
    );
    expect(third.saved.enabled, isFalse); // 继承的是当前（已停用）状态
    await PluginStore.instance.setEnabled('src_3', true);
    await PluginStore.instance.setUserVariableValues('src_3', {'k': 'v'});
    final fourth = await PluginStore.instance.save(
      meta('src_4'),
      'code4',
      inheritFromReplaced: true,
    );
    expect(fourth.saved.enabled, isTrue);
    expect(fourth.saved.userVariableValues, {'k': 'v'});
  });

  test('索引穿越文件名与重复 id 被过滤', () async {
    await pluginsDir.create(recursive: true);
    await File('${pluginsDir.path}/ok.js').writeAsString('code');
    await File('${pluginsDir.path}/index.json').writeAsString(
      jsonEncode({
        'version': 1,
        'sources': [
          {
            'id': 'src_ok',
            'platform': '好源',
            'fileName': 'ok.js',
            'enabled': true,
          },
          {
            'id': 'src_evil',
            'platform': '坏源',
            'fileName': '../evil.js',
            'enabled': true,
          },
          {
            'id': 'src_ok',
            'platform': '重复源',
            'fileName': 'ok.js',
            'enabled': true,
          },
          {
            'id': 'bad id!',
            'platform': '坏 id',
            'fileName': 'ok.js',
            'enabled': true,
          },
        ],
      }),
    );
    await PluginStore.instance.load();
    expect(PluginStore.instance.sources.value.length, 1);
    expect(PluginStore.instance.sources.value.single.id, 'src_ok');
    expect(PluginStore.instance.loadIssue.value, contains('损坏'));
  });

  test('文件暂缺条目保留进索引不被抹掉', () async {
    await PluginStore.instance.save(meta('src_1'), 'code1');
    await PluginStore.instance.save(meta('src_2', platform: '另一源'), 'c2');
    await File('${pluginsDir.path}/src_1.js').delete();
    await PluginStore.instance.load();
    expect(PluginStore.instance.sources.value.length, 1);
    // 触发一次写索引，暂缺条目仍应在索引里。
    await PluginStore.instance.setEnabled('src_2', false);
    final index =
        jsonDecode(await File('${pluginsDir.path}/index.json').readAsString())
            as Map;
    final ids = [for (final e in index['sources'] as List) (e as Map)['id']];
    expect(ids, containsAll(['src_1', 'src_2']));
    // 文件回来后重新加载自动恢复。
    await File('${pluginsDir.path}/src_1.js').writeAsString('code1');
    await PluginStore.instance.load();
    expect(PluginStore.instance.sources.value.length, 2);
  });

  test('id 碰撞不覆盖现存插件', () async {
    await PluginStore.instance.save(meta('src_1'), 'code1');
    final clash = await PluginStore.instance.save(
      meta('src_1', platform: '别的源'),
      'evil',
    );
    expect(clash.saved.id, isNot('src_1'));
    expect(PluginStore.instance.sources.value.length, 2);
    expect(await File('${pluginsDir.path}/src_1.js').readAsString(), 'code1');
  });

  test('并发保存串行不丢条目', () async {
    await Future.wait([
      for (var i = 0; i < 6; i++)
        PluginStore.instance.save(meta('src_$i', platform: '源$i'), 'c$i'),
    ]);
    expect(PluginStore.instance.sources.value.length, 6);
    await PluginStore.instance.load();
    expect(PluginStore.instance.sources.value.length, 6);
    // 无临时文件残留。
    final leftovers = await pluginsDir
        .list()
        .where((e) => e.path.contains('.tmp-'))
        .length;
    expect(leftovers, 0);
  });
}
