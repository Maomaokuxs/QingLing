import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/ui/qingling_ui.dart';

void main() {
  testWidgets('QPopOnChange 收藏放大过冲、取消轻缩、最终回正', (tester) async {
    Widget app(bool active) => MaterialApp(
      home: Scaffold(
        body: Center(
          child: QPopOnChange(
            active: active,
            child: const Icon(Icons.favorite, size: 26),
          ),
        ),
      ),
    );
    double scale() {
      final transform = tester.widget<Transform>(
        find.descendant(
          of: find.byType(QPopOnChange),
          matching: find.byType(Transform),
        ),
      );
      return transform.transform.storage[0];
    }

    await tester.pumpWidget(app(false));
    expect(scale(), 1.0);

    // 收藏：冲到峰值放大。
    await tester.pumpWidget(app(true));
    await tester.pump(const Duration(milliseconds: 100));
    expect(scale(), greaterThan(1.3));
    await tester.pumpAndSettle();
    expect(scale(), closeTo(1.0, 0.01));

    // 取消收藏：轻缩。
    await tester.pumpWidget(app(false));
    await tester.pump(const Duration(milliseconds: 100));
    expect(scale(), lessThan(0.85));
    await tester.pumpAndSettle();
    expect(scale(), closeTo(1.0, 0.01));
  });
}
