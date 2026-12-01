import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../theme/app_theme.dart';
import '../../util/haptics.dart';

/// M3 Expressive 的连接式按钮组,替代 [SegmentedButton]。
///
/// 和分段按钮的区别:各段是分开的圆角块,中间留 2dp 缝;外侧两端是胶囊头,
/// 里侧圆角 8dp,按下时里侧收到 4dp;**选中的那段四角全圆**(变成胶囊)、实心
/// 主色。选中靠「形状 + 颜色」两条线索表达,所以默认不再画对勾。形状变化走
/// M3E 快速空间弹簧(带一下回弹),颜色走效果曲线(不弹)。
///
/// 接口照抄 [SegmentedButton](segments / selected / onSelectionChanged /
/// multiSelectionEnabled / emptySelectionAllowed / style),调用点换个类名就行。
/// [style] 只认 visualDensity、textStyle、padding、backgroundColor、
/// foregroundColor(按 selected / disabled 解析)。
///
/// 宽度规则也照分段按钮:各段等宽,取最宽那段的固有宽;父级给的最小宽更大时
/// (撑满一行)平分,给的最大宽不够时压窄。
class ButtonGroup<T> extends StatelessWidget {
  const ButtonGroup({
    super.key,
    required this.segments,
    required this.selected,
    this.onSelectionChanged,
    this.multiSelectionEnabled = false,
    this.emptySelectionAllowed = false,
    this.showSelectedIcon = false,
    this.selectedIcon,
    this.style,
    this.expandedInsets,
  }) : assert(segments.length > 0);

  final List<ButtonSegment<T>> segments;
  final Set<T> selected;
  final ValueChanged<Set<T>>? onSelectionChanged;
  final bool multiSelectionEnabled;
  final bool emptySelectionAllowed;

  /// 选中段的图标换成对勾(或 [selectedIcon])。默认关:选中已经有形状变化。
  final bool showSelectedIcon;
  final Widget? selectedIcon;
  final ButtonStyle? style;

  /// 非 null 时撑满可用宽度(再扣掉这圈边距),同 [SegmentedButton.expandedInsets]。
  final EdgeInsets? expandedInsets;

  /// 两段之间的缝。
  static const double gap = 2;

  void _tap(T value) {
    final cb = onSelectionChanged;
    if (cb == null) return;
    final on = selected.contains(value);
    Set<T>? next;
    if (multiSelectionEnabled) {
      if (on) {
        if (selected.length > 1 || emptySelectionAllowed) {
          next = {...selected}..remove(value);
        }
      } else {
        next = {...selected, value};
      }
    } else if (on) {
      if (emptySelectionAllowed) next = <T>{};
    } else {
      next = {value};
    }
    if (next == null) return;
    Haptics.selection();
    cb(next);
  }

  @override
  Widget build(BuildContext context) {
    final density = style?.visualDensity ?? Theme.of(context).visualDensity;
    final height = 40 + density.baseSizeAdjustment.dy;
    final n = segments.length;
    final insets = expandedInsets;
    return Semantics(
      container: true,
      child: Container(
        padding: insets,
        width: insets == null ? null : double.infinity,
        height: insets == null ? height : height + insets.vertical,
        child: _EqualRow(
          gap: gap,
          children: [
            for (var i = 0; i < n; i++)
              _Segment<T>(
                segment: segments[i],
                first: i == 0,
                last: i == n - 1,
                selected: selected.contains(segments[i].value),
                enabled: onSelectionChanged != null && segments[i].enabled,
                height: height,
                style: style,
                density: density,
                showSelectedIcon: showSelectedIcon,
                selectedIcon: selectedIcon,
                exclusive: !multiSelectionEnabled,
                onTap: () => _tap(segments[i].value),
              ),
          ],
        ),
      ),
    );
  }
}

class _Segment<T> extends StatefulWidget {
  const _Segment({
    required this.segment,
    required this.first,
    required this.last,
    required this.selected,
    required this.enabled,
    required this.height,
    required this.style,
    required this.density,
    required this.showSelectedIcon,
    required this.selectedIcon,
    required this.exclusive,
    required this.onTap,
  });

  final ButtonSegment<T> segment;
  final bool first;
  final bool last;
  final bool selected;
  final bool enabled;
  final double height;
  final ButtonStyle? style;
  final VisualDensity density;
  final bool showSelectedIcon;
  final Widget? selectedIcon;
  final bool exclusive; // 单选组:读屏按「多选一」念
  final VoidCallback onTap;

  @override
  State<_Segment<T>> createState() => _SegmentState<T>();
}

class _SegmentState<T> extends State<_Segment<T>> {
  bool _pressed = false;

