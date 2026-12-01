import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import '../../core/theme/app_skin.dart';
import '../../core/theme/app_theme.dart';
import '../../core/util/haptics.dart';
import '../../l10n/l10n.dart';
import 'stats_breakdown.dart' show Orientation3;
import 'stats_providers.dart' show fmtInt;
import 'stats_widgets.dart' show HeatCard, StatsCard;

/// 统计页的图表件:趋势柱、环图、占比条、活跃日历、计数动画、入场错落。
///
/// 动效一律走 [Motion]:数值变化用无回弹弹簧([Motion.emphasized]),
/// 选中 / 切档用 [Motion.snappy];「减弱动态效果」下数值直接到位、不位移。

// ── 配色 ────────────────

/// 分类色(模型、点数去向这类「身份」):固定顺序取,不循环;排不下的并进「其他」。
/// 浅深两套是同一组色相各自调过明度的,不是自动翻转(两套都过了色盲区分校验)。
const _seriesLight = [
  Color(0xFF257DE0),
  Color(0xFFF47230),
  Color(0xFF00B894),
  Color(0xFFF2A600),
  Color(0xFFEE7FAC),
  Color(0xFF6A4CE2),
];
const _seriesDark = [
  Color(0xFF338CED),
  Color(0xFFE76624),
  Color(0xFF00A888),
  Color(0xFFD28E05),
  Color(0xFFE24D8B),
  Color(0xFF9887EF),
];

/// 最多几种分类色;第 [kSeriesSlots] + 1 项起并进「其他」。
const kSeriesSlots = 5;

extension ChartColors on BuildContext {
  Color seriesColor(int i) {
    final dark = Theme.of(this).brightness == Brightness.dark;
    return (dark ? _seriesDark : _seriesLight)[i % _seriesLight.length];
  }

  /// 「其他」用的中性灰。
  Color get otherColor => scheme.outline.withValues(alpha: .55);
}

// ── 动画件 ────────────────

/// 一组数值的过渡:首次从 0 长出来,之后从当前值走到新值(长度变了按下标对,
/// 多出来的从 0 起)。[stagger] 是首末两项起步的时间差(占整段的比例),
/// 柱子会从左到右依次长出来。
class AnimatedSeries extends StatefulWidget {
  const AnimatedSeries({
    super.key,
    required this.values,
    required this.builder,
    this.duration = const Duration(milliseconds: 760),
    this.stagger = .35,
  });

  final List<double> values;
  final Duration duration;
  final double stagger;
  final Widget Function(BuildContext context, List<double> values) builder;

  @override
  State<AnimatedSeries> createState() => _AnimatedSeriesState();
}

class _AnimatedSeriesState extends State<AnimatedSeries>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: widget.duration,
  );
  List<double> _from = const [];
  late List<double> _to = widget.values;
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (Motion.reduced(context)) {
      _c.value = 1;
    } else {
      _c.forward();
    }
  }

  @override
  void didUpdateWidget(AnimatedSeries old) {
    super.didUpdateWidget(old);
    if (listEquals(old.values, widget.values)) return;
    _from = _current();
    _to = widget.values;
    if (Motion.reduced(context)) {
      _c.value = 1;
    } else {
      _c.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  List<double> _current() {
    final t = _c.value;
    final n = _to.length;
    final s = widget.stagger.clamp(0.0, .9);
    return [
      for (var i = 0; i < n; i++)
        () {
          final from = i < _from.length ? _from[i] : 0.0;
          final start = n <= 1 ? 0.0 : s * i / (n - 1);
          final local = ((t - start) / (1 - s)).clamp(0.0, 1.0);
          return from + (_to[i] - from) * Motion.emphasized.transform(local);
        }(),
    ];
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _c,
    builder: (context, _) => widget.builder(context, _current()),
  );
}

/// 计数动画:首次从 0 数上来,之后从当前读数滚到新值。
class AnimatedCount extends StatelessWidget {
  const AnimatedCount(
    this.value, {
    super.key,
    required this.style,
    this.format,
    this.duration = const Duration(milliseconds: 900),
  });

  final num value;
  final TextStyle style;
  final String Function(double v)? format;
  final Duration duration;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(begin: 0, end: value.toDouble()),
    duration: Motion.reduced(context) ? Duration.zero : duration,
    curve: Motion.emphasized,
    builder: (context, v, _) =>
        Text(format?.call(v) ?? fmtInt(v), style: style, maxLines: 1),
  );
}

/// 卡片入场:淡入 + 从下方 14px 浮上来,按 [index] 错落 45ms。只在首次挂上时播。
class StaggerIn extends StatefulWidget {
  const StaggerIn({super.key, required this.index, required this.child});

  final int index;
  final Widget child;

  @override
  State<StaggerIn> createState() => _StaggerInState();
}

