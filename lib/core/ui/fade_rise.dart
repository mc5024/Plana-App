import 'package:flutter/widgets.dart';

import '../theme/motion.dart';

/// 「淡入 + 从下面轻轻浮上来」:浮动胶囊、底部 dock、滑杆条这类从下沿冒出来的小件,
/// 给 AnimatedSwitcher 当 transitionBuilder(见 [FadeRise.transition])。
///
/// 原先四五处各写一份 Fade + Slide,上移距离和曲线各不相同;收到这里,配
/// `switchInCurve: Motion.emphasized` / `switchOutCurve: Motion.standard` 用。
/// 「减弱动态效果」开着时只淡不移(结构不变,开关切换时子树不重建)。
class FadeRise extends StatelessWidget {
  const FadeRise({
    super.key,
    required this.animation,
    required this.child,
    this.dy = .3,
  });

  /// AnimatedSwitcher.transitionBuilder 的写法。[dy] 是起点相对自身高度的下移比例。
  static AnimatedSwitcherTransitionBuilder transition({double dy = .3}) =>
      (child, animation) =>
          FadeRise(animation: animation, dy: dy, child: child);

  final Animation<double> animation;
  final Widget child;
  final double dy;

  static const _still = AlwaysStoppedAnimation(Offset.zero);

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: animation,
    child: SlideTransition(
      position: Motion.reduced(context)
          ? _still
          : animation.drive(
              Tween<Offset>(begin: Offset(0, dy), end: Offset.zero),
            ),
      child: child,
    ),
  );
}
