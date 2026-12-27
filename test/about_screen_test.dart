import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/screens/about_screen.dart';
import 'package:song_dedup/services/service_error.dart';
import 'package:song_dedup/services/update_service.dart';

/// 关于页更新卡双按钮加载状态独立：点哪个转圈只出现在哪个按钮。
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

  // 更新按钮忙时标签换成转圈，按按钮左右位置区分两个转圈。
  Finder spinnerIn(String title) => find.byType(CircularProgressIndicator);

  testWidgets('版本号只显示版本号，不带构建短码', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: AboutScreen()));
    await tester.pumpAndSettle();

    expect(find.text('版本 0.2.2'), findsOneWidget);
    expect(find.textContaining('('), findsNothing);
    expect(find.text('应用更新'), findsOneWidget);
    expect(find.text('启动时检查更新'), findsOneWidget);
  });

  testWidgets('点重新下载：转圈只在重新下载按钮', (tester) async {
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

    await tester.tap(find.text('重新下载'));
    await tester.pump();

    expect(spinnerIn('重新下载'), findsOneWidget);
    expect(find.text('重新下载'), findsNothing);
    expect(find.text('检查更新'), findsOneWidget);

    // 防重复点击：进行中再点两个按钮都不应重复触发。
    await tester.tap(find.byType(CircularProgressIndicator));
    await tester.tap(find.text('检查更新'));
    await tester.pump();
    expect(spinnerIn('重新下载'), findsOneWidget);
    expect(find.text('重新下载'), findsNothing);
    expect(find.text('检查更新'), findsOneWidget);

    completer.complete(
      const LatestInfoResult(
        error: ServiceError(ServiceErrorCode.updateMalformedData),
      ),
    );
    await tester.pump();
    expect(spinnerIn('重新下载'), findsNothing);
    expect(find.text('返回数据异常'), findsOneWidget);
  });

  testWidgets('点检查更新：转圈只在检查更新按钮', (tester) async {
    final completer = Completer<UpdateCheckResult>();
    await tester.pumpWidget(
      MaterialApp(
        home: AboutScreen(
          checkUpdate: () => completer.future,
          latestInfo: () async => const LatestInfoResult(
            error: ServiceError(ServiceErrorCode.updateMalformedData),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('检查更新'));
    await tester.pump();

    expect(spinnerIn('检查更新'), findsOneWidget);
    expect(find.text('检查更新'), findsNothing);
    expect(find.text('重新下载'), findsOneWidget);

    completer.complete(const UpdateCheckResult(UpdateStatus.upToDate));
    await tester.pump();
    expect(spinnerIn('检查更新'), findsNothing);
    expect(find.text('已是最新版本'), findsOneWidget);
  });

  testWidgets('点问题反馈：打开 GitHub Issues 链接', (tester) async {
    String? opened;
    await tester.pumpWidget(
      MaterialApp(home: AboutScreen(openUrl: (url) async => opened = url)),
    );
    await tester.pump();

    await tester.drag(find.byType(ListView), const Offset(0, -300));
    await tester.pumpAndSettle();
    await tester.tap(find.text('问题反馈'));
    await tester.pump();

    expect(opened, 'https://github.com/Maomaokuxs/QingLing/issues');
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('问题反馈打不开浏览器：给手动前往提示', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: AboutScreen(
          openUrl: (url) async => throw Exception('no browser'),
        ),
      ),
    );
    await tester.pump();

    await tester.drag(find.byType(ListView), const Offset(0, -300));
    await tester.pumpAndSettle();
    await tester.tap(find.text('问题反馈'));
    await tester.pump();
    await tester.pump();

    expect(
      find.text('打不开浏览器，请手动前往 github.com/Maomaokuxs/QingLing/issues'),
      findsOneWidget,
    );
  });
}
