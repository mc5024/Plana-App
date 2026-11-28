/// iOS 二级页转场:平时就是系统那套(右侧滑入、底页视差、左缘跟手返回),
/// 只在「减弱动态效果」开着时改成交叉淡化。
///
/// 淡化版**不丢左缘返回手势**:仍把页面交给 Cupertino 那层手势识别器,只是喂给它
/// 静止的位移动画(页面不滑),外面再按路由进度淡入淡出 —— 手指往右拖,页面跟着
/// 手指淡出,松手照常决定退不退。
library;

import 'package:flutter/cupertino.dart';

import '../theme/motion.dart';

class IOSPageTransitionsBuilder extends PageTransitionsBuilder {
  const IOSPageTransitionsBuilder();

  static const _cupertino = CupertinoPageTransitionsBuilder();

  // 时长在路由每次进出前读一次(MaterialPageRoute.didPush / didPop),
  // 拿不到 context,直接读平台设置。
  @override
  Duration get transitionDuration =>
      Motion.reducedGlobally ? Motion.medium : _cupertino.transitionDuration;

  @override
  Duration get reverseTransitionDuration => Motion.reducedGlobally
      ? Motion.medium
      : _cupertino.reverseTransitionDuration;

  @override
  DelegatedTransitionBuilder? get delegatedTransition => _delegated;

  /// 底下那层(多是弹层)跟着上面的新页让位;减弱动态效果时原地不动。
  static Widget? _delegated(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    bool allowSnapshotting,
    Widget? child,
  ) => Motion.reduced(context)
      ? child
      : CupertinoPageTransition.delegatedTransition(
          context,
          animation,
          secondaryAnimation,
          allowSnapshotting,
          child,
        );

  static final _fade = CurveTween(curve: Motion.standard);

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final reduced = Motion.reduced(context);
    // 两种模式结构一样(淡化层常驻,平时恒为 1、不建图层):系统设置中途切换时
    // 栈里的页面不会被拆掉重建,滚动位置、输入框内容都还在。
    return FadeTransition(
      opacity: !reduced
          ? kAlwaysCompleteAnimation
          // 拖着返回时跟手走线性,不然手指和透明度对不上
          : route.popGestureInProgress
          ? animation
          : animation.drive(_fade),
      child: CupertinoRouteTransitionMixin.buildPageTransitions(
        route,
        context,
        reduced ? kAlwaysCompleteAnimation : animation,
        reduced ? kAlwaysDismissedAnimation : secondaryAnimation,
        child,
      ),
    );
  }
}
