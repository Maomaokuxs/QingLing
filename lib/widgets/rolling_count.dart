import 'package:flutter/widgets.dart';

/// 里程表式计数：真实计数每报一次，显示值在约 200ms 内逐个
/// 滚到新数，不造假、不超报，最终精确停在真实值上。
///
/// 口径（扫描计数专用，但组件本身与扫描无关、可单测）：
/// - [animate] 为 true 且新值到达：从当前显示值线性滚到新值，
///   用时 [duration]。扫描快时相邻两次报告的差大、滚得快，
///   扫描慢时差小、滚得慢，速度随扫描快慢自然变化；
///   报告间隔（120ms 节流）短于滚动时长时，连续新值打断
///   旧滚动、从当前显示值继续滚向最新值，显示滞后约一个
///   滚动时长的真实进度，报告一停 200ms 内精确对齐。
/// - 中途显示值只朝目标方向逐个整数推进（偏移向零截断），
///   永远不越过目标值，不超报；到时精确等于目标值。
/// - [animate] 为 false：立即对齐 [value] 并停掉滚动。
///   扫描结束/取消切回终值（总数/原状态）走这条，不残留滚动。
/// - [animate] 由 false 变 true（扫描开始、计数重置为 0）：
///   立即对齐起始值，不从旧总数倒滚出假进度，之后的新值
///   才开始滚。组件中途挂载（扫描中切到整理页）同理，
///   首帧就是当前真实值，不从 0 补滚。
/// - 值不变的重建不打断正在进行的滚动。
///
/// 只重建 [builder] 返回的那一小块（数字所在行），不整树刷新；
/// 显示整数没变的帧不 setState。
class RollingCount extends StatefulWidget {
  const RollingCount({
    super.key,
    required this.value,
    required this.builder,
    this.animate = true,
    this.duration = const Duration(milliseconds: 200),
  });

  /// 真实计数（目标值）。显示值只朝它滚、永不越过它。
  final int value;

  /// 是否滚动。false = 立即对齐（扫描结束/取消/非扫描态）。
  final bool animate;

  /// 每次报告后滚到新值的用时。
  final Duration duration;

  /// 按当前显示值建数字所在的那一小块 UI。
  final Widget Function(BuildContext context, int displayed) builder;

  @override
  State<RollingCount> createState() => _RollingCountState();
}

class _RollingCountState extends State<RollingCount>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late int _displayed;
  int _from = 0;
  int _to = 0;

  @override
  void initState() {
    super.initState();
    _displayed = widget.value;
    _from = widget.value;
    _to = widget.value;
    _controller = AnimationController(vsync: this, duration: widget.duration)
      ..addListener(_tick);
  }

  void _tick() {
    // 偏移向零截断：显示只朝目标逐个整数推进、不越过目标，
    // controller 到 1.0 时偏移恰为全差、精确对齐。
    final next = _from + ((_to - _from) * _controller.value).truncate();
    if (next != _displayed) {
      setState(() => _displayed = next);
    }
  }

  void _snapTo(int value) {
    _controller.stop();
    _from = value;
    _to = value;
    _displayed = value;
  }

  @override
  void didUpdateWidget(RollingCount oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.duration != oldWidget.duration) {
      _controller.duration = widget.duration;
    }
    if (!widget.animate || !oldWidget.animate) {
      // 非扫描态、扫描结束/取消、扫描刚开始重置：直接对齐，
      // 不滚、不残留。
      _snapTo(widget.value);
      return;
    }
    if (widget.value == _to) {
      // 目标没变（普通重建）：正在滚的继续滚，不重启。
      return;
    }
    if (widget.value == _displayed || widget.duration == Duration.zero) {
      _snapTo(widget.value);
      return;
    }
    // 新值到达（含打断上一段滚动）：从当前显示值继续滚。
    _from = _displayed;
    _to = widget.value;
    _controller.forward(from: 0);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _displayed);
}
