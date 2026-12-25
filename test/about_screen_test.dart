import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/screens/about_screen.dart';
import 'package:song_dedup/services/update_service.dart';

/// 关于页两行加载状态独立：点哪行转圈只出现在哪行，互不串扰。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // AppVersion 走 package_info_plus，测试里给固定版本。
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('dev.fluttercommunity.plus/package_info'),
          (call) async => {
            'appName': '清聆',
            'packageName': 'com.qingling.app',
            'version': '0.2.2',
            'buildNumber': '20200',
            'buildSignature': '',
            'installerStore': '',
          },
        );
  });

  Finder rowOf(String title) =>
      find.ancestor(of: find.text(title), matching: find.byType(InkWell));

  Finder spinnerIn(String title) => find.descendant(
    of: rowOf(title),
    matching: find.byType(CircularProgressIndicator),
  );

  testWidgets('点重新下载安装：转圈只在重新下载行', (tester) async {
    final completer = Completer<LatestInfoResult>();
    await tester.pumpWidget(
      MaterialApp(
        home: AboutScreen(
          checkUpdate: () async =>
              const UpdateCheckResult(UpdateStatus.upToDate),
          latestInfo: () => completer.future,
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('重新下载安装'));
    await tester.pump();

    expect(spinnerIn('重新下载安装'), findsOneWidget);
    expect(spinnerIn('检查更新'), findsNothing);

    // 防重复点击：进行中再点两行都不应重复触发。
    await tester.tap(find.text('重新下载安装'));
    await tester.tap(find.text('检查更新'));
    await tester.pump();
    expect(spinnerIn('重新下载安装'), findsOneWidget);
    expect(spinnerIn('检查更新'), findsNothing);

    completer.complete(const LatestInfoResult(error: '测试结束'));
    await tester.pump();
    expect(spinnerIn('重新下载安装'), findsNothing);
    expect(find.text('测试结束'), findsOneWidget);
  });

  testWidgets('点检查更新：转圈只在检查更新行', (tester) async {
    final completer = Completer<UpdateCheckResult>();
    await tester.pumpWidget(
      MaterialApp(
        home: AboutScreen(
          checkUpdate: () => completer.future,
          latestInfo: () async => const LatestInfoResult(error: '不应调用'),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('检查更新'));
    await tester.pump();

    expect(spinnerIn('检查更新'), findsOneWidget);
    expect(spinnerIn('重新下载安装'), findsNothing);

    completer.complete(const UpdateCheckResult(UpdateStatus.upToDate));
    await tester.pump();
    expect(spinnerIn('检查更新'), findsNothing);
    expect(find.text('已是最新版本'), findsOneWidget);
  });
}