class _StaggerInState extends State<StaggerIn>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: Motion.slow,
  );
  Timer? _delay;
  bool _started = false;
  bool _reduced = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    _reduced = Motion.reduced(context);
    if (_reduced) {
      _c.duration = Motion.fast;
      _c.forward();
      return;
    }
    final ms = 45 * widget.index.clamp(0, 10);
    if (ms == 0) {
      _c.forward();
    } else {
      _delay = Timer(Duration(milliseconds: ms), () {
        if (mounted) _c.forward();
      });
    }
  }

  @override
  void dispose() {
    _delay?.cancel();
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _c,
    child: widget.child,
    builder: (context, child) {
      final t = _c.value;
      final o = Curves.easeOut.transform(t);
      if (_reduced) return Opacity(opacity: o, child: child);
      return Opacity(
        opacity: o,
        child: Transform.translate(
          offset: Offset(0, 14 * (1 - Motion.emphasized.transform(t))),
          child: child,
        ),
      );
    },
  );
}

// ── 控件 ────────────────

/// 滑块分段:滑块弹簧跟过去,整段任意位置可点。[dense] 是卡片头里的小号。
class SegmentSwitch<T> extends StatelessWidget {
  const SegmentSwitch({
    super.key,
    required this.items,
    required this.value,
    required this.onChanged,
    this.dense = false,
  });

  final List<(T, String)> items;
  final T value;
  final ValueChanged<T> onChanged;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final idx = math.max(0, items.indexWhere((e) => e.$1 == value));
    final h = dense ? 28.0 : 36.0;
    final r = h / 2; // M3 Expressive:分段和滑块都是胶囊
    final style =
        (dense ? context.texts.labelSmall! : context.texts.labelLarge!)
            .copyWith(fontWeight: FontWeight.w600);
    return SizedBox(
      height: h,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: dense ? scheme.surfaceContainerHigh : context.pageControlFill,
          borderRadius: BorderRadius.circular(r),
        ),
        child: LayoutBuilder(
          builder: (context, box) {
            final segW = box.maxWidth / items.length;
            return Stack(
              children: [
                AnimatedPositioned(
                  duration: Motion.reduced(context)
                      ? Duration.zero
                      : Motion.medium,
                  // 默认空间弹簧:过冲很小,不会顶出两端
                  curve: Motion.spatial,
                  top: 2.5,
                  bottom: 2.5,
                  left: 2.5 + idx * segW,
                  width: segW - 5,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: context.segThumb,
                      borderRadius: BorderRadius.circular(r - 2.5),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: .08),
                          blurRadius: 6,
                          offset: const Offset(0, 1.5),
                        ),
                      ],
                    ),
                  ),
                ),
                Row(
                  children: [
                    for (var i = 0; i < items.length; i++)
                      Expanded(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            if (i == idx) return;
                            Haptics.selection();
                            onChanged(items[i].$1);
                          },
                          child: Center(
                            child: AnimatedDefaultTextStyle(
                              duration: Motion.fast,
                              curve: Motion.standard,
                              style: style.copyWith(
                                color: i == idx
                                    ? context.segLabel(scheme.onSurface)
                                    : scheme.onSurfaceVariant,
                              ),
                              child: Text(
                                items[i].$2,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 统计卡:图标块 + 标题 + 尾部件,下接正文。
class SectionCard extends StatelessWidget {
  const SectionCard({
    super.key,
    required this.icon,
    required this.title,
    required this.child,
    this.trailing,
    this.note,
  });

  final IconData icon;
  final String title;
  final Widget? trailing;

  /// 标题下一行小字(口径说明 / 样本不全提示)。
  final String? note;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return StatsCard(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              IconChip(icon),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.texts.bodyMedium!.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              ?trailing,
            ],
          ),
          if (note != null) ...[
            const SizedBox(height: 6),
            Text(
              note!,
              style: context.texts.labelSmall!.copyWith(color: scheme.outline),
            ),
          ],
          const SizedBox(height: 14),
          child,
        ],
      ),
    );
  }
}

/// 卡头小图标块:主色淡底;浮卡样式实心主色。
class IconChip extends StatelessWidget {
  const IconChip(this.icon, {super.key, this.size = 26});

  final IconData icon;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final float = context.skin.float;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: float ? scheme.primary : scheme.primary.withValues(alpha: .12),
        borderRadius: BorderRadius.circular(size * .31),
      ),
      child: Icon(
        icon,
        size: size * .58,
        color: float ? scheme.onPrimary : scheme.primary,
      ),
    );
  }
}

// ── 趋势柱 ────────────────

/// 一根柱。[label] 空串 = 不写轴标;[future] = 还没到的日子(只画浅基线)。
class BarDatum {
  const BarDatum({
    required this.value,
    this.label = '',
    this.future = false,
    this.emphasize = false,
  });