  void _press(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final w = widget;
    final states = <WidgetState>{
      if (w.selected) WidgetState.selected,
      if (!w.enabled) WidgetState.disabled,
      if (_pressed) WidgetState.pressed,
    };
    final bg =
        w.style?.backgroundColor?.resolve(states) ??
        (!w.enabled
            ? scheme.onSurface.withValues(alpha: .1)
            : w.selected
            ? scheme.primary
            : scheme.surfaceContainerHigh);
    final fg =
        w.style?.foregroundColor?.resolve(states) ??
        (!w.enabled
            ? scheme.onSurface.withValues(alpha: .38)
            : w.selected
            ? scheme.onPrimary
            : scheme.onSurfaceVariant);
    final base =
        w.style?.textStyle?.resolve(states) ?? context.texts.labelLarge!;
    final text = base.copyWith(
      color: fg,
      fontWeight: w.selected ? FontWeight.w700 : FontWeight.w500,
    );

    // 圆角:外侧胶囊头;里侧 8,按下 4,选中全圆
    final full = w.height / 2;
    final inner = w.selected
        ? full
        : _pressed
        ? Corners.extraSmall
        : Corners.small;
    final target = (w.first ? full : inner, w.last ? full : inner);
    final reduced = Motion.reduced(context);

    final icon = w.selected && w.showSelectedIcon
        ? (w.selectedIcon ?? const Icon(Icons.check))
        : w.segment.icon;
    final pad =
        w.style?.padding?.resolve(states) ??
        EdgeInsets.symmetric(
          horizontal: math.max(8, 16 + w.density.horizontal * 2),
        );

    Widget content = Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (icon != null)
          IconTheme.merge(
            data: IconThemeData(size: 18, color: fg),
            child: icon,
          ),
        if (icon != null && w.segment.label != null) const SizedBox(width: 8),
        if (w.segment.label != null)
          Flexible(
            child: DefaultTextStyle(
              style: text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              child: w.segment.label!,
            ),
          ),
      ],
    );
    if (w.segment.tooltip != null) {
      content = Tooltip(message: w.segment.tooltip, child: content);
    }

    return Semantics(
      button: true,
      selected: w.selected,
      enabled: w.enabled,
      inMutuallyExclusiveGroup: w.exclusive,
      child: TweenAnimationBuilder<(double, double)>(
        tween: _PairTween(end: target),
        duration: reduced ? Duration.zero : Motion.medium,
        curve: Motion.spatialFast,
        builder: (context, r, child) {
          final shape = RoundedRectangleBorder(
            borderRadius: BorderRadius.horizontal(
              left: Radius.circular(r.$1.clamp(0, full)),
              right: Radius.circular(r.$2.clamp(0, full)),
            ),
          );
          return AnimatedContainer(
            duration: Motion.fast,
            curve: Motion.standard,
            decoration: ShapeDecoration(color: bg, shape: shape),
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                customBorder: shape,
                onTap: w.enabled ? w.onTap : null,
                onHighlightChanged: _press,
                child: child,
              ),
            ),
          );
        },
        child: Padding(
          padding: pad,
          child: Center(widthFactor: 1, child: content),
        ),
      ),
    );
  }
}

class _PairTween extends Tween<(double, double)> {
  _PairTween({super.end});

  @override
  (double, double) lerp(double t) {
    final a = begin ?? end!, b = end!;
    return (a.$1 + (b.$1 - a.$1) * t, a.$2 + (b.$2 - a.$2) * t);
  }
}

/// 等宽一行:各段取最宽那段的固有宽,父级最小宽更大时平分,最大宽不够时压窄。
class _EqualRow extends MultiChildRenderObjectWidget {
  const _EqualRow({required this.gap, super.children});

  final double gap;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderEqualRow(gap);

  @override
  void updateRenderObject(BuildContext context, _RenderEqualRow r) =>
      r.gap = gap;
}

class _EqualParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderEqualRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _EqualParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _EqualParentData> {
  _RenderEqualRow(this._gap);

  double _gap;
  set gap(double v) {
    if (v == _gap) return;
    _gap = v;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _EqualParentData) {
      child.parentData = _EqualParentData();
    }
  }

  double get _gaps => _gap * math.max(0, childCount - 1);

  double _maxChild(double Function(RenderBox) f) {
    var m = 0.0;
    var c = firstChild;
    while (c != null) {
      m = math.max(m, f(c));
      c = childAfter(c);
    }
    return m;
  }

  @override
  double computeMinIntrinsicWidth(double height) =>
      _maxChild((c) => c.getMinIntrinsicWidth(height)) * childCount + _gaps;

  @override
  double computeMaxIntrinsicWidth(double height) =>
      _maxChild((c) => c.getMaxIntrinsicWidth(height)) * childCount + _gaps;

  @override
  double computeMinIntrinsicHeight(double width) =>
      _maxChild((c) => c.getMinIntrinsicHeight(width));

  @override
  double computeMaxIntrinsicHeight(double width) =>
      _maxChild((c) => c.getMaxIntrinsicHeight(width));

  double _childWidth(BoxConstraints constraints, double height) {
    final n = childCount;
    if (n == 0) return 0;
    var w = _maxChild((c) => c.getMaxIntrinsicWidth(height));
    final minShare = (constraints.minWidth - _gaps) / n;
    if (minShare > w) w = minShare;
    if (constraints.hasBoundedWidth) {
      final maxShare = (constraints.maxWidth - _gaps) / n;
      if (maxShare < w) w = maxShare;
    }
    return math.max(0, w);
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final h = constraints.hasBoundedHeight
        ? constraints.maxHeight
        : _maxChild((c) => c.getMaxIntrinsicHeight(double.infinity));
    final w = _childWidth(constraints, h);
    return constraints.constrain(Size(w * childCount + _gaps, h));
  }

  @override
  void performLayout() {
    final h = constraints.hasBoundedHeight
        ? constraints.maxHeight
        : _maxChild((c) => c.getMaxIntrinsicHeight(double.infinity));
    final w = _childWidth(constraints, h);
    var x = 0.0;
    var c = firstChild;
    while (c != null) {
      c.layout(BoxConstraints.tightFor(width: w, height: h));
      (c.parentData! as _EqualParentData).offset = Offset(x, 0);
      x += w + _gap;
      c = childAfter(c);
    }
    size = constraints.constrain(Size(w * childCount + _gaps, h));
  }

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}
