import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import '../../theme/app_theme.dart';
import '../press_scale.dart';

/// 底栏 / 侧轨的一格。
class NavDest {
  const NavDest({required this.icon, required this.label, this.decorate});

  /// Material Symbols 图标(可变字体):未选中描线,选中时填充度从 0 走到 1。
  final IconData icon;
  final String label;

  /// 给图标外面再套一层(角标、同步进度这类),不影响选中动画。
  final Widget Function(Widget icon)? decorate;
}

/// M3 Expressive 底栏。和 [NavigationBar] 的区别全在动效上:
/// - 选中胶囊从图标宽**弹**到 56(M3E 快速空间弹簧,略过头再落定);
/// - 图标是可变字体,选中时填充度、字重一起平滑走过去,不是两张图硬切;
/// - 选中标签换强调字重;按下整格微缩、松手弹回(见 [PressScale])。
///
/// 颜色照读 [NavigationBarTheme]:种子主题有 secondaryContainer 胶囊,浮卡主题
/// 胶囊透明、选中只靠主色图标和字。
class ExpressiveNavigationBar extends StatelessWidget {
  const ExpressiveNavigationBar({
    super.key,
    required this.destinations,
    required this.selectedIndex,
    required this.onDestinationSelected,
  });

  final List<NavDest> destinations;
  final int selectedIndex;
  final ValueChanged<int> onDestinationSelected;

  /// M3E 短底栏的高度(不含底部安全区)。
  static const double height = 64;

  @override
  Widget build(BuildContext context) {
    final nav = NavigationBarTheme.of(context);
    final bottom = MediaQuery.paddingOf(context).bottom;
    return Material(
      color: nav.backgroundColor ?? context.scheme.surfaceContainer,
      child: Padding(
        padding: EdgeInsets.only(bottom: bottom),
        child: SizedBox(
          height: height,
          child: Row(
            children: [
              for (var i = 0; i < destinations.length; i++)
                Expanded(
                  child: _DestinationTile(
                    dest: destinations[i],
                    selected: i == selectedIndex,
                    onTap: () => onDestinationSelected(i),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// M3 Expressive 侧轨(横屏平板)。动效同 [ExpressiveNavigationBar]。
class ExpressiveNavigationRail extends StatelessWidget {
  const ExpressiveNavigationRail({
    super.key,
    required this.destinations,
    required this.selectedIndex,
    required this.onDestinationSelected,
    this.groupAlignment = -.75,
  });

  final List<NavDest> destinations;
  final int selectedIndex;
  final ValueChanged<int> onDestinationSelected;

  /// 同 [NavigationRail.groupAlignment]:-1 顶、0 中、1 底。
  final double groupAlignment;

  static const double width = 88;

  @override
  Widget build(BuildContext context) {
    final rail = NavigationRailTheme.of(context);
    return Material(
      color: rail.backgroundColor ?? context.scheme.surface,
      child: SizedBox(
        width: width,
        child: Align(
          alignment: Alignment(0, groupAlignment),
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < destinations.length; i++)
                  SizedBox(
                    height: 72,
                    child: _DestinationTile(
                      dest: destinations[i],
                      selected: i == selectedIndex,
                      onTap: () => onDestinationSelected(i),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DestinationTile extends StatelessWidget {
  const _DestinationTile({
    required this.dest,
    required this.selected,
    required this.onTap,
  });

  final NavDest dest;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final nav = NavigationBarTheme.of(context);
    final on = <WidgetState>{WidgetState.selected};
    const off = <WidgetState>{};
    final indicator = nav.indicatorColor ?? scheme.secondaryContainer;
    final iconOn =
        nav.iconTheme?.resolve(on)?.color ?? scheme.onSecondaryContainer;
    final iconOff =
        nav.iconTheme?.resolve(off)?.color ?? scheme.onSurfaceVariant;
    final labelBase = context.texts.labelMedium!.copyWith(letterSpacing: 0);
    final labelOn = nav.labelTextStyle?.resolve(on)?.color ?? scheme.onSurface;
    final labelOff =
        nav.labelTextStyle?.resolve(off)?.color ?? scheme.onSurfaceVariant;
    final reduced = Motion.reduced(context);

    return Semantics(
      container: true,
      selected: selected,
      button: true,
      label: dest.label,
      excludeSemantics: true,
      onTap: onTap,
      child: PressScale(
        scale: .94,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              // 胶囊宽度:空间弹簧(会略过头);填充度 / 颜色:效果曲线(不弹)
              TweenAnimationBuilder<double>(
                tween: Tween(end: selected ? 1 : 0),
                duration: reduced ? Duration.zero : Motion.medium,
                curve: Motion.spatialFast,
                builder: (context, s, _) => TweenAnimationBuilder<double>(
                  tween: Tween(end: selected ? 1 : 0),
                  duration: Motion.fast,
                  curve: Motion.standard,
                  builder: (context, f, _) {
                    final icon = Icon(
                      dest.icon,
                      size: 24,
                      fill: f,
                      weight: lerpDouble(400, 600, f),
                      color: Color.lerp(iconOff, iconOn, f),
                    );
                    return SizedBox(
                      width: 64,
                      height: 32,
                      child: Stack(
                        alignment: Alignment.center,
                        clipBehavior: Clip.none,
                        children: [
                          Container(
                            width: lerpDouble(28, 56, s)!.clamp(0.0, 64.0),
                            height: 32,
                            decoration: ShapeDecoration(
                              color: indicator.withValues(
                                alpha: indicator.a * f,
                              ),
                              shape: const StadiumBorder(),
                            ),
                          ),
                          dest.decorate?.call(icon) ?? icon,
                        ],
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 4),
              AnimatedDefaultTextStyle(
                duration: Motion.fast,
                curve: Motion.standard,
                style: labelBase.copyWith(
                  color: selected ? labelOn : labelOff,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
                child: Text(
                  dest.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
