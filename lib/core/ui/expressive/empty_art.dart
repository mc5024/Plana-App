import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../theme/app_theme.dart';
import '../shapes/shapes.dart';

/// 空状态的插画位:图标放进一个 M3 Expressive 大形状里。
///
/// 出现时形状转着弹进来(慢速空间弹簧,略过头再落定),图标保持正立只做缩放,
/// 只播一次,之后静止 —— 空页面上一直转的东西会抢眼,也费电。
/// 「减弱动态效果」时直接静态出现。
///
/// 颜色走次级色(secondaryContainer):空状态该安静,但比一个灰线图标多点温度。
class EmptyArt extends StatelessWidget {
  const EmptyArt(this.icon, {super.key, this.size = 88, this.shape});

  final IconData icon;
  final double size;

  /// 默认 [MaterialShapes.cookie9Sided]。
  final RoundedPolygon? shape;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final blob = DecoratedBox(
      decoration: ShapeDecoration(
        color: scheme.secondaryContainer,
        shape: MaterialShapeBorder(shape: shape ?? MaterialShapes.cookie9Sided),
      ),
    );
    final glyph = Icon(
      icon,
      size: (size * .42).roundToDouble(),
      color: scheme.onSecondaryContainer,
    );
    if (Motion.reduced(context)) {
      return SizedBox.square(
        dimension: size,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Positioned.fill(child: blob),
            glyph,
          ],
        ),
      );
    }
    // 位移类(旋转、缩放)走空间弹簧;透明度单独走效果曲线,不跟着过冲
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Motion.slow,
      curve: Motion.standard,
      builder: (context, fade, child) => Opacity(opacity: fade, child: child),
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: 1),
        duration: const Duration(milliseconds: 700),
        curve: Motion.spatialSlow,
        builder: (context, t, _) => SizedBox.square(
          dimension: size,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Positioned.fill(
                child: Transform.rotate(
                  angle: (1 - t) * -math.pi / 3,
                  child: Transform.scale(scale: .55 + .45 * t, child: blob),
                ),
              ),
              Transform.scale(scale: .7 + .3 * t, child: glyph),
            ],
          ),
        ),
      ),
    );
  }
}
