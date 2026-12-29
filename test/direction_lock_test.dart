import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/ui/qingling_ui.dart';

/// 方向锁定：斜滑（纵向占优）不锁横向、纵向列表照常滚；
/// 横向明显占优才锁定；acceptDirection 限定方向。
void main() {
  Widget harness({
    required void Function() onHorizontalStart,
    int? acceptDirection,
    ScrollController? scroll,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: RawGestureDetector(
          behavior: HitTestBehavior.translucent,
          gestures: {
            DirectionLockedHorizontalDragGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<
                  DirectionLockedHorizontalDragGestureRecognizer
                >(() => DirectionLockedHorizontalDragGestureRecognizer(), (r) {
                  r.dragStartBehavior = DragStartBehavior.down;
                  r.acceptDirection = acceptDirection;
                  r.onStart = (_) => onHorizontalStart();
                  r.onUpdate = (_) {};
                  r.onEnd = (_) {};
                }),
          },
          child: ListView.builder(
            controller: scroll,
            itemCount: 100,
            itemBuilder: (_, i) => SizedBox(height: 60, child: Text('$i')),
          ),
        ),
      ),
    );
  }

  Future<void> dragSteps(
    WidgetTester tester,
    Offset total, {
    int steps = 10,
  }) async {
    final gesture = await tester.startGesture(const Offset(200, 300));
    for (var i = 0; i < steps; i++) {
      await gesture.moveBy(total / steps.toDouble());
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up();
    await tester.pump();
  }

  testWidgets('斜滑纵向占优不锁横向，列表照常滚', (tester) async {
    var started = 0;
    final scroll = ScrollController();
    await tester.pumpWidget(
      harness(onHorizontalStart: () => started++, scroll: scroll),
    );
    // 下滑歌曲式斜滑：纵向 160、横向漂移 50。
    await dragSteps(tester, const Offset(50, -160));
    expect(started, 0);
    expect(scroll.offset, greaterThan(50));
  });

  testWidgets('横向明显占优锁定横向，列表不滚', (tester) async {
    var started = 0;
    final scroll = ScrollController();
    await tester.pumpWidget(
      harness(onHorizontalStart: () => started++, scroll: scroll),
    );
    await dragSteps(tester, const Offset(160, -30));
    expect(started, 1);
    expect(scroll.offset, 0);
  });

  testWidgets('横向未过阈值不锁定', (tester) async {
    var started = 0;
    await tester.pumpWidget(harness(onHorizontalStart: () => started++));
    await dragSteps(tester, const Offset(20, 0));
    expect(started, 0);
  });

  testWidgets('只认右滑时左滑不锁定、右滑锁定', (tester) async {
    var started = 0;
    await tester.pumpWidget(
      harness(onHorizontalStart: () => started++, acceptDirection: 1),
    );
    await dragSteps(tester, const Offset(-160, -10));
    expect(started, 0);
    await dragSteps(tester, const Offset(160, -10));
    expect(started, 1);
  });
}
