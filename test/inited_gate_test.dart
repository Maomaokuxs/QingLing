import 'package:flutter_test/flutter_test.dart';
import 'package:song_dedup/services/online/lx_runtime.dart';

void main() {
  group('初始化等待闸门', () {
    test('同一运行时只等一次', () {
      final gate = InitedWaitGate();
      final runtime = Object();
      expect(gate.begin(runtime), isTrue);
      expect(gate.begin(runtime), isFalse);
    });

    test('重建后的新运行时重新等，不被旧标记放行', () {
      final gate = InitedWaitGate();
      final old = Object();
      final rebuilt = Object();
      expect(gate.begin(old), isTrue);
      gate.markReady(old);
      expect(gate.ready, isTrue);
      // OOM/超时销毁后重建：新身份必须真等初始化。
      expect(gate.begin(rebuilt), isTrue);
      expect(gate.ready, isFalse);
      expect(gate.begin(rebuilt), isFalse);
    });

    test('旧运行时迟到的就绪标记不污染新运行时', () {
      final gate = InitedWaitGate();
      final old = Object();
      final rebuilt = Object();
      gate.begin(old);
      gate.begin(rebuilt);
      gate.markReady(old);
      expect(gate.ready, isFalse);
      gate.markReady(rebuilt);
      expect(gate.ready, isTrue);
    });

    test('按身份复位只清该身份，全清后重新等', () {
      final gate = InitedWaitGate();
      final a = Object();
      final b = Object();
      gate.begin(a);
      gate.reset(b);
      expect(gate.begin(a), isFalse);
      gate.reset(a);
      expect(gate.begin(a), isTrue);
      gate.reset();
      expect(gate.begin(a), isTrue);
    });
  });
}
