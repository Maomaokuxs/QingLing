import "package:flutter/material.dart";
import "package:flutter_test/flutter_test.dart";
import "package:song_dedup/screens/data_overview_screen.dart";
import "package:song_dedup/services/data_overview_service.dart";
import "package:song_dedup/ui/qingling_ui.dart";


const _cacheItems = [
  DataOverviewItem(
    kind: DataItemKind.onlineCache,
    name: "在线缓存",
    subtitle: "临时文件",
    bytes: 2048,
    countLabel: "1 个文件",
    cleanable: true,
    cleanNote: "不影响已下载歌曲。",
  ),
];

void _bigSurface(WidgetTester tester) {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  testWidgets("数据概览页：环图、两组列表与一键清理入口", (tester) async {
    const items = [
      DataOverviewItem(
        kind: DataItemKind.onlineCache,
        name: "在线缓存",
        subtitle: "临时文件",
        bytes: 2048,
        countLabel: "1 个文件",
        cleanable: true,
        cleanNote: "不影响已下载歌曲。",
      ),
      DataOverviewItem(
        kind: DataItemKind.downloads,
        name: "下载歌曲",
        subtitle: "已进本地曲库",
        bytes: 4096,
        countLabel: "2 个文件",
        cleanable: false,
      ),
    ];
    await tester.pumpWidget(
      MaterialApp(home: DataOverviewScreen(loader: () async => items)),
    );
    await tester.pumpAndSettle();
    expect(find.text("数据概览"), findsOneWidget);
    expect(find.text("已统计占用"), findsOneWidget);
    expect(find.text("可清理缓存"), findsOneWidget);
    expect(find.textContaining("一键清理全部缓存"), findsOneWidget);
    await tester.scrollUntilVisible(find.text("我的数据"), 300);
    await tester.pumpAndSettle();
    expect(find.text("下载歌曲"), findsWidgets);
    expect(find.textContaining("本地曲库歌曲不在应用占用内"), findsOneWidget);
  });

  testWidgets("数据概览统计失败：错误态+重试，不无限转圈", (tester) async {
    _bigSurface(tester);
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: DataOverviewScreen(
          loader: () async {
            calls++;
            if (calls == 1) throw StateError("collect failed");
            return _cacheItems;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining("数据概览统计失败"), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.tap(find.text("重试"));
    await tester.pumpAndSettle();
    expect(find.text("已统计占用"), findsOneWidget);
    expect(find.textContaining("统计失败"), findsNothing);
  });

  testWidgets("清理抛错：提示失败且 busy 复位可再点", (tester) async {
    _bigSurface(tester);
    var clearCalls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: DataOverviewScreen(
          loader: () async => _cacheItems,
          clearer: (kind) async {
            clearCalls++;
            throw StateError("clear failed");
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining("一键清理全部缓存"));
    await tester.pumpAndSettle();
    await tester.tap(find.text("清除"));
    await tester.pumpAndSettle();
    expect(find.text("清理失败，请重试"), findsOneWidget);
    expect(find.textContaining("已清理"), findsNothing);

    // busy 已复位：按钮可再次触发清理确认
    await tester.tap(find.textContaining("一键清理全部缓存"));
    await tester.pumpAndSettle();
    expect(find.text("清理全部缓存？"), findsOneWidget);
    await tester.tap(find.text("取消"));
    await tester.pumpAndSettle();
    expect(clearCalls, 1);
  });

  testWidgets("清理释放为零：如实提示未释放，不报已清理", (tester) async {
    _bigSurface(tester);
    await tester.pumpWidget(
      MaterialApp(
        home: DataOverviewScreen(
          loader: () async => _cacheItems,
          clearer: (kind) async => 0,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining("一键清理全部缓存"));
    await tester.pumpAndSettle();
    await tester.tap(find.text("清除"));
    await tester.pumpAndSettle();
    expect(find.text("没有释放空间，占用未变化"), findsOneWidget);
    expect(find.textContaining("已清理，释放"), findsNothing);
  });

  testWidgets("无对应清理页的行不给跳转：备份与诊断无箭头、回收站有", (tester) async {
    _bigSurface(tester);
    const items = [
      DataOverviewItem(
        kind: DataItemKind.backup,
        name: "备份与诊断",
        subtitle: "备份文件",
        bytes: 4096,
        countLabel: "1 个文件",
        cleanable: false,
      ),
      DataOverviewItem(
        kind: DataItemKind.trash,
        name: "回收站",
        subtitle: "待清理",
        bytes: 2048,
        countLabel: "1 个文件",
        cleanable: false,
      ),
    ];
    await tester.pumpWidget(
      MaterialApp(home: DataOverviewScreen(loader: () async => items)),
    );
    await tester.pumpAndSettle();
    // 只有回收站一行带跳转箭头，备份与诊断不设计跳转。
    expect(find.byType(QChevron), findsOneWidget);
    await tester.tap(find.text("备份与诊断").last);
    await tester.pumpAndSettle();
    // 点无跳转行不退页、不跳页，还在数据概览。
    expect(find.text("数据概览"), findsOneWidget);
    expect(find.text("备份与诊断"), findsWidgets);
  });
}
