import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:song_dedup/screens/settings_screen.dart';
import 'package:song_dedup/ui/qingling_ui.dart';
import 'package:song_dedup/services/data_dir.dart';
import 'package:song_dedup/services/ignore_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ql_ignored_groups_test');
    DataDir.testRoot = Directory('${tmp.path}/data');
    SharedPreferences.setMockInitialValues({});
    await IgnoreService.load();
    await IgnoreService.ignore('清聆测试曲::清聆测试::20', label: '清聆测试 - 清聆测试曲');
    await IgnoreService.ignore('夜曲::周杰伦::17');
  });

  tearDown(() async {
    DataDir.testRoot = null;
    await IgnoreService.clear();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  testWidgets('忽略分组可逐条恢复，也可全部清除', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: IgnoredGroupsTile())),
    );
    await tester.pumpAndSettle();

    expect(find.text('忽略的分组'), findsOneWidget);
    expect(find.text('2 组被忽略，点击逐条恢复'), findsOneWidget);

    await tester.tap(find.text('查看'));
    await tester.pumpAndSettle();

    expect(find.text('清聆测试 - 清聆测试曲'), findsOneWidget);
    // 旧记录没有保存显示名时，从 key 解析歌手和标题。
    expect(find.text('周杰伦 - 夜曲'), findsOneWidget);
    expect(find.text('恢复'), findsNWidgets(2));
    expect(find.text('全部清除'), findsOneWidget);

    final firstTile = find.ancestor(
      of: find.text('清聆测试 - 清聆测试曲'),
      matching: find.byType(QRow),
    );
    await tester.tap(find.descendant(of: firstTile, matching: find.text('恢复')));
    await tester.pumpAndSettle();

    expect(find.text('清聆测试 - 清聆测试曲'), findsNothing);
    expect(find.text('周杰伦 - 夜曲'), findsOneWidget);
    expect(IgnoreService.ignored.value, {'夜曲::周杰伦::17'});

    await tester.tap(find.text('全部清除'));
    await tester.pumpAndSettle();
    expect(find.text('全部清除忽略分组'), findsOneWidget);

    await tester.tap(find.text('全部清除').last);
    await tester.pumpAndSettle();

    expect(IgnoreService.ignored.value, isEmpty);
    expect(find.text('没有被忽略的分组。'), findsOneWidget);
  });
}
