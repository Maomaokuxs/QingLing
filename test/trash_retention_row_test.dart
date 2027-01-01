import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/screens/prism_shell.dart';
import 'package:song_dedup/services/settings_service.dart';

void main() {
  testWidgets('回收站行：保留期 0 显示永不，改设置即刷新', (tester) async {
    final old = SettingsService.trashRetentionDaysNotifier.value;
    addTearDown(
      () => SettingsService.trashRetentionDaysNotifier.value = old,
    );
    SettingsService.trashRetentionDaysNotifier.value = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: TrashRetentionRow(onTap: () {})),
      ),
    );
    await tester.pump();
    expect(find.text('可恢复 · 删除记录 · 永不自动清理'), findsOneWidget);
    expect(find.textContaining('0 天'), findsNothing);

    // 设置页改成 7 天，回整理页不重建整页也应刷新
    SettingsService.trashRetentionDaysNotifier.value = 7;
    await tester.pump();
    expect(find.text('可恢复 · 删除记录 · 7 天自动清理'), findsOneWidget);
    expect(find.textContaining('永不'), findsNothing);

    SettingsService.trashRetentionDaysNotifier.value = 0;
    await tester.pump();
    expect(find.text('可恢复 · 删除记录 · 永不自动清理'), findsOneWidget);
  });

  test('副标题文案：0 与正数分流', () {
    expect(TrashRetentionRow.subtitleFor(0), contains('永不自动清理'));
    expect(TrashRetentionRow.subtitleFor(30), contains('30 天自动清理'));
  });
}
