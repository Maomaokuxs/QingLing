import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/online_service.dart';
import 'package:song_dedup/services/online/plugin_host.dart';
import 'package:song_dedup/services/service_error.dart';
import 'package:song_dedup/ui/qingling_ui.dart';
import 'package:song_dedup/widgets/rolling_count.dart';
import 'package:song_dedup/widgets/service_error_text.dart';

Widget _app(Widget child) => MaterialApp(
  home: Scaffold(body: Center(child: child)),
);

void main() {
  group('回环判定窄化', () {
    test('只认回环，其余私网不算', () {
      for (final h in [
        'localhost',
        'a.localhost',
        '127.0.0.1',
        '127.5.6.7',
        '127.1',
        '2130706433',
        '::1',
        '[::1]',
        '::ffff:127.0.0.1',
      ]) {
        expect(PluginHost.isLoopbackHost(h), isTrue, reason: h);
      }
      for (final h in [
        '192.168.1.1',
        '10.0.0.1',
        '172.16.0.1',
        '169.254.1.1',
        '8.8.8.8',
        'example.com',
        'foo.local',
        '0.0.0.0',
        '::',
        'fe80::1',
      ]) {
        expect(PluginHost.isLoopbackHost(h), isFalse, reason: h);
      }
    });
  });

  test('封面超上限判无效', () {
    final big = Uint8List(OnlineService.maxCoverBytes + 1);
    big[0] = 0xFF;
    big[1] = 0xD8;
    big[2] = 0xFF;
    expect(OnlineService.isValidCoverImage(big), isFalse);
  });

  test('插件导入汇总含跳过', () {
    final text = summarizePluginImports(const [
      PluginImportOutcome(fileName: 'a.js', importedName: '甲', skipped: true),
    ]);
    expect(text, contains('已跳过 1 个'));
    expect(text, isNot(contains('失败')));
  });

  test('错误文案空值不强解', () {
    expect(
      serviceErrorText(const ServiceError(ServiceErrorCode.updateServerStatus)),
      '服务器返回异常',
    );
    expect(
      serviceErrorText(
        const ServiceError(ServiceErrorCode.updateLatestFetchFailed),
      ),
      '获取最新版本失败，请稍后再试',
    );
  });

  testWidgets('进度超界与非有限值钳制不崩', (tester) async {
    await tester.pumpWidget(_app(const QProgress(value: 2)));
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      1,
    );
    await tester.pumpWidget(_app(const QProgress(value: double.nan)));
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      isNull,
    );
  });

  testWidgets('空标签与越界下标不崩', (tester) async {
    await tester.pumpWidget(
      _app(
        QElasticTabs(
          labels: const [],
          index: 5,
          capsuleColor: Colors.grey,
          onChanged: (_) {},
        ),
      ),
    );
    await tester.pumpWidget(
      _app(
        QElasticTabs(
          labels: const ['甲'],
          index: 99,
          capsuleColor: Colors.grey,
          onChanged: (_) {},
        ),
      ),
    );
    expect(find.text('甲'), findsOneWidget);
  });

  testWidgets('分段空与下拉值不在选项不崩', (tester) async {
    await tester.pumpWidget(
      _app(
        QSegmented<String>(segments: const [], value: 'a', onChanged: (_) {}),
      ),
    );
    await tester.pumpWidget(
      _app(
        QDropdown<String>(
          value: 'missing',
          options: const {'a': '甲'},
          onChanged: (_) {},
        ),
      ),
    );
    expect(find.text('甲'), findsOneWidget);
  });

  testWidgets('长文本省略不溢出', (tester) async {
    await tester.pumpWidget(
      _app(
        const SizedBox(
          width: 120,
          child: Column(
            children: [
              QPageTitle('很长很长很长很长很长很长的标题'),
              QBadge('很长很长很长很长很长的徽章文字'),
            ],
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('封面尺寸异常钳制', (tester) async {
    await tester.pumpWidget(_app(const QCover(size: -10)));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(_app(const QCover(size: double.nan)));
    expect(tester.takeException(), isNull);
  });

  testWidgets('计数负时长直接对齐', (tester) async {
    await tester.pumpWidget(
      _app(
        RollingCount(
          value: 10,
          duration: const Duration(milliseconds: -100),
          builder: (context, displayed) => Text('$displayed'),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('9'), findsOneWidget);
  });

  testWidgets('空菜单直接返回不弹', (tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            ctx = context;
            return const Scaffold(body: Text('页'));
          },
        ),
      ),
    );
    final result = await qShowMenu<String>(ctx, items: const []);
    expect(result, isNull);
    expect(find.text('页'), findsOneWidget);
  });
}
