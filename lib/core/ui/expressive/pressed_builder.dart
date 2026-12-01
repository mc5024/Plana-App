import 'dart:async';

import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/widgets.dart';

import '../../theme/app_theme.dart';

/// 按住与否交给 [builder],给自绘的按钮做 M3 Expressive 的「按下变形」。
///
/// 和 [PressScale] 一样只听原始指针、不进手势竞技场,包在 InkWell 外面不抢点按。
/// 轻点太快(按下到抬起不到 [minHold])时,按下态至少留 [minHold] 再松,
/// 不然变形刚起步就收回去,轻点等于没看见。手指挪出 [kTouchSlop] 视为拖走,立刻松。
class PressedBuilder extends StatefulWidget {
  const PressedBuilder({
    super.key,
    required this.builder,
    this.enabled = true,
    this.minHold = const Duration(milliseconds: 110),
  });

  final Widget Function(BuildContext context, bool pressed) builder;
  final bool enabled;
  final Duration minHold;

  @override
  State<PressedBuilder> createState() => _PressedBuilderState();
}

class _PressedBuilderState extends State<PressedBuilder> {
  bool _pressed = false;
  int? _pointer;
  Offset _origin = Offset.zero;
  DateTime _downAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _release;

  void _set(bool v) {
    if (mounted && v != _pressed) setState(() => _pressed = v);
  }

  void _down(PointerDownEvent e) {
    if (!widget.enabled || _pointer != null) return;
    _pointer = e.pointer;
    _origin = e.position;
    _downAt = DateTime.now();
    _release?.cancel();
    _set(true);
  }

  void _up(PointerEvent e, {bool immediate = false}) {
    if (e.pointer != _pointer) return;
    _pointer = null;
    final held = DateTime.now().difference(_downAt);
    if (immediate || held >= widget.minHold) {
      _set(false);
    } else {
      _release = Timer(widget.minHold - held, () => _set(false));
    }
  }

  void _move(PointerMoveEvent e) {
    if (e.pointer == _pointer && (e.position - _origin).distance > kTouchSlop) {
      _up(e, immediate: true);
    }
  }

  @override
  void didUpdateWidget(PressedBuilder old) {
    super.didUpdateWidget(old);
    if (!widget.enabled && _pressed) {
      _pointer = null;
      _release?.cancel();
      _pressed = false;
    }
  }

  @override
  void dispose() {
    _release?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: _down,
    onPointerUp: _up,
    onPointerCancel: (e) => _up(e, immediate: true),
    onPointerMove: _move,
    child: widget.builder(context, _pressed),
  );
}

/// 圆角半径按弹簧走到 [radius](M3E 快速空间弹簧,略过头再落定);
/// 「减弱动态效果」时直接到位。半径夹在 [0, max] 里,过冲不会画出负圆角。
class SpringRadius extends StatelessWidget {
  const SpringRadius({
    super.key,
    required this.radius,
    required this.max,
    required this.builder,
    this.child,
  });

  final double radius;

  /// 圆角上限(通常是短边一半)。
  final double max;
  final Widget Function(BuildContext context, double radius, Widget? child)
  builder;
  final Widget? child;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(end: radius),
    duration: Motion.reduced(context) ? Duration.zero : Motion.medium,
    curve: Motion.spatialFast,
    builder: (context, r, child) => builder(context, r.clamp(0, max), child),
    child: child,
  );
}
