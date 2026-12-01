import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// 动效时长 / 曲线 / 弹簧的统一出口,页面内所有过渡保持一致节奏。
///
/// 节奏按 iOS 的习惯定:小件状态变化 ~250ms、面板与弹层 ~350–450ms、离场比进场快;
/// 进场与展开用弹簧形状的曲线(起步不突兀、主体走得快、尾巴长而软),
/// 不用 M3 那种一上来就冲出去的强减速。
///
/// 单独成文件(app_theme 原样转出去):转场构造器要用 [Motion.reduced],
/// 而主题又要引转场构造器,放在 app_theme 里会绕成环。
abstract final class Motion {
  // ---- 时长 ----

  /// 离场、收起、按压回弹:收得快,走了就别在路上磨蹭。
  static const Duration quick = Duration(milliseconds: 150);

  /// 小件原地变化(颜色、透明度、描边、图标互换)。
  static const Duration fast = Duration(milliseconds: 250);

  /// 展开收起、面板里的内容切换。
  static const Duration medium = Duration(milliseconds: 350);

  /// 整块面板、弹层进场。
  static const Duration slow = Duration(milliseconds: 450);

  // ---- 曲线 ----

  /// 原地变化:Core Animation 的默认计时函数(0.25, 0.1, 0.25, 1)。
  /// 两头都缓,起步比 easeInOut 利落,点了立刻看得见在动。
  static const Curve standard = Cubic(0.25, 0.1, 0.25, 1.0);

  /// 进场 / 展开:无回弹弹簧(≈ SwiftUI `.smooth`)。名字沿用旧的,省得调用点跟着改。
  static const Curve emphasized = SpringCurve.smooth;

  /// 跟手的小件(选中、开关、按压松开):带一丝几乎看不出的回弹(≈ SwiftUI `.snappy`)。
  static const Curve snappy = SpringCurve.snappy;

  // ---- M3 Expressive 空间弹簧 ----
  // 位置、尺寸、形状、旋转用;颜色 / 透明度照旧走 [standard] 或 [emphasized]
  // (这几条会过冲,拿去驱动透明度会超过 1)。物理弹簧见 [Springs]。

  /// M3E 默认空间弹簧(阻尼比 0.8)的形状:展开、移动、变形落定前轻轻过冲一下。
  /// 配 [medium]。
  static const Curve spatial = SpringCurve.expressive;

  /// M3E 快速空间弹簧(阻尼比 0.6):按钮变形、选中指示、图标切换这类小件,
  /// 一下看得见的回弹。配 [fast] / [medium]。
  static const Curve spatialFast = SpringCurve.expressiveFast;

  /// M3E 慢速空间弹簧(阻尼比 0.8,频率低):整块面板、大图的移动。配 [slow]。
  static const Curve spatialSlow = SpringCurve.expressiveSlow;

  // ---- 物理弹簧 ----
  // 给 AnimationController.animateWith 用:接得住手势松手时的速度,
  // 中途再触发也是从当前位置、当前速度接着走,不会跳。

  /// 无回弹,约 0.4s 落定。
  static final SpringDescription smoothSpring =
      SpringDescription.withDurationAndBounce(
        duration: const Duration(milliseconds: 400),
      );

  /// 轻回弹,约 0.3s 落定。
  static final SpringDescription snappySpring =
      SpringDescription.withDurationAndBounce(
        duration: const Duration(milliseconds: 300),
        bounce: .15,
      );

  // ---- 弹层 ----

  /// 底部弹层:弹簧形状升起,收起更快、起步就走、轻轻落出屏外。
  /// (反向时 CurvedAnimation 拿 reverseCurve 从 1 往 0 取值,easeIn 在这里
  /// 看起来是先快后慢。)拖拽下滑照旧跟手,松手后接着这条曲线走完。
  static const AnimationStyle sheet = AnimationStyle(
    duration: slow,
    reverseDuration: Duration(milliseconds: 250),
    curve: emphasized,
    reverseCurve: Curves.easeIn,
  );

  /// 「减弱动态效果」下的底部弹层:不滑,原地淡入淡出(淡化由路由来画)。
  /// 位移曲线在 0 之后立刻到位,反向时一直停在原位直到最后一帧。
  static const AnimationStyle sheetReduced = AnimationStyle(
    duration: fast,
    reverseDuration: quick,
    curve: Threshold(0),
    reverseCurve: Threshold(0),
  );

  /// 对话框:像 iOS 提示框那样淡入 + 从略大缩回原尺寸(缩放由 showAppDialog 加);
  /// 离场只淡出、不缩放,在整段的前 65% 里走完 —— 遮罩按路由时长照常淡掉。
  static const AnimationStyle dialog = AnimationStyle(
    duration: Duration(milliseconds: 260),
    curve: Curves.easeOut,
    reverseCurve: Interval(.35, 1),
  );

