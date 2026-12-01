import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

/// M3 Expressive 按钮的形状:平时胶囊,按下圆角收成「圆角矩形」,松手弹回;
/// 可切换的按钮选中后停在两者之间(更方一点)。
///
/// 圆角按**短边的比例**算,不写死 dp:同一套主题既管 32 高的小按钮,也管
/// 56 高的「生成」。规范里 40 高按下 8dp、56 高按下 12dp,都在短边的 0.2 上下。
///
/// [squeeze] 是形状进度:0 胶囊,1 按下。两个 [PressMorphBorder] 之间插值只插 [squeeze],
/// 所以 Material 的形状过渡(ButtonStyle.animationDuration)走出来的是连续
/// 变形,不是两种边框交叉淡化。和 [StadiumBorder] 之间也能插(当成 squeeze = 0)。
@immutable
class PressMorphBorder extends OutlinedBorder {
  const PressMorphBorder({
    super.side,
    this.squeeze = 0,
    this.pressedRatio = .2,
  });

  /// 平时(胶囊)。
  static const rest = PressMorphBorder();

  /// 按下。
  static const pressed = PressMorphBorder(squeeze: 1);

  /// 可切换按钮的选中态:圆角约为短边的 0.3(规范 40 高选中 12dp)。
  static const selected = PressMorphBorder(squeeze: 2 / 3);

  /// 0 胶囊 → 1 按下。允许略出界(弹簧过冲),圆角会夹在合理范围里。
  final double squeeze;

  /// 按下时圆角占短边的比例。
  final double pressedRatio;

  double _radius(Rect rect) {
    final s = rect.shortestSide;
    final ratio = lerpDouble(.5, pressedRatio, squeeze)!.clamp(0.0, .5);
    return s * ratio;
  }

  RRect _rrect(Rect rect) =>
      RRect.fromRectAndRadius(rect, Radius.circular(_radius(rect)));

  @override
  EdgeInsetsGeometry get dimensions => EdgeInsets.all(side.strokeInset);

  @override
  ShapeBorder scale(double s) => PressMorphBorder(
    side: side.scale(s),
    squeeze: squeeze,
    pressedRatio: pressedRatio,
  );

  @override
  PressMorphBorder copyWith({BorderSide? side, double? squeeze}) =>
      PressMorphBorder(
        side: side ?? this.side,
        squeeze: squeeze ?? this.squeeze,
        pressedRatio: pressedRatio,
      );

  @override
  ShapeBorder? lerpFrom(ShapeBorder? a, double t) {
    if (a is PressMorphBorder) {
      return PressMorphBorder(
        side: BorderSide.lerp(a.side, side, t),
        squeeze: lerpDouble(a.squeeze, squeeze, t)!,
        pressedRatio: lerpDouble(a.pressedRatio, pressedRatio, t)!,
      );
    }
    if (a is StadiumBorder) {
      return PressMorphBorder(
        side: BorderSide.lerp(a.side, side, t),
        squeeze: lerpDouble(0, squeeze, t)!,
        pressedRatio: pressedRatio,
      );
    }
    return super.lerpFrom(a, t);
  }

  @override
  ShapeBorder? lerpTo(ShapeBorder? b, double t) {
    if (b is PressMorphBorder) {
      return PressMorphBorder(
        side: BorderSide.lerp(side, b.side, t),
        squeeze: lerpDouble(squeeze, b.squeeze, t)!,
        pressedRatio: lerpDouble(pressedRatio, b.pressedRatio, t)!,
      );
    }
    if (b is StadiumBorder) {
      return PressMorphBorder(
        side: BorderSide.lerp(side, b.side, t),
        squeeze: lerpDouble(squeeze, 0, t)!,
        pressedRatio: pressedRatio,
      );
    }
    return super.lerpTo(b, t);
  }

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) {
    final r = _rrect(rect);
    return Path()..addRRect(r.inflate(side.strokeOffset / 2 - side.width));
  }

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) =>
      Path()..addRRect(_rrect(rect));

  @override
  void paintInterior(
    Canvas canvas,
    Rect rect,
    Paint paint, {
    TextDirection? textDirection,
  }) {
    canvas.drawRRect(_rrect(rect), paint);
  }

  @override
  bool get preferPaintInterior => true;

  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) {
    if (side.style == BorderStyle.none) return;
    final r = _rrect(rect).inflate(side.strokeOffset / 2);
    canvas.drawRRect(r, side.toPaint());
  }

  @override
  bool operator ==(Object other) =>
      other is PressMorphBorder &&
      other.side == side &&
      other.squeeze == squeeze &&
      other.pressedRatio == pressedRatio;

  @override
  int get hashCode => Object.hash(side, squeeze, pressedRatio);

  @override
  String toString() =>
      'PressMorphBorder(squeeze: ${squeeze.toStringAsFixed(2)}, $side)';
}

/// 主题里按钮形状的取法:按下收、(可切换的)选中半收、其余胶囊。
WidgetStateProperty<OutlinedBorder> pressMorphShape({bool toggle = false}) =>
    WidgetStateProperty.resolveWith((s) {
      if (s.contains(WidgetState.pressed)) return PressMorphBorder.pressed;
      if (toggle && s.contains(WidgetState.selected)) {
        return PressMorphBorder.selected;
      }
      return PressMorphBorder.rest;
    });
