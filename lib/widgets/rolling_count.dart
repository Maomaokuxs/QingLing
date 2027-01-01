import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// 扫描计数：真实计数是上限，显示值匀速追赶但保留尾差。
///
/// 口径：
/// - [animate] 为 true（扫描中）：显示上限不是真实值本身，
///   而是真实值减尾差（真实值的 2%，最少 1、最多 20）。
///   显示位置以恒定速度朝上限推进，新报告到达时按当前
///   差值重算速度（差值除以 [duration]），报告之间匀速；
///   永远不超过上限，更不超过真实值，不超报。
/// - 报告暂停（进入分组等后续阶段）时，显示最多追到
///   保留尾差的位置，不提前追平、卡在最后一首上冒充完成。
/// - [animate] 变 false（结束/取消信号）：立即精确对齐
///   [value] 并停掉追赶，尾差只在这时补齐。
/// - [animate] 由 false 变 true（扫描开始重置）：立即对齐
///   起始值，不从旧总数倒滚。扫描中途挂载则从上限再退
///   一个尾差起步匀速追赶，不首帧就卡在上限。
/// - 值不变的重建不打断、不重启正在进行的追赶。
///
/// 只重建 [builder] 返回的那一小块；显示整数没变的帧不 setState。
class RollingCount extends StatefulWidget {
  const RollingCount({
    super.key,
    required this.value,
    required this.builder,
    this.animate = true,
    this.duration = const Duration(milliseconds: 900),
  });

  /// 真实计数（上限）。扫描中显示只追到它减尾差处。
  final int value;

  /// 是否追赶。false = 结束信号，立即精确对齐。
  final bool animate;

  /// 追赶时距：速度 = 当前差值 / 本时长，报告之间匀速。
  final Duration duration;

  /// 按当前显示值建数字所在的那一小块 UI。
  final Widget Function(BuildContext context, int displayed) builder;

  @override
  State<RollingCount> createState() => _RollingCountState();
}

class _RollingCountState extends State<RollingCount>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  late double _pos;
  late int _displayed;
  double _cap = 0;
  double _velocity = 0;
  Duration? _lastElapsed;

  /// 保留尾差：真实值的 2%，最少 1、最多 20；0 时为 0。
  static int _tail(int value) =>
      value <= 0 ? 0 : math.min(20, math.max(1, (value * 0.02).ceil()));

  static double _capFor(int value) => (value - _tail(value)).toDouble();

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_tick);
    if (widget.animate && widget.value > 0) {
      // 中途挂载：从上限再退一个尾差起步，匀速追赶，
      // 不首帧卡在上限，也不从 0 补滚假进度。
      _cap = _capFor(widget.value);
      _pos = math.max(0, _cap - _tail(widget.value));
      _displayed = _pos.floor();
      _retarget();
    } else {
      _pos = widget.value.toDouble();
      _cap = _pos;
      _displayed = widget.value;
    }
  }

  void _tick(Duration elapsed) {
    final last = _lastElapsed;
    _lastElapsed = elapsed;
    if (last == null) return;
    final dt = (elapsed - last).inMicroseconds / Duration.microsecondsPerSecond;
    if (dt <= 0) return;
    // 匀速推进，钳在上限内：不越过保留尾差的位置。
    _pos = math.min(_cap, _pos + _velocity * dt);
    final next = _pos.floor();
    if (next != _displayed) {
      setState(() => _displayed = next);
    }
    if (_pos >= _cap) {
      _ticker.stop();
      _lastElapsed = null;
      _velocity = 0;
    }
  }

  /// 按当前差值定匀速速度并确保 ticker 在跑。
  void _retarget() {
    final gap = _cap - _pos;
    if (gap <= 0 || widget.duration <= Duration.zero) {
      _pos = _cap;
      _displayed = _cap.floor();
      _velocity = 0;
      if (_ticker.isActive) _ticker.stop();
      _lastElapsed = null;
      return;
    }
    final horizon =
        widget.duration.inMicroseconds / Duration.microsecondsPerSecond;
    _velocity = gap / horizon;
    if (!_ticker.isActive) {
      // ticker 的 elapsed 从启动起算，首帧间隔即 elapsed 本身。
      _lastElapsed = Duration.zero;
      _ticker.start();
    }
  }

  void _snapTo(int value) {
    if (_ticker.isActive) _ticker.stop();
    _lastElapsed = null;
    _velocity = 0;
    _pos = value.toDouble();
    _cap = _pos;
    _displayed = value;
  }

  @override
  void didUpdateWidget(RollingCount oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.animate || !oldWidget.animate) {
      // 结束/取消信号、非扫描态、扫描刚开始重置：
      // 立即精确对齐，尾差只在这时补齐。
      _snapTo(widget.value);
      return;
    }
    if (widget.value == oldWidget.value &&
        widget.duration == oldWidget.duration) {
      // 值不变的重建：正在追的继续匀速追，不重启。
      return;
    }
    _cap = _capFor(widget.value);
    if (_pos > _cap) {
      // 真实值回落时显示不得越过新上限，立即退回上限。
      _pos = _cap;
      _displayed = _cap.floor();
    }
    _retarget();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _displayed);
}
