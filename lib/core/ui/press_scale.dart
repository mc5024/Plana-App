import 'dart:async';

import 'package:flutter/gestures.dart' show kPressTimeout, kTouchSlop;
import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

import '../theme/expressive.dart';
import '../theme/motion.dart';

/// 按下微缩、松手弹回 —— iOS 上显眼可点件(主按钮、图库/灵感卡片、胶片条、
/// 底栏)的按压反馈,替代水波。普通列表行、图标按钮只有主题给的按压高亮,不用它。
///
/// 只听原始指针(Listener),**不进手势竞技场**:包在 InkWell / GestureDetector /
/// Draggable 外面,点按、长按、拖动、滚动照旧归它们。
///   · 按下先等 [kPressTimeout](与 InkWell 按压高亮同一个延迟)再缩:滚动列表里
///     手指一落就划走的,卡片不会跟着闪一下;
///   · 没等到就抬起(快速轻点)补一下「缩 — 弹」,轻点也看得见;
///   · 手指挪出 [kTouchSlop] 视为滚动 / 拖动,立刻弹回;
///   · 缩放走物理弹簧,中途反复按也是接着当前位置和速度走,不跳。
///
/// 控制器按需建:一屏几十张卡片,从没被按过的不占 Ticker。不缩时比例恒为 1,
/// 不建变换层。「减弱动态效果」开着时不缩(按压高亮照旧)。
class PressScale extends StatefulWidget {
  const PressScale({
    super.key,
    required this.child,
    this.scale = .97,
    this.enabled = true,
  });

  final Widget child;

  /// 按到底的比例。卡片、按钮 0.96–0.98;底栏这种小件可以再深一点。
  final double scale;

  /// 关掉时原样递出 child(按钮禁用、多选拖选中等场合)。
  final bool enabled;

  @override
  State<PressScale> createState() => _PressScaleState();
}

class _PressScaleState extends State<PressScale>
    with SingleTickerProviderStateMixin {
  /// 按压缩下去:临界阻尼,快而不弹。
  static final _down = SpringDescription.withDurationAndBounce(
    duration: const Duration(milliseconds: 200),
  );

  static const _tolerance = Tolerance(distance: 1e-4, velocity: 1e-3);

  AnimationController? _c;
  int? _pointer;
  Offset _origin = Offset.zero;
  Timer? _delay;

  AnimationController _ensure() {
    final c = _c;
    if (c != null) return c;
    // 首次按下才建;换进来要重建一次,把常量比例换成控制器
    setState(() {});
    return _c = AnimationController.unbounded(vsync: this, value: 1);
  }

  void _springTo(double target, SpringDescription spring) {
    final c = _ensure();
    c.animateWith(
      SpringSimulation(
        spring,
        c.value,
        target,
        c.velocity,
        tolerance: _tolerance,
        snapToEnd: true,
      ),
    );
  }

  void _press() => _springTo(widget.scale, _down);

  void _release() {
    final c = _c;
    if (c == null || (c.value == 1 && !c.isAnimating)) return;
    // M3 Expressive 快速空间弹簧:弹回时略过头一点再落定,手感更「活」
    _springTo(1, Springs.fastSpatial);
  }

  /// 轻点:没等到按压延迟就抬起了,补一下缩到底再弹回。
  void _tap() {
    final c = _ensure();
    unawaited(
      c
          .animateTo(
            widget.scale,
            duration: const Duration(milliseconds: 90),
            curve: Curves.easeOut,
          )
          // 被新一次按下打断时不会走到这里(TickerFuture 只在正常走完时完成)
          .whenComplete(() {
            if (mounted && _pointer == null) _release();
          }),
    );
  }

  void _onDown(PointerDownEvent e) {
    if (_pointer != null) return; // 只认第一根手指
    _pointer = e.pointer;
    _origin = e.position;
    _delay = Timer(kPressTimeout, _press);
  }

  void _onMove(PointerMoveEvent e) {
    if (e.pointer != _pointer) return;
    if ((e.position - _origin).distance > kTouchSlop) _end(tapped: false);
  }

  void _onUp(PointerUpEvent e) {
    if (e.pointer == _pointer) _end(tapped: true);
  }

  void _onCancel(PointerCancelEvent e) {
    if (e.pointer == _pointer) _end(tapped: false);
  }

  void _end({required bool tapped}) {
    final pending = _delay?.isActive ?? false;
    _delay?.cancel();
    _delay = null;
    _pointer = null;
    if (pending) {
      if (tapped) _tap();
    } else {
      _release();
    }
  }

  @override
  void didUpdateWidget(PressScale old) {
    super.didUpdateWidget(old);
    if (!widget.enabled && old.enabled) {
      _end(tapped: false);
      _c?.value = 1;
    }
  }

  @override
  void dispose() {
    _delay?.cancel();
    _c?.dispose();
    super.dispose();
  }

  static const _rest = AlwaysStoppedAnimation<double>(1);

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled || Motion.reduced(context)) {
      // 结构不变,只是不接指针、不缩:开关切换时 child 不会被拆掉重建
      return Listener(
        child: ScaleTransition(scale: _rest, child: widget.child),
      );
    }
    return Listener(
      onPointerDown: _onDown,
      onPointerMove: _onMove,
      onPointerUp: _onUp,
      onPointerCancel: _onCancel,
      child: ScaleTransition(scale: _c ?? _rest, child: widget.child),
    );
  }
}
