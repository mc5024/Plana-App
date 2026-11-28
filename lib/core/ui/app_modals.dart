import 'package:flutter/material.dart';

import '../theme/motion.dart';

/// 全 app 的底部弹层与对话框入口:参数与 [showModalBottomSheet] / [showDialog]
/// 一一对应(调用点只换个函数名),只多做两件事 ——
///   · 换成 iOS 的节奏:弹层弹簧形状升起、收得更快([Motion.sheet]);
///     对话框像系统提示框那样淡入并从略大缩回原尺寸([Motion.dialog]);
///   · 照顾「减弱动态效果」:弹层不滑、对话框不缩,都只淡入淡出。
///
/// 主题管不到这两样的动画(BottomSheetThemeData / DialogThemeData 没有动画项),
/// 只能从入口统一。调用方显式传了 sheetAnimationStyle / animationStyle 的照它的来。

/// 见文件头。拖拽下滑关闭、遮罩点击、返回手势都与 [showModalBottomSheet] 相同。
Future<T?> showAppSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  Color? backgroundColor,
  String? barrierLabel,
  double? elevation,
  ShapeBorder? shape,
  Clip? clipBehavior,
  BoxConstraints? constraints,
  Color? barrierColor,
  bool isScrollControlled = false,
  double scrollControlDisabledMaxHeightRatio = 9.0 / 16.0,
  bool useRootNavigator = false,
  bool isDismissible = true,
  bool enableDrag = true,
  bool? showDragHandle,
  bool useSafeArea = false,
  RouteSettings? routeSettings,
  AnimationController? transitionAnimationController,
  Offset? anchorPoint,
  AnimationStyle? sheetAnimationStyle,
  bool? requestFocus,
}) {
  assert(debugCheckHasMediaQuery(context));
  assert(debugCheckHasMaterialLocalizations(context));
  // 与 showModalBottomSheet 的实现逐项对齐,只是推的是 AppSheetRoute
  final navigator = Navigator.of(context, rootNavigator: useRootNavigator);
  final l = MaterialLocalizations.of(context);
  return navigator.push(
    AppSheetRoute<T>(
      reduceMotion: Motion.reduced(context),
      builder: builder,
      capturedThemes: InheritedTheme.capture(
        from: context,
        to: navigator.context,
      ),
      isScrollControlled: isScrollControlled,
      scrollControlDisabledMaxHeightRatio: scrollControlDisabledMaxHeightRatio,
      barrierLabel: barrierLabel ?? l.scrimLabel,
      barrierOnTapHint: l.scrimOnTapHint(l.bottomSheetLabel),
      backgroundColor: backgroundColor,
      elevation: elevation,
      shape: shape,
      clipBehavior: clipBehavior,
      constraints: constraints,
      isDismissible: isDismissible,
      modalBarrierColor:
          barrierColor ?? Theme.of(context).bottomSheetTheme.modalBarrierColor,
      enableDrag: enableDrag,
      showDragHandle: showDragHandle,
      settings: routeSettings,
      transitionAnimationController: transitionAnimationController,
      anchorPoint: anchorPoint,
      useSafeArea: useSafeArea,
      sheetAnimationStyle: sheetAnimationStyle,
      requestFocus: requestFocus,
    ),
  );
}

/// 底部弹层路由:默认走 [Motion.sheet];[reduceMotion] 时位移原地不动,
/// 整张弹层按路由进度淡入淡出。自定义弹层路由(图库面板)也从这里派生。
class AppSheetRoute<T> extends ModalBottomSheetRoute<T> {
  AppSheetRoute({
    required this.reduceMotion,
    required super.builder,
    required super.isScrollControlled,
    super.capturedThemes,
    super.barrierLabel,
    super.barrierOnTapHint,
    super.backgroundColor,
    super.elevation,
    super.shape,
    super.clipBehavior,
    super.constraints,
    super.modalBarrierColor,
    super.isDismissible,
    super.enableDrag,
    super.showDragHandle,
    super.scrollControlDisabledMaxHeightRatio,
    super.settings,
    super.requestFocus,
    super.transitionAnimationController,
    super.anchorPoint,
    super.useSafeArea,
    AnimationStyle? sheetAnimationStyle,
  }) : super(
         sheetAnimationStyle:
             sheetAnimationStyle ??
             (reduceMotion ? Motion.sheetReduced : Motion.sheet),
       );

  /// 推进来那一刻的系统设置。路由的时长在建控制器时就定了,中途改设置也按这个走完。
  final bool reduceMotion;

  static final _fade = CurveTween(curve: Motion.standard);

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => reduceMotion
      ? FadeTransition(opacity: animation.drive(_fade), child: child)
      : child;
}

/// 见文件头。[builder] 造出来的对话框外面套一层进场缩放(减弱动态效果时不套)。
Future<T?> showAppDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  Color? barrierColor,
  String? barrierLabel,
  bool useSafeArea = true,
  bool useRootNavigator = true,
  RouteSettings? routeSettings,
  Offset? anchorPoint,
  TraversalEdgeBehavior? traversalEdgeBehavior,
  bool fullscreenDialog = false,
  bool? requestFocus,
  AnimationStyle? animationStyle,
}) {
  final reduced = Motion.reduced(context);
  return showDialog<T>(
    context: context,
    builder: reduced || fullscreenDialog
        ? builder
        : (context) => _DialogPopIn(child: builder(context)),
    barrierDismissible: barrierDismissible,
    barrierColor: barrierColor,
    barrierLabel: barrierLabel,
    useSafeArea: useSafeArea,
    useRootNavigator: useRootNavigator,
    routeSettings: routeSettings,
    anchorPoint: anchorPoint,
    traversalEdgeBehavior: traversalEdgeBehavior,
    fullscreenDialog: fullscreenDialog,
    requestFocus: requestFocus,
    animationStyle:
        animationStyle ?? (reduced ? Motion.dialogReduced : Motion.dialog),
  );
}

/// 对话框进场:从 [_from] 倍缩回原尺寸(弹簧形状,和淡入同时走完)。
/// 离场不缩放 —— 只淡出,iOS 提示框关掉时也是原地消失。
class _DialogPopIn extends StatefulWidget {
  const _DialogPopIn({required this.child});

  final Widget child;

  @override
  State<_DialogPopIn> createState() => _DialogPopInState();
}

class _DialogPopInState extends State<_DialogPopIn> {
  static const _from = 1.06;

  Animation<double>? _route;
  CurvedAnimation? _curve;
  Animation<double>? _scale;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context)?.animation;
    if (identical(route, _route)) return;
    _route = route;
    _curve?.dispose();
    _curve = route == null
        ? null
        : CurvedAnimation(
            parent: route,
            curve: Motion.emphasized,
            // 反向时停在终值(比例 1),不往回放大
            reverseCurve: const Threshold(0),
          );
    _scale = _curve?.drive(Tween(begin: _from, end: 1));
  }

  @override
  void dispose() {
    _curve?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scale = _scale;
    if (scale == null) return widget.child;
    return ScaleTransition(scale: scale, child: widget.child);
  }
}
