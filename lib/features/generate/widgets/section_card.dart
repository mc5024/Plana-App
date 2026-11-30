import 'package:flutter/material.dart';

import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/ui/expressive/pressed_builder.dart';
import 'common.dart';

/// 创作页折叠卡的统一骨架:
/// 头部一行(图标·标题·徽章·内联元素·动作按钮·chevron),
/// 展开体用 AnimatedSize + FadeTransition 过渡。
///
/// M3 Expressive:形状跟着状态走 —— 收起时是接近胶囊的大圆角([collapsedRadius]),
/// 展开后收成 [expandedRadius] 装内容;圆角和 chevron 的翻转都走快速空间弹簧,
/// 展开时 chevron 落进一个色块里、标题换强调字重。
class SectionCard extends StatelessWidget {
  const SectionCard({
    super.key,
    required this.icon,
    required this.title,
    this.badge,
    this.inline = const [],
    this.actions = const [],
    this.expanded = false,
    this.onHeaderTap,
    this.body,
    this.muted = false,
    this.reorderIndex,
    this.chevronPlaceholder = false,
  });

  final IconData icon;
  final String title;
  final Widget? badge;

  /// 头部标题与动作之间的内联元素(mini 缩略图、"未启用"等)
  final List<Widget> inline;
  final List<Widget> actions;
  final bool expanded;
  final VoidCallback? onHeaderTap;
  final Widget? body;

  /// 禁用观感(如图生图启用时的 Vibe 卡)
  final bool muted;

  /// 非空时卡头可长按拖拽调序(挂头部不挂展开体,避免抢输入框/滑杆手势)。
  final int? reorderIndex;

  /// 不可展开(onHeaderTap 为空)时,仍画一个静态 chevron 占位,
  /// 让卡头与其它可展开卡在视觉上对齐(如空角色卡)。不接手势、不旋转。
  final bool chevronPlaceholder;

  /// 收起 / 展开时的圆角。提示词卡、拖动调序时的投影跟着用这两个数。
  static const double collapsedRadius = Corners.extraLarge;
  static const double expandedRadius = Corners.largeIncreased;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final titleColor = muted ? scheme.onSurfaceVariant : scheme.onSurface;
    final open = expanded && body != null;
    Widget header = InkWell(
      onTap: onHeaderTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(15, 13, 13, 13),
        child: Row(
          children: [
            // 卡头高度下限 = 动作按钮的高度(RoundIconBtn 36 / RefEnableToggle 38)。
            // 各卡的动作按钮数量不一,没有按钮的卡收起来会明显
            // 比 LoRA / 重绘放大矮一截 —— 撑一格,所有卡收起时一样高。
            const SizedBox(height: 38),
            SkinIcon(icon),
            const SizedBox(width: 9),
            // 标题放不下时省略,内联元素靠右不让
            Expanded(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Flexible(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            title,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: context.texts.bodyLarge!.copyWith(
                              fontWeight: open
                                  ? FontWeight.w700
                                  : FontWeight.w600,
                              color: titleColor,
                            ),
                          ),
                        ),
                        if (badge != null) ...[
                          const SizedBox(width: 8),
                          badge!,
                        ],
                      ],
                    ),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(width: 8),
                      for (final w in inline) ...[w, const SizedBox(width: 6)],
                    ],
                  ),
                ],
              ),
            ),
            for (final a in actions) ...[a, const SizedBox(width: 6)],
            if (onHeaderTap != null)
              _Chevron(open: expanded)
            else if (chevronPlaceholder)
              SizedBox.square(
                dimension: _Chevron.size,
                child: Icon(Icons.expand_more, size: 22, color: scheme.outline),
              ),
          ],
        ),
      ),
    );
    final idx = reorderIndex;
    if (idx != null) {
      header = ReorderableDelayedDragStartListener(index: idx, child: header);
    }
    return SpringRadius(
      radius: open ? expandedRadius : collapsedRadius,
      max: collapsedRadius,
      builder: (context, r, child) => Lifted(
        radius: BorderRadius.circular(r),
        child: Material(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(r),
          clipBehavior: Clip.antiAlias,
          child: child,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          header,
          ExpandBody(
            expanded: open,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
              child: body ?? const SizedBox(width: double.infinity),
            ),
          ),
        ],
      ),
    );
  }
}

/// 卡头右端的展开箭头。展开时落进一个次级色的圆里、翻转 180°;翻转走空间弹簧
/// (略过头再落定),色块淡入走效果曲线(不弹)。
class _Chevron extends StatelessWidget {
  const _Chevron({required this.open});

  final bool open;

  static const double size = 30;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final reduced = Motion.reduced(context);
    return AnimatedContainer(
      duration: Motion.fast,
      curve: Motion.standard,
      width: size,
      height: size,
      decoration: ShapeDecoration(
        color: open
            ? scheme.secondaryContainer
            : scheme.secondaryContainer.withValues(alpha: 0),
        shape: const CircleBorder(),
      ),
      child: AnimatedRotation(
        turns: open ? .5 : 0,
        duration: reduced ? Duration.zero : Motion.medium,
        curve: Motion.spatial,
        child: Icon(
          Icons.expand_more,
          size: 22,
          color: open ? scheme.onSecondaryContainer : scheme.outline,
        ),
      ),
    );
  }
}
