import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import '../../../core/theme/app_theme.dart';
import '../gallery_store.dart';
import '../models.dart';
import 'result_thumb.dart' show ResultThumb;

/// 图库画布在屏幕上的位置登记。网格里点一张图回到画布时,[flyToCanvas] 按它
/// 算落点 —— 缩略图从格子里飞出来、边飞边放大,落到画布上那张图的位置
/// (M3 Expressive 的容器变换)。
///
/// 不用 GlobalKey:横屏平板上创作页和图库页各有一块画布,保活的 PageView 里
/// 两块同时挂着,GlobalKey 会撞。这里按「当前在前台(TickerMode 开着)」挑。
class CanvasFlightAnchor extends StatefulWidget {
  const CanvasFlightAnchor({super.key, required this.child});

  final Widget child;

  /// 前台那块画布的屏幕矩形;没有就是 null(调用方跳过飞行动画)。
  static Rect? currentRect() {
    for (final a in _live.reversed) {
      if (!a.mounted || !a._enabled) continue;
      final box = a.context.findRenderObject() as RenderBox?;
      if (box == null || !box.attached || !box.hasSize) continue;
      return box.localToGlobal(Offset.zero) & box.size;
    }
    return null;
  }

  static final _live = <_CanvasFlightAnchorState>[];

  @override
  State<CanvasFlightAnchor> createState() => _CanvasFlightAnchorState();
}

class _CanvasFlightAnchorState extends State<CanvasFlightAnchor> {
  bool _enabled = true;

  @override
  void initState() {
    super.initState();
    CanvasFlightAnchor._live.add(this);
  }

  @override
  void dispose() {
    CanvasFlightAnchor._live.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _enabled = TickerMode.valuesOf(context).enabled;
    return widget.child;
  }
}

/// 缩略图从 [from](格子里图的屏幕矩形)飞到画布上 [result] 的落点。
///
/// 画在根 Overlay 上,和收起的网格弹层同时进行:图像是从弹层里被拎出来、
/// 落到画布上。位移和缩放走慢速空间弹簧(落地略过头再定住),圆角从格子的
/// 10 收到 0;落定后淡出,露出底下画布的原图。只用格子里那份缩略图飞 —— 原图此刻
/// 多半还在读盘,飞行途中也看不出差别。
///
/// 「减弱动态效果」或者找不到画布时什么都不做,照旧直接切。
void flyToCanvas(
  BuildContext context, {
  required ResultImage result,
  required Rect from,
  required GalleryStore Function() store,
}) {
  if (Motion.reduced(context)) return;
  final box = CanvasFlightAnchor.currentRect();
  if (box == null || result.width <= 0 || result.height <= 0) return;
  // 画布里是 contain 摆的,算出图实际占的矩形
  final s = (box.width / result.width) < (box.height / result.height)
      ? box.width / result.width
      : box.height / result.height;
  final to = Rect.fromCenter(
    center: box.center,
    width: result.width * s,
    height: result.height * s,
  );
  // 和格子里那张同一份解码(见 ResultThumb.imageFor),起飞第一帧就有图。
  // 现在就取:弹层马上要收,[context] 之后就失效了
  final image = ResultThumb.imageFor(
    result,
    store,
    width: from.width,
    height: from.height,
    dpr: MediaQuery.devicePixelRatioOf(context),
  );
  final overlay = Overlay.of(context, rootOverlay: true);
  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => _Flight(
      from: from,
      to: to,
      image: image,
      onDone: () {
        if (entry.mounted) entry.remove();
      },
    ),
  );
  overlay.insert(entry);
}

class _Flight extends StatefulWidget {
  const _Flight({
    required this.from,
    required this.to,
    required this.image,
    required this.onDone,
  });

  final Rect from;
  final Rect to;
  final ImageProvider image;
  final VoidCallback onDone;

  @override
  State<_Flight> createState() => _FlightState();
}

class _FlightState extends State<_Flight> with SingleTickerProviderStateMixin {
  static const _fly = Duration(milliseconds: 520);
  static const _fade = Duration(milliseconds: 160);

  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: _fly + _fade,
  );

  // 前 520ms 飞,后 160ms 淡出
  late final double _split =
      _fly.inMilliseconds / (_fly + _fade).inMilliseconds;
  late final Animation<double> _move = CurvedAnimation(
    parent: _c,
    curve: Interval(0, _split, curve: Motion.spatialSlow),
  );
  late final Animation<double> _opacity = Tween(begin: 1.0, end: 0.0).animate(
    CurvedAnimation(
      parent: _c,
      curve: Interval(_split, 1, curve: Curves.easeOut),
    ),
  );

  @override
  void initState() {
    super.initState();
    _c.forward().whenCompleteOrCancel(widget.onDone);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) {
          final t = _move.value;
          // 弹簧会略过头:Rect.lerp 不夹 t,落点附近轻轻冲过再回来
          final r = Rect.lerp(widget.from, widget.to, t)!;
          final radius = lerpDouble(10, 0, t.clamp(0.0, 1.0))!;
          return Stack(
            children: [
              Positioned.fromRect(
                rect: r,
                child: Opacity(
                  opacity: _opacity.value,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(radius),
                    child: Image(
                      image: widget.image,
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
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
