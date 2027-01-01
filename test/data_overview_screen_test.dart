import "package:flutter/material.dart";
import "package:flutter_test/flutter_test.dart";
import "package:song_dedup/screens/data_overview_screen.dart";
import "package:song_dedup/services/data_overview_service.dart";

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
    expect(find.text("应用总占用"), findsOneWidget);
    expect(find.text("可清理缓存"), findsOneWidget);
    expect(find.textContaining("一键清理全部缓存"), findsOneWidget);
    await tester.scrollUntilVisible(find.text("我的数据"), 300);
    await tester.pumpAndSettle();
    expect(find.text("下载歌曲"), findsWidgets);
    expect(find.textContaining("本地曲库歌曲不在应用占用内"), findsOneWidget);
  });
}
