import 'package:flutter/material.dart';

/// M3 Expressive 的弹簧令牌,数值取自官方 `material_ui` 1.11.1 生成的
/// `Springs`(Material Design token 库)。
///
/// 两类:**空间**(位置、尺寸、形状、旋转)带回弹,**效果**(颜色、透明度)
/// 临界阻尼不回弹 —— 透明度、颜色过冲会闪,M3E 也只让空间类弹。
/// 本 app 用 expressive 一套;standard 一套留着给不想弹的地方。
///
/// 给 `AnimationController.animateWith(SpringSimulation(...))` 用,接得住手势
/// 速度。隐式动画(AnimatedFoo)用 [Motion.spatial] 这类同形状的曲线。
abstract final class Springs {
  /// 阻尼比 0.6,固有频率 √800 ≈ 28 rad/s:小件(按钮、开关、选中指示)
  /// 的变形,看得见的一下回弹(约 9%)。
  static final SpringDescription fastSpatial =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 800, ratio: .6);

  /// 阻尼比 0.8,√380 ≈ 19.5 rad/s:中等尺寸的移动 / 展开,轻轻过冲(约 1.5%)。
  static final SpringDescription defaultSpatial =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 380, ratio: .8);

  /// 阻尼比 0.8,√200 ≈ 14 rad/s:整块面板、全屏级的移动。
  static final SpringDescription slowSpatial =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 200, ratio: .8);

  /// 临界阻尼,√3800 ≈ 62 rad/s:小件的颜色 / 透明度。
  static final SpringDescription fastEffects =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 3800, ratio: 1);

  /// 临界阻尼,√1600 = 40 rad/s。
  static final SpringDescription defaultEffects =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 1600, ratio: 1);

  /// 临界阻尼,√800 ≈ 28 rad/s。
  static final SpringDescription slowEffects =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 800, ratio: 1);

  // ---- standard 一套:阻尼比 0.9,几乎不弹 ----

  static final SpringDescription standardFastSpatial =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 1400, ratio: .9);

  static final SpringDescription standardDefaultSpatial =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 700, ratio: .9);

  static final SpringDescription standardSlowSpatial =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 300, ratio: .9);
}

/// M3 Expressive 的圆角阶梯(dp)。新写的组件按这套取,别再随手写 9 / 11 / 13。
///
/// 规范里每档还有「按下变小一档」的用法:按钮、卡片按下时圆角往下走一档,
/// 松手弹回(见 [PressMorphBorder])。
abstract final class Corners {
  static const double none = 0;
  static const double extraSmall = 4;
  static const double small = 8;
  static const double medium = 12;
  static const double large = 16;
  static const double largeIncreased = 20;
  static const double extraLarge = 28;
  static const double extraLargeIncreased = 32;
  static const double extraExtraLarge = 48;

  /// 胶囊 / 圆。
  static const double full = 999;

  static BorderRadius all(double r) => BorderRadius.all(Radius.circular(r));
}

/// M3 Expressive 的「强调」字重:同字号加重,给标题、选中项、关键读数。
///
/// 规范的 emphasized 档:display / headline / title 由 400 / 500 升到 500 / 700,
/// label / body 升到 600 一档。中文字形笔画多,700 以上发糊,封顶 800。
extension EmphasizedText on TextStyle {
  TextStyle get emphasized {
    final w = fontWeight ?? FontWeight.w400;
    final next = switch (w.value) {
      <= 400 => FontWeight.w600,
      <= 500 => FontWeight.w700,
      _ => FontWeight.w800,
    };
    return copyWith(fontWeight: next);
  }
}
