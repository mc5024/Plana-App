import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../theme/app_theme.dart';

/// M3 Expressive 的波浪线性进度条:已完成那段是一条缓缓流动的正弦波,
/// 剩下的底轨是平的,两段之间留 4dp 缝,底轨末端一个停止点。
///
/// 给「一件正在跑的活」用(批量导入、同步、打包、循环出图);静态的占比
/// (统计页的分布条)仍用平的 [LinearProgressIndicator] —— 波浪的意思是
/// 「还在动」。
///
/// 规范细节(照 Compose `LinearWavyProgressIndicator`):线宽 4dp、振幅 3dp
/// (整体高 10dp)、确定进度波长 40dp、不确定 20dp;进度刚开头(< 10%)和快到头
/// (> 95%)时波浪压平,免得一小截弯弯曲曲。「减弱动态效果」开着时波形不流动。
class WavyLinearProgressIndicator extends StatefulWidget {
  const WavyLinearProgressIndicator({
    super.key,
    this.value,
    this.color,
    this.trackColor,
    this.strokeWidth = 4,
    this.amplitude = 3,
    this.wavelength,
    this.gap = 4,
    this.semanticsLabel,
  });

  /// 0..1;null 为不确定进度。
  final double? value;
  final Color? color;
  final Color? trackColor;
  final double strokeWidth;

  /// 波峰离中线的距离。
  final double amplitude;

  /// 默认:确定 40、不确定 20。
  final double? wavelength;

  /// 进度段与底轨之间的缝。
  final double gap;
  final String? semanticsLabel;

  @override
  State<WavyLinearProgressIndicator> createState() =>
      _WavyLinearProgressIndicatorState();
}

class _WavyLinearProgressIndicatorState
    extends State<WavyLinearProgressIndicator>
    with SingleTickerProviderStateMixin {
  /// 1800ms 一个周期:不确定进度的两段追逐用它的进度,波形流动用总时长。
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final value = widget.value;
    _WavyPainter painter(double? v) => _WavyPainter(
      clock: _c,
      value: v,
      color: widget.color ?? scheme.primary,
      trackColor: widget.trackColor ?? scheme.secondaryContainer,
      strokeWidth: widget.strokeWidth,
      amplitude: widget.amplitude,
      wavelength: widget.wavelength ?? (v == null ? 20 : 40),
      gap: widget.gap,
      flowing: !Motion.reduced(context),
    );
    final height = widget.strokeWidth + widget.amplitude * 2;
    return Semantics(
      label: widget.semanticsLabel,
      value: value == null ? null : '${(value * 100).round()}%',
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: RepaintBoundary(
          child: value == null
              ? CustomPaint(painter: painter(null))
              // 进度跳变时顺滑追上去,不一格一格地跳
              : TweenAnimationBuilder<double>(
                  tween: Tween(end: value.clamp(0.0, 1.0)),
                  duration: Motion.medium,
                  curve: Motion.standard,
                  builder: (_, v, _) => CustomPaint(painter: painter(v)),
                ),
        ),
      ),
    );
  }
}

class _WavyPainter extends CustomPainter {
  _WavyPainter({
    required this.clock,
    required this.value,
    required this.color,
    required this.trackColor,
    required this.strokeWidth,
    required this.amplitude,
    required this.wavelength,
    required this.gap,
    required this.flowing,
  }) : super(repaint: clock);

  final Animation<double> clock;
  final double? value;
  final Color color;
  final Color trackColor;
  final double strokeWidth;
  final double amplitude;
  final double wavelength;
  final double gap;
  final bool flowing;

  // 不确定进度两段的节奏(与 M3 LinearProgressIndicator 同一套)
  static const _line1Head = Interval(
    0,
    750 / 1800,
    curve: Cubic(0.2, 0.0, 0.8, 1.0),
  );
  static const _line1Tail = Interval(
    333 / 1800,
    (333 + 750) / 1800,
    curve: Cubic(0.4, 0.0, 1.0, 1.0),
  );
  static const _line2Head = Interval(
    1000 / 1800,
    (1000 + 567) / 1800,
    curve: Cubic(0.0, 0.0, 0.65, 1.0),
  );
  static const _line2Tail = Interval(
    1267 / 1800,
    (1267 + 533) / 1800,
    curve: Cubic(0.10, 0.0, 0.45, 1.0),
  );

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    if (w <= 0) return;
    final cy = size.height / 2;
    final half = strokeWidth / 2;
    final active = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    final track = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    // 波形每 1.8s 往前流一个波长
    final phase = flowing ? clock.value * 2 * math.pi : 0.0;

    void flat(double a, double b) {
      // 圆头各占半个线宽,区间要扣掉
      if (b - a < 0) return;
      canvas.drawLine(Offset(a, cy), Offset(b, cy), track);
    }

    void wave(double a, double b, double amp) {
      if (b - a < 0) return;
      final path = Path()
        ..moveTo(a, cy + amp * math.sin(a / wavelength * 2 * math.pi - phase));
      for (var x = a + 1; x < b; x += 1) {
        path.lineTo(
          x,
          cy + amp * math.sin(x / wavelength * 2 * math.pi - phase),
        );
      }
      path.lineTo(b, cy + amp * math.sin(b / wavelength * 2 * math.pi - phase));
      canvas.drawPath(path, active);
    }

    final left = half;
    final right = w - half;
    final span = right - left;
    final v = value;
    if (v != null) {
      // 开头 10% 内、末尾 5% 内波浪压平
      final amp =
          amplitude *
          (v < .1
              ? v / .1
              : v > .95
              ? (1 - v) / .05
              : 1.0);
      final end = left + span * v;
      if (v > 0) wave(left, end, amp);
      final trackStart = v > 0 ? end + strokeWidth + gap : left;
      flat(trackStart, right);
      // 停止点:底轨末端一粒主色圆点
      canvas.drawCircle(Offset(right, cy), half, Paint()..color = color);
      return;
    }

    final t = clock.value;
    final segments = <(double, double)>[];
    final h1 = _line1Head.transform(t), t1 = _line1Tail.transform(t);
    final h2 = _line2Head.transform(t), t2 = _line2Tail.transform(t);
    if (h1 > t1) segments.add((t1, h1));
    if (h2 > t2) segments.add((t2, h2));
    // 先画底轨(进度段两侧各留缝),再画波浪段
    var cursor = left;
    for (final (a, b) in segments) {
      final sa = left + span * a, sb = left + span * b;
      flat(cursor, sa - strokeWidth - gap);
      cursor = sb + strokeWidth + gap;
    }
    flat(cursor, right);
    for (final (a, b) in segments) {
      wave(left + span * a, left + span * b, amplitude);
    }
  }

  @override
  bool shouldRepaint(_WavyPainter old) =>
      old.value != value ||
      old.color != color ||
      old.trackColor != trackColor ||
      old.flowing != flowing ||
      old.wavelength != wavelength;
}
