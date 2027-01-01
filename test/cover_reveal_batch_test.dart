import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/ui/qingling_ui.dart';

void main() {
  testWidgets('封面回填分帧：每帧最多揭示四个，排队不丢', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    var revealed = 0;
    for (var i = 0; i < 12; i++) {
      CoverRevealBatcher.schedule(() => revealed++);
    }
    expect(CoverRevealBatcher.pendingCount, 12);
    await tester.pump();
    expect(revealed, CoverRevealBatcher.perFrame);
    await tester.pump();
    expect(revealed, CoverRevealBatcher.perFrame * 2);
    await tester.pump();
    expect(revealed, 12);
    expect(CoverRevealBatcher.pendingCount, 0);
  });
}