  final double value;
  final String label;
  final bool future;

  /// 轴标加粗上主色(「今天」那根)。
  final bool emphasize;
}

/// 趋势柱图:细柱圆头、发丝网格、均值参考线、选中气泡。
///
/// 点柱选中、再点取消;横向拖动连续切换(每换一根轻震一下)。命中按整列 x
/// 区间判定 —— 月档柱子细,逐柱点不中。气泡固定在柱区上方的留白里,
/// 永远不会盖住柱子。
class BarTrend extends StatelessWidget {
  const BarTrend({
    super.key,
    required this.bars,
    required this.selected,
    required this.onSelect,
    required this.tooltip,
    this.height = 150,
    this.showAverage = true,
    this.format,
  });

  final List<BarDatum> bars;
  final int? selected;
  final ValueChanged<int?>? onSelect;
  final String Function(int i) tooltip;

  /// 柱区高度(不含气泡留白与轴标)。
  final double height;
  final bool showAverage;
  final String Function(double v)? format;

  static const _tipH = 30.0;
  static const _axisH = 18.0;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final values = [for (final b in bars) b.value];
    final max = values.fold(0.0, math.max);
    final active = values.where((v) => v > 0).toList();
    final avg = !showAverage || active.length < 2
        ? null
        : active.reduce((a, b) => a + b) / active.length;
    final fmt = format ?? fmtInt;