  /// 「减弱动态效果」下的对话框:只淡入淡出。
  static const AnimationStyle dialogReduced = AnimationStyle(
    duration: Duration(milliseconds: 200),
    curve: Curves.easeOut,
    reverseCurve: Curves.easeOut,
  );

  // ---- 减弱动态效果 ----

  /// 系统要求减少动效:iOS「减弱动态效果」(Flutter 里是 reduceMotion),
  /// 或安卓「移除动画」(disableAnimations)。全 app 只认这一个判断。
  ///
  /// 开着时:路由与弹层改交叉淡化、对话框不缩放、按压不缩、装饰性循环动画停掉;
  /// 小件的颜色 / 透明度变化照旧(它们不是「运动」)。
  static bool reduced(BuildContext context) =>
      (MediaQuery.maybeReduceMotionOf(context) ?? false) ||
      (MediaQuery.maybeDisableAnimationsOf(context) ?? false);

  /// 拿不到 context 的地方(路由时长这类 getter)直接读平台设置,与 [reduced] 同源。
  static bool get reducedGlobally {
    final f = WidgetsBinding.instance.platformDispatcher.accessibilityFeatures;
    return f.reduceMotion || f.disableAnimations;
  }
}

/// 装饰性循环动画(骨架呼吸这类)的起停:平时循环,「减弱动态效果」时停在 [rest]。
/// 在 didChangeDependencies 里调 —— 系统设置中途改了会再走一遍。
/// 只给纯装饰的循环用;转圈、进度这种「还在跑」的信号别停。
extension MotionLoop on AnimationController {
  void loopUnlessReduced(
    BuildContext context, {
    bool reverse = false,
    double rest = .5,
  }) {
    if (Motion.reduced(context)) {
      stop();
      value = rest;
    } else if (!isAnimating) {
      repeat(reverse: reverse);
    }
  }
}

/// 弹簧曲线:一根从静止出发的阻尼弹簧(0 → 1)的位移,压进 [0, 1] 的时间轴。
///
/// 隐式动画只收「定长 + Curve」,接不了真弹簧;这条曲线取同一根弹簧在这段时长里
/// 的形状 —— 起步速度为 0(不会一下子跳出去)、前半段走掉大部分、尾巴软着陆。
/// 要接手势速度、中途改目标的地方用 [Motion.smoothSpring] 那类物理弹簧。
///
/// [omega] 是以整段时长为单位的固有频率:取到弹簧在终点前已收敛到 1% 以内,
/// 末端按 x(1) 归一化,抹掉残差,保证正好停在 1。
class SpringCurve extends Curve {
  const SpringCurve({this.dampingRatio = 1, this.omega = 7.5})
    : assert(dampingRatio > 0 && dampingRatio <= 1),
      assert(omega > 0);

  /// 临界阻尼,无回弹。
  static const smooth = SpringCurve();

  /// 阻尼比 0.85(SwiftUI `.snappy` 的 bounce 0.15),过冲不到 1%。
  static const snappy = SpringCurve(dampingRatio: .85, omega: 9);

  /// 阻尼比 0.7(SwiftUI `.bouncy`),一次看得见的回弹、约 5% —— 只给庆祝这类
  /// 一次性的时刻,日常交互别用。
  static const bouncy = SpringCurve(dampingRatio: .7, omega: 10);

  /// M3E 默认空间弹簧(阻尼比 0.8、√380 rad/s)按 350ms 取形,过冲约 1.5%。
  static const expressive = SpringCurve(dampingRatio: .8, omega: 6.8);

  /// M3E 快速空间弹簧(阻尼比 0.6、√800 rad/s)按 300ms 取形,过冲约 9%。
  static const expressiveFast = SpringCurve(dampingRatio: .6, omega: 8.5);

  /// M3E 慢速空间弹簧(阻尼比 0.8、√200 rad/s)按 450ms 取形。
  static const expressiveSlow = SpringCurve(dampingRatio: .8, omega: 6.4);

  /// 把一根物理弹簧按 [duration] 取形:阻尼比照抄,频率换算到这段时长。
  /// 时长取短了尾巴会被截(终点仍按 x(1) 归一化,不跳),取长了尾巴拖着不动。
  factory SpringCurve.fit(SpringDescription spring, Duration duration) {
    final w = math.sqrt(spring.stiffness / spring.mass);
    final z = spring.damping / (2 * math.sqrt(spring.stiffness * spring.mass));
    return SpringCurve(
      dampingRatio: z.clamp(.05, 1.0),
      omega: w * duration.inMicroseconds / Duration.microsecondsPerSecond,
    );
  }

  final double dampingRatio;
  final double omega;

  double _x(double t) {
    final z = dampingRatio, w = omega;
    if (z >= 1) return 1 - math.exp(-w * t) * (1 + w * t);
    final wd = w * math.sqrt(1 - z * z);
    return 1 -
        math.exp(-z * w * t) *
            (math.cos(wd * t) + z * w / wd * math.sin(wd * t));
  }

  @override
  double transformInternal(double t) => _x(t) / _x(1);
}
