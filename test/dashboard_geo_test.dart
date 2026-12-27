import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:song_dedup/ui/qingling_ui.dart';

void main() {
  testWidgets('仪表盘几何：静态不动画，扫描动画，扫完减速停回静态', (tester) async {
    Widget app(bool scanning) => prism.Theme(
      data: prism.ThemeData(),
      child: MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 400,
            height: 360,
            child: QDashboardGeo(scanning: scanning),
          ),
        ),
      ),
    );
    await tester.pumpWidget(app(false));
    expect(tester.hasRunningAnimations, isFalse);
    await tester.pumpWidget(app(true));
    await tester.pump(const Duration(milliseconds: 600));
    expect(tester.hasRunningAnimations, isTrue);
    await tester.pumpWidget(app(false));
    // 减速走完当前周期后停回静态
    await tester.pump(const Duration(seconds: 8));
    expect(tester.hasRunningAnimations, isFalse);
  });
}
