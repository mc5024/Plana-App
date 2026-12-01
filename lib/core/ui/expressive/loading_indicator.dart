import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

import '../../theme/app_theme.dart';
import '../shapes/shapes.dart';

/// M3 Expressive 的加载指示器:一块形状在七种形状之间弹性变形,同时慢慢自转。
///
/// 取代页面级、等几秒就好的那种转圈(列表首屏、面板载入)。行内小转圈(按钮里
/// 那种 14–18dp 的)照旧用 [CircularProgressIndicator]:规范的最小尺寸是 24dp,
/// 再小形状就糊成一团。
///
/// 节奏照 Compose `LoadingIndicator`:每 650ms 换一个形状,变形走阻尼比 0.6、
/// 刚度 200 的弹簧(落定前过冲一下),每次变形顺手多转 90°;整体另有 4.666s
/// 一圈的匀速自转。[contained] 时垫一个 primaryContainer 圆底。
///
/// 「减弱动态效果」开着时不变形、只匀速转 —— 和系统转圈一样,「还在跑」的
/// 信号不能停。
class LoadingIndicator extends StatefulWidget {
  const LoadingIndicator({
    super.key,
    this.size = 48,
    this.contained = false,
    this.color,
    this.containerColor,
    this.semanticsLabel,
  });

  /// 外框边长。形状本体占 38/48。
  final double size;

  /// 垫一个圆底(放在图片 / 杂色背景上时用)。
  final bool contained;

  final Color? color;
  final Color? containerColor;
  final String? semanticsLabel;

  /// 变形顺序(与 Compose 一致)。
  static final List<RoundedPolygon> sequence = [
    MaterialShapes.softBurst,
    MaterialShapes.cookie9Sided,
    MaterialShapes.pentagon,
    MaterialShapes.pill,
    MaterialShapes.sunny,
    MaterialShapes.cookie4Sided,
    MaterialShapes.oval,
  ];

  static const Duration morphInterval = Duration(milliseconds: 650);
  static const Duration rotationPeriod = Duration(milliseconds: 4666);

  @override
  State<LoadingIndicator> createState() => _LoadingIndicatorState();
}

/// 各形状缩到同一视觉尺寸:按「真实外接框 / 旋转外接框」取最小的比例,
/// 转起来哪一角都不会出框。
final double _scaleFactor = () {
  var f = 1.0;
  for (final p in LoadingIndicator.sequence) {
    final b = p.calculateBounds();
    final m = p.calculateMaxBounds();
    f = math.min(f, math.max(b.width / m.width, b.height / m.height));
  }
  return f;
}();

final List<Morph> _morphs = [
  for (var i = 0; i < LoadingIndicator.sequence.length; i++)
    Morph(
      LoadingIndicator.sequence[i],
      LoadingIndicator.sequence[(i + 1) % LoadingIndicator.sequence.length],
    ),
];

final SpringDescription _morphSpring = SpringDescription.withDampingRatio(
  mass: 1,
  stiffness: 200,
  ratio: .6,
);

class _LoadingIndicatorState extends State<LoadingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _clock = AnimationController.unbounded(
    vsync: this,
  );

  @override
  void initState() {
    super.initState();
    // 以秒为单位的单调时钟,一直往上走;画的时候取模。
    _clock.animateWith(_Forever());
  }

  @override
  void dispose() {
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final color =
        widget.color ??
        (widget.contained ? scheme.onPrimaryContainer : scheme.primary);
    return Semantics(
      label: widget.semanticsLabel,
      child: SizedBox.square(
        dimension: widget.size,
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _LoadingPainter(
              clock: _clock,
              color: color,
              container: widget.contained
                  ? (widget.containerColor ?? scheme.primaryContainer)
                  : null,
              morph: !Motion.reduced(context),
            ),
          ),
        ),
      ),
    );
  }
}

/// 永不结束的匀速时钟:x(t) = t 秒。
class _Forever extends Simulation {
  @override
  double x(double time) => time;

  @override
  double dx(double time) => 1;

  @override
  bool isDone(double time) => false;
}

class _LoadingPainter extends CustomPainter {
  _LoadingPainter({
    required this.clock,
    required this.color,
    required this.container,
    required this.morph,
  }) : super(repaint: clock);

  final Animation<double> clock;
  final Color color;
  final Color? container;
  final bool morph;

  @override
  void paint(Canvas canvas, Size size) {
    final seconds = clock.value;
    final c = size.center(Offset.zero);
    final side = size.shortestSide;
    if (container != null) {
      canvas.drawCircle(c, side / 2, Paint()..color = container!);
    }

    const interval = 650 / 1000;
    const period = 4666 / 1000;
    final n = _morphs.length;
    final step = (seconds / interval).floor();
    final local = seconds - step * interval;
    final progress = morph
        ? SpringSimulation(_morphSpring, 0, 1, 0).x(local)
        : 0.0;
    final index = morph ? step % n : 0;
    // 每次变形多转 90°(随弹簧一起走),外加匀速自转
    final turns =
        (morph ? (step % 4 + progress) * .25 : 0.0) +
        (seconds % period) / period;

    final cubics = _morphs[index].toCubics(progress);
    // 形状在单位方框里;缩到 38/48 再乘统一比例,按自身外接框居中后绕中心转
    // (Compose 也是每帧按外接框重新居中,不对称的形状才不会晃着转)。
    final scale = side * (container != null ? 34 / 48 : 38 / 48) * _scaleFactor;
    final scaled = pathFromCubics(cubics).transform(
      (Matrix4.identity()..scaleByDouble(scale, scale, 1, 1)).storage,
    );
    final b = scaled.getBounds().center;
    final m = Matrix4.identity()
      ..translateByDouble(c.dx, c.dy, 0, 1)
      ..rotateZ(turns * 2 * math.pi)
      ..translateByDouble(-b.dx, -b.dy, 0, 1);
    canvas.drawPath(
      scaled.transform(m.storage),
      Paint()
        ..color = color
        ..isAntiAlias = true,
    );
  }

  @override
  bool shouldRepaint(_LoadingPainter old) =>
      old.color != color || old.container != container || old.morph != morph;
}

/// 页面 / 面板正中的加载态:[LoadingIndicator] 居中。
class CenteredLoading extends StatelessWidget {
  const CenteredLoading({super.key, this.size = 48, this.contained = false});

  final double size;
  final bool contained;

  @override
  Widget build(BuildContext context) => Center(
    child: LoadingIndicator(size: size, contained: contained),
  );
}
