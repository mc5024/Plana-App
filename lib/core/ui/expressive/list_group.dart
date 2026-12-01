import 'package:flutter/material.dart';

import '../../theme/app_skin.dart';
import '../../theme/app_theme.dart';
import '../shapes/shapes.dart';

/// M3 Expressive 的分组列表(Android 16 设置页那种):一组里的几行各是一块
/// 圆角卡,中间只留 2dp 缝;整组外侧大圆角(20),组内相邻处小圆角(4)。
/// 比一行一张独立卡片更紧凑,一眼看得出哪几项是一伙的。
///
/// 每块自带 Material 并按自己的形状裁切,子项里的 InkWell 按压高亮不会溢出
/// 圆角。浮卡样式下每块照旧描发丝边。
class ListGroup extends StatelessWidget {
  const ListGroup({
    super.key,
    required this.children,
    this.color,
    this.outerRadius = Corners.largeIncreased,
    this.innerRadius = Corners.extraSmall,
  });

  final List<Widget> children;

  /// 块底色;默认卡片色(surfaceContainerLow)。
  final Color? color;
  final double outerRadius;
  final double innerRadius;

  /// 块与块之间的缝。
  static const double gap = 2;

  @override
  Widget build(BuildContext context) {
    final n = children.length;
    final edge = context.skin.edge;
    final fill = color ?? context.scheme.surfaceContainerLow;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < n; i++)
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : gap),
            child: Material(
              color: fill,
              clipBehavior: Clip.antiAlias,
              shape: RoundedRectangleBorder(
                side: edge == null ? BorderSide.none : BorderSide(color: edge),
                borderRadius: BorderRadius.vertical(
                  top: Radius.circular(i == 0 ? outerRadius : innerRadius),
                  bottom: Radius.circular(
                    i == n - 1 ? outerRadius : innerRadius,
                  ),
                ),
              ),
              child: children[i],
            ),
          ),
      ],
    );
  }
}

/// 放在 M3 Expressive 形状里的图标(列表行首、卡头)。
///
/// 默认形状是「四瓣曲奇」—— 比圆多一点性格,又比星形、花形安静,整列排下来
/// 不乱。种子主题用 primaryContainer 底;浮卡样式实心主色底(和它卡头图标的
/// 主色方块是一个意思)。
class ShapeIcon extends StatelessWidget {
  const ShapeIcon(
    this.icon, {
    super.key,
    this.size = 40,
    this.shape,
    this.color,
    this.iconColor,
  });

  final IconData icon;
  final double size;

  /// 默认 [MaterialShapes.cookie4Sided]。
  final RoundedPolygon? shape;
  final Color? color;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final float = context.skin.float;
    return SizedBox.square(
      dimension: size,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: color ?? (float ? scheme.primary : scheme.primaryContainer),
          shape: MaterialShapeBorder(
            shape: shape ?? MaterialShapes.cookie4Sided,
          ),
        ),
        child: Icon(
          icon,
          size: (size * .5).roundToDouble(),
          color:
              iconColor ??
              (float ? scheme.onPrimary : scheme.onPrimaryContainer),
        ),
      ),
    );
  }
}