    return SizedBox(
      height: _tipH + height + _axisH,
      child: LayoutBuilder(
        builder: (context, box) {
          final w = box.maxWidth;
          int at(Offset p) =>
              (p.dx / w * bars.length).floor().clamp(0, bars.length - 1);
          final sel = selected != null && selected! < bars.length
              ? selected
              : null;

          Widget chart = AnimatedSeries(
            values: values,
            builder: (context, v) => CustomPaint(
              size: Size(w, _tipH + height + _axisH),
              painter: _BarPainter(
                values: v,
                bars: bars,
                max: max,
                avg: avg,
                selected: sel,
                top: _tipH,
                plotH: height,
                bar: scheme.primary,
                barDim: scheme.primary.withValues(alpha: .26),
                nub: scheme.surfaceContainerHighest,
                grid: scheme.outlineVariant.withValues(alpha: .45),
                avgLine: scheme.onSurfaceVariant.withValues(alpha: .55),
                label: scheme.outline,
                labelStrong: scheme.primary,
                textStyle: context.texts.labelSmall!,
                maxText: max <= 0 ? null : fmt(max),
                avgText: avg == null ? null : context.l10n.stAvgShort(fmt(avg)),
              ),
            ),
          );

          if (onSelect != null) {
            chart = GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (d) {
                final i = at(d.localPosition);
                Haptics.selection();
                onSelect!(i == sel ? null : i);
              },
              onHorizontalDragUpdate: (d) {
                final i = at(d.localPosition);
                if (i != sel) {
                  Haptics.selection();
                  onSelect!(i);
                }
              },
              child: chart,
            );
          }

          final slot = bars.isEmpty ? w : w / bars.length;
          return Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned.fill(child: chart),
              // 气泡:x 跟着选中柱弹簧滑过去,两端夹在图内
              Positioned(
                left: 0,
                right: 0,
                top: 0,
                height: _tipH - 6,
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: sel == null ? 0 : 1,
                    duration: Motion.fast,
                    curve: Motion.standard,
                    child: TweenAnimationBuilder<double>(
                      tween: Tween(
                        end: sel == null ? w / 2 : (sel + .5) * slot,
                      ),
                      duration: Motion.reduced(context)
                          ? Duration.zero
                          : Motion.medium,
                      curve: Motion.snappy,
                      builder: (context, x, child) => CustomSingleChildLayout(
                        delegate: _TipLayout(x),
                        child: child,
                      ),
                      child: _Tip(text: sel == null ? '' : tooltip(sel)),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _TipLayout extends SingleChildLayoutDelegate {
  _TipLayout(this.x);

  final double x;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints c) => c.loosen();

  @override
  Offset getPositionForChild(Size size, Size child) => Offset(
    (x - child.width / 2).clamp(0.0, math.max(0.0, size.width - child.width)),
    0,
  );

  @override
  bool shouldRelayout(_TipLayout old) => old.x != x;
}

class _Tip extends StatelessWidget {
  const _Tip({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: scheme.inverseSurface,
        borderRadius: BorderRadius.circular(8),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: .16),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Text(
        text,
        maxLines: 1,
        style: context.texts.labelSmall!.copyWith(
          color: scheme.onInverseSurface,
          fontWeight: FontWeight.w600,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

class _BarPainter extends CustomPainter {
  _BarPainter({
    required this.values,
    required this.bars,
    required this.max,
    required this.avg,
    required this.selected,
    required this.top,
    required this.plotH,
    required this.bar,
    required this.barDim,
    required this.nub,
    required this.grid,
    required this.avgLine,
    required this.label,
    required this.labelStrong,
    required this.textStyle,
    required this.maxText,
    required this.avgText,
  });

  final List<double> values;
  final List<BarDatum> bars;
  final double max;
  final double? avg;
  final int? selected;
  final double top;
  final double plotH;
  final Color bar, barDim, nub, grid, avgLine, label, labelStrong;
  final TextStyle textStyle;
  final String? maxText;
  final String? avgText;

  TextPainter _text(String s, Color c, {bool bold = false, double size = 10}) =>
      TextPainter(
        text: TextSpan(
          text: s,
          style: textStyle.copyWith(
            color: c,
            fontSize: size,
            fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();

  @override
  void paint(Canvas canvas, Size size) {
    final n = bars.length;
    if (n == 0) return;
    final w = size.width;
    final base = top + plotH;
    final hair = Paint()
      ..color = grid
      ..strokeWidth = .7;

    // 网格:底线 + 半高 + 顶线(发丝、实线)
    for (final f in const [0.0, .5, 1.0]) {
      final y = base - plotH * f;
      canvas.drawLine(Offset(0, y), Offset(w, y), hair);
    }
    if (maxText != null) {
      final tp = _text(maxText!, label);
      tp.paint(canvas, Offset(0, top - tp.height - 1));
    }

    final slot = w / n;
    final bw = (slot * (n > 16 ? .58 : .5)).clamp(2.0, 22.0);
    final r = math.min(4.0, bw / 2);
    for (var i = 0; i < n; i++) {
      final cx = slot * (i + .5);
      final v = i < values.length ? values[i] : 0.0;
      final b = bars[i];
      final hgt = max <= 0 ? 0.0 : (plotH * v / max).clamp(0.0, plotH);
      final rect = Rect.fromLTWH(cx - bw / 2, base - hgt, bw, hgt);
      if (hgt < 2) {
        // 0 值留一截基线占位(空档也占宽,不塌缩)
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(cx - bw / 2, base - 2, bw, 2),
            const Radius.circular(1),
          ),
          Paint()..color = b.future ? nub.withValues(alpha: .45) : nub,
        );
      } else {
        final color = selected == null || selected == i ? bar : barDim;
        canvas.drawRRect(
          RRect.fromRectAndCorners(
            rect,
            topLeft: Radius.circular(r),
            topRight: Radius.circular(r),
          ),
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                color,
                color.withValues(alpha: color.a * .72),
              ],
            ).createShader(rect),
        );
      }
      if (b.label.isNotEmpty) {
        final strong = b.emphasize || selected == i;
        final tp = _text(
          b.label,
          strong
              ? labelStrong
              : (b.future ? label.withValues(alpha: .5) : label),
          bold: strong,
        );
        tp.paint(
          canvas,
          Offset((cx - tp.width / 2).clamp(0.0, w - tp.width), base + 4),
        );
      }
    }

    // 均值参考线 + 右端小标
    if (avg != null && max > 0) {
      final y = base - plotH * (avg! / max);
      canvas.drawLine(
        Offset(0, y),
        Offset(w, y),
        Paint()
          ..color = avgLine
          ..strokeWidth = 1,
      );
      // 图例写在柱区上方右端(与左端的最大值同一行),不压在柱子上
      if (avgText != null) {
        final tp = _text(avgText!, avgLine.withValues(alpha: 1), bold: true);
        final ty = top - tp.height - 1;
        tp.paint(canvas, Offset(w - tp.width, ty));
        final ly = ty + tp.height / 2;
        canvas.drawLine(
          Offset(w - tp.width - 16, ly),
          Offset(w - tp.width - 4, ly),
          Paint()
            ..color = avgLine
            ..strokeWidth = 1.4,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_BarPainter old) =>
      !listEquals(old.values, values) ||
      old.selected != selected ||
      old.max != max ||
      old.avg != avg ||
      old.bar != bar ||
      old.plotH != plotH ||
      !identical(old.bars, bars);
}

// ── 环图 / 占比条 ────────────────

/// 一段占比:数值 + 颜色。
typedef Share = ({double value, Color color});

/// 环图:段与段之间留 2px 缝,首次按顺序一段段画出来,换数据时各段弹簧过渡。
class RingChart extends StatelessWidget {
  const RingChart({
    super.key,
    required this.shares,
    required this.center,
    this.size = 132,
    this.thickness = 14,
  });

  final List<Share> shares;
  final Widget center;
  final double size;
  final double thickness;

  @override
  Widget build(BuildContext context) {
    final total = shares.fold(0.0, (s, e) => s + e.value);
    final fr = [for (final e in shares) total <= 0 ? 0.0 : e.value / total];
    return SizedBox.square(
      dimension: size,
      child: AnimatedSeries(
        values: fr,
        stagger: .55,
        duration: const Duration(milliseconds: 900),
        builder: (context, v) => CustomPaint(
          painter: _RingPainter(
            fractions: v,
            colors: [for (final e in shares) e.color],
            track: context.scheme.surfaceContainerHigh,
            thickness: thickness,
          ),
          child: Center(child: center),
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter({
    required this.fractions,
    required this.colors,
    required this.track,
    required this.thickness,
  });

  final List<double> fractions;
  final List<Color> colors;
  final Color track;
  final double thickness;

  @override
  void paint(Canvas canvas, Size size) {
    final r = (math.min(size.width, size.height) - thickness) / 2;
    final c = size.center(Offset.zero);
    final rect = Rect.fromCircle(center: c, radius: r);
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = thickness
        ..color = track,
    );
    final gap = 2.2 / r; // 2px 缝(弧度)
    final many = fractions.where((f) => f > 0).length > 1;
    var a = -math.pi / 2;
    for (var i = 0; i < fractions.length; i++) {
      final sweep = fractions[i] * 2 * math.pi;
      if (sweep <= 0) continue;
      final s = many ? math.max(0.0, sweep - gap) : sweep;
      canvas.drawArc(
        rect,
        a + (many ? gap / 2 : 0),
        s,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = thickness
          ..strokeCap = StrokeCap.butt
          ..color = colors[i],
      );
      a += sweep;
    }
  }

  @override
  bool shouldRepaint(_RingPainter old) =>
      !listEquals(old.fractions, fractions) ||
      !listEquals(old.colors, colors) ||
      old.track != track;
}

/// 横向占比条:各段之间 2px 缝,两端圆头。
class ShareBar extends StatelessWidget {
  const ShareBar({super.key, required this.shares, this.height = 10});

  final List<Share> shares;
  final double height;

  @override
  Widget build(BuildContext context) {
    final total = shares.fold(0.0, (s, e) => s + e.value);
    final fr = [for (final e in shares) total <= 0 ? 0.0 : e.value / total];
    return SizedBox(
      height: height,
      child: AnimatedSeries(
        values: fr,
        stagger: .3,
        builder: (context, v) => CustomPaint(
          size: Size.infinite,
          painter: _ShareBarPainter(
            fractions: v,
            colors: [for (final e in shares) e.color],
            track: context.scheme.surfaceContainerHigh,
          ),
        ),
      ),
    );
  }
}

class _ShareBarPainter extends CustomPainter {
  _ShareBarPainter({
    required this.fractions,
    required this.colors,
    required this.track,
  });

  final List<double> fractions;
  final List<Color> colors;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final rr = RRect.fromRectAndRadius(
      Offset.zero & size,
      Radius.circular(size.height / 2),
    );
    canvas.drawRRect(rr, Paint()..color = track);
    canvas.save();
    canvas.clipRRect(rr);
    var x = 0.0;
    const gap = 2.0;
    for (var i = 0; i < fractions.length; i++) {
      final w = fractions[i] * size.width;
      if (w <= 0) continue;
      canvas.drawRect(
        Rect.fromLTWH(x, 0, math.max(0.0, w - gap), size.height),
        Paint()..color = colors[i],
      );
      x += w;
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ShareBarPainter old) =>
      !listEquals(old.fractions, fractions) || !listEquals(old.colors, colors);
}

/// 图例行:色块 + 名字,右边数值与占比。
class LegendRow extends StatelessWidget {
  const LegendRow({
    super.key,
    required this.color,
    required this.name,
    required this.value,
    required this.percent,
  });

  final Color color;
  final String name;
  final String value;
  final int percent;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(3),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.texts.bodySmall,
            ),
          ),
          const SizedBox(width: 8),
          Text(value, style: mono(context, size: 12)),
          SizedBox(
            width: 42,
            child: Text(
              '$percent%',
              textAlign: TextAlign.end,
              style: mono(
                context,
                size: 11,
                weight: FontWeight.w500,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 排行行:名字 + 数值 + 一根按最大值归一的细条。
class RankRow extends StatelessWidget {
  const RankRow({
    super.key,
    required this.name,
    required this.value,
    required this.fraction,
    this.trailing,
  });

  final String name;
  final String value;
  final double fraction;
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: mono(context, size: 12, weight: FontWeight.w500),
                ),
              ),
              Text(value, style: mono(context, size: 12)),
              if (trailing != null)
                SizedBox(
                  width: 42,
                  child: Text(
                    trailing!,
                    textAlign: TextAlign.end,
                    style: mono(
                      context,
                      size: 11,
                      weight: FontWeight.w500,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 5),
          _ThinBar(fraction: fraction),
        ],
      ),
    );
  }
}

// ── 活跃日历 ────────────────

/// 近若干周的活跃日历(列 = 周,行 = 周一到周日)。列数按宽度自适应;
/// 点格子看当天张数,再点取消。颜色单色相由浅到深,最大值归一后开方,
/// 免得一天爆量把其余天都压成最浅一档。
class ActivityCalendar extends StatefulWidget {
  const ActivityCalendar({
    super.key,
    required this.days,
    required this.summary,
    this.now,
  });

  /// `yyyy-MM-dd` → 张数。
  final Map<String, int> days;

  /// 没选中格子时的说明行。
  final String Function(int weeks) summary;
  final DateTime? now;

  @override
  State<ActivityCalendar> createState() => _ActivityCalendarState();
}

class _ActivityCalendarState extends State<ActivityCalendar> {
  DateTime? _picked;

  static const _cell = 13.0;
  static const _gap = 3.0;
  static const _labelW = 18.0;

  static String _key(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';

  /// 月份标尺落点:(列号, 月份)。
  static List<(int, int)> _monthMarks(DateTime start, int weeks) {
    final marks = <(int, int)>[];
    for (var c = 0; c < weeks; c++) {
      final mon = DateTime(start.year, start.month, start.day + 7 * c);
      for (var r = 0; r < 7; r++) {
        final d = DateTime(mon.year, mon.month, mon.day + r);
        if (d.day == 1) {
          marks.add((c, d.month));
          break;
        }
      }
    }
    if (marks.isEmpty || marks.first.$1 >= 3) {
      marks.insert(0, (0, start.month));
    }
    return marks;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final now = widget.now ?? DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final thisMon = DateTime(
      today.year,
      today.month,
      today.day - (now.weekday - 1),
    );
    final l10n = context.l10n;
    final weekShort = [for (var i = 1; i <= 7; i++) l10n.stWeekdayShort('$i')];

    return LayoutBuilder(
      builder: (context, box) {
        final weeks = ((box.maxWidth - _labelW + _gap) / (_cell + _gap))
            .floor()
            .clamp(6, 53);
        final cell = ((box.maxWidth - _labelW + _gap) / weeks - _gap).clamp(
          8.0,
          18.0,
        );
        final start = DateTime(
          thisMon.year,
          thisMon.month,
          thisMon.day - 7 * (weeks - 1),
        );
        var max = 0;
        for (var i = 0; i < weeks * 7; i++) {
          final d = DateTime(start.year, start.month, start.day + i);
          final v = widget.days[_key(d)] ?? 0;
          if (v > max) max = v;
        }

        final picked = _picked;
        final pickedN = picked == null ? 0 : (widget.days[_key(picked)] ?? 0);
        final caption = picked == null
            ? widget.summary(weeks)
            : l10n.stCalendarPicked(
                '${picked.month.toString().padLeft(2, '0')}-'
                '${picked.day.toString().padLeft(2, '0')}',
                l10n.stWeekdayLong('${picked.weekday}'),
                fmtInt(pickedN),
              );

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 月份标尺:某列里有 1 号就在那列上方写月份;最左一列不是月初也写一个,
            // 但离下一个月份太近(不到 3 列)就省掉,免得两个字叠在一起
            SizedBox(
              height: 14,
              child: Stack(
                children: [
                  for (final (c, month) in _monthMarks(start, weeks))
                    Positioned(
                      left: _labelW + c * (cell + _gap),
                      top: 0,
                      child: Text(
                        l10n.stMonthShort('$month'),
                        style: context.texts.labelSmall!.copyWith(
                          color: scheme.outline,
                          fontSize: 10,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 3),
            AnimatedSeries(
              values: List.filled(weeks, 1.0),
              stagger: .6,
              duration: const Duration(milliseconds: 900),
              builder: (context, shown) => Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: _labelW,
                    child: Column(
                      children: [
                        for (var r = 0; r < 7; r++)
                          Padding(
                            padding: EdgeInsets.only(bottom: r == 6 ? 0 : _gap),
                            child: SizedBox(
                              height: cell,
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: r.isEven
                                    ? Text(
                                        weekShort[r],
                                        maxLines: 1,
                                        style: context.texts.labelSmall!
                                            .copyWith(
                                              color: scheme.outline,
                                              fontSize: 9,
                                              height: 1,
                                            ),
                                      )
                                    : null,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  for (var c = 0; c < weeks; c++)
                    Padding(
                      padding: EdgeInsets.only(
                        right: c == weeks - 1 ? 0 : _gap,
                      ),
                      child: Opacity(
                        opacity: shown[c].clamp(0.0, 1.0),
                        child: Transform.scale(
                          scale: .6 + .4 * shown[c].clamp(0.0, 1.0),
                          child: Column(
                            children: [
                              for (var r = 0; r < 7; r++)
                                () {
                                  final d = DateTime(
                                    start.year,
                                    start.month,
                                    start.day + 7 * c + r,
                                  );
                                  final future = d.isAfter(today);
                                  final v = widget.days[_key(d)] ?? 0;
                                  final ratio = max <= 0
                                      ? 0.0
                                      : math.sqrt(v / max);
                                  final isToday = d == today;
                                  final isPicked = picked == d;
                                  return Padding(
                                    padding: EdgeInsets.only(
                                      bottom: r == 6 ? 0 : _gap,
                                    ),
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: future
                                          ? null
                                          : () {
                                              Haptics.selection();
                                              setState(
                                                () => _picked = isPicked
                                                    ? null
                                                    : d,
                                              );
                                            },
                                      child: AnimatedContainer(
                                        duration: Motion.fast,
                                        width: cell,
                                        height: cell,
                                        decoration: BoxDecoration(
                                          color: future
                                              ? Colors.transparent
                                              : HeatCard.cellColor(
                                                  scheme,
                                                  v <= 0 ? 0 : ratio,
                                                ),
                                          borderRadius: BorderRadius.circular(
                                            cell * .28,
                                          ),
                                          border: isPicked
                                              ? Border.all(
                                                  color: scheme.onSurface,
                                                  width: 1.4,
                                                )
                                              : isToday
                                              ? Border.all(
                                                  color: scheme.primary,
                                                  width: 1.2,
                                                )
                                              : null,
                                        ),
                                      ),
                                    ),
                                  );
                                }(),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: AnimatedSwitcher(
                    duration: Motion.fast,
                    switchInCurve: Motion.standard,
                    switchOutCurve: Motion.standard,
                    layoutBuilder: (cur, prev) => Stack(
                      alignment: Alignment.centerLeft,
                      children: [...prev, ?cur],
                    ),
                    child: Text(
                      caption,
                      key: ValueKey(caption),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.texts.labelSmall!.copyWith(
                        color: picked == null
                            ? scheme.onSurfaceVariant
                            : scheme.primary,
                        fontWeight: picked == null ? null : FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  l10n.stLess,
                  style: context.texts.labelSmall!.copyWith(
                    color: scheme.outline,
                    fontSize: 10,
                  ),
                ),
                const SizedBox(width: 4),
                for (final r in const [.0, .3, .55, .8, 1.0])
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 1.5),
                    child: Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        color: HeatCard.cellColor(scheme, r),
                        borderRadius: BorderRadius.circular(2.5),
                      ),
                    ),
                  ),
                const SizedBox(width: 4),
                Text(
                  l10n.stMore,
                  style: context.texts.labelSmall!.copyWith(
                    color: scheme.outline,
                    fontSize: 10,
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

// ── 指标格 ────────────────

/// 指标小卡:图标 + 标签,一个会滚动的大数,底下可带一行说明或进度条。
class MetricCard extends StatelessWidget {
  const MetricCard({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    this.format,
    this.suffix,
    this.caption,
    this.progress,
    this.loading = false,
  });

  final IconData icon;
  final String label;

  /// null = 没有数(显示「—」)。
  final num? value;
  final String Function(double v)? format;
  final String? suffix;
  final String? caption;

  /// 0–1 的细进度条;null 不画。
  final double? progress;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    // 槽位定高让同一行的指标卡等高;跟着系统字号放大,大字号下不裁字
    final ts = MediaQuery.textScalerOf(context);
    final big = mono(context, size: 20, weight: FontWeight.w700);
    final small = context.texts.labelSmall!.copyWith(
      color: scheme.onSurfaceVariant,
    );
    return StatsCard(
      padding: const EdgeInsets.fromLTRB(13, 12, 13, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: scheme.primary),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: small,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: ts.scale(26),
            child: loading && value == null
                ? const Align(
                    alignment: Alignment.centerLeft,
                    child: _Bar(width: 56, height: 16),
                  )
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      if (value == null)
                        Text('—', style: big)
                      else
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: AnimatedCount(
                              value!,
                              style: big,
                              format: format,
                            ),
                          ),
                        ),
                      if (suffix != null && value != null) ...[
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            suffix!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: small,
                          ),
                        ),
                      ],
                    ],
                  ),
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: ts.scale(14),
            child: progress != null
                ? Align(
                    alignment: Alignment.centerLeft,
                    child: _ThinBar(fraction: progress!),
                  )
                : Text(
                    caption ?? '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.texts.labelSmall!.copyWith(
                      color: scheme.outline,
                      fontSize: 10.5,
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

/// 细进度条:浅轨道 + 主色填充,长度弹簧长出来。
class _ThinBar extends StatelessWidget {
  const _ThinBar({required this.fraction});

  final double fraction;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return ClipRRect(
      borderRadius: BorderRadius.circular(3),
      child: Container(
        height: 4,
        color: scheme.surfaceContainerHigh,
        alignment: Alignment.centerLeft,
        child: AnimatedSeries(
          values: [fraction.clamp(0.0, 1.0)],
          builder: (context, v) => FractionallySizedBox(
            widthFactor: v.first.clamp(0.0, 1.0),
            heightFactor: 1,
            child: ColoredBox(color: scheme.primary),
          ),
        ),
      ),
    );
  }
}

/// 骨架条(不呼吸的简版;呼吸版见 stats_widgets 的 SkeletonBox)。
class _Bar extends StatelessWidget {
  const _Bar({required this.width, required this.height});

  final double width;
  final double height;

  @override
  Widget build(BuildContext context) => Container(
    width: width,
    height: height,
    decoration: BoxDecoration(
      color: context.scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(5),
    ),
  );
}

/// 卡片网格:按宽度定列数,每格等宽;行内不强制等高(各卡自己高度一致即可)。
class CardGrid extends StatelessWidget {
  const CardGrid({
    super.key,
    required this.children,
    this.minTileWidth = 150,
    this.spacing = 10,
    this.maxColumns = 4,
  });

  final List<Widget> children;
  final double minTileWidth;
  final double spacing;
  final int maxColumns;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final cols = ((box.maxWidth + spacing) / (minTileWidth + spacing))
          .floor()
          .clamp(2, maxColumns);
      final w = (box.maxWidth - spacing * (cols - 1)) / cols;
      return Wrap(
        spacing: spacing,
        runSpacing: spacing,
        children: [for (final c in children) SizedBox(width: w, child: c)],
      );
    },
  );
}

/// 两栏瀑布:宽屏时把卡片轮流排进左右两栏,窄屏单栏。
class TwoColumn extends StatelessWidget {
  const TwoColumn({
    super.key,
    required this.children,
    required this.wide,
    this.spacing = 12,
  });

  final List<Widget> children;
  final bool wide;
  final double spacing;

  @override
  Widget build(BuildContext context) {
    Widget col(Iterable<Widget> items) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, w) in items.indexed) ...[
          if (i > 0) SizedBox(height: spacing),
          w,
        ],
      ],
    );
    if (!wide) return col(children);
    final left = <Widget>[], right = <Widget>[];
    for (final (i, w) in children.indexed) {
      (i.isEven ? left : right).add(w);
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: col(left)),
        SizedBox(width: spacing),
        Expanded(child: col(right)),
      ],
    );
  }
}

/// 画幅朝向一格:示意框 + 名字 + 占比。
class OrientationCell extends StatelessWidget {
  const OrientationCell({
    super.key,
    required this.kind,
    required this.label,
    required this.percent,
    required this.count,
  });

  final Orientation3 kind;
  final String label;
  final int percent;
  final int count;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final (w, h) = switch (kind) {
      Orientation3.portrait => (11.0, 16.0),
      Orientation3.landscape => (16.0, 11.0),
      Orientation3.square => (13.0, 13.0),
    };
    final on = count > 0;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 9),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh.withValues(alpha: .6),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 18,
                height: 18,
                child: Center(
                  child: Container(
                    width: w,
                    height: h,
                    decoration: BoxDecoration(
                      color: on
                          ? scheme.primary.withValues(alpha: .18)
                          : Colors.transparent,
                      border: Border.all(
                        color: on ? scheme.primary : scheme.outline,
                        width: 1.4,
                      ),
                      borderRadius: BorderRadius.circular(2.5),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.texts.labelSmall!.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              AnimatedCount(
                percent,
                style: mono(
                  context,
                  size: 17,
                  weight: FontWeight.w700,
                  color: on ? scheme.onSurface : scheme.outline,
                ),
              ),
              Text(
                '%',
                style: mono(context, size: 11, color: scheme.onSurfaceVariant),
              ),
            ],
          ),
          Text(
            fmtInt(count),
            style: context.texts.labelSmall!.copyWith(
              color: scheme.outline,
              fontSize: 10.5,
            ),
          ),
        ],
      ),
    );
  }
}

/// 卡底的一枚小事实胶囊(平均步数 / 图生图占比 ...)。
class FactChip extends StatelessWidget {
  const FactChip({super.key, required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 4, 10, 4),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(99),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: scheme.onSurfaceVariant),
          const SizedBox(width: 4),
          Text(
            text,
            style: context.texts.labelSmall!.copyWith(
              color: scheme.onSurface,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}
