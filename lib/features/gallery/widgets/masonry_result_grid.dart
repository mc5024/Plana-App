import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../../core/ui/masonry_grid.dart';
import '../models.dart';

/// 图库网格要不要排成瀑布流:iPad(窗口短边 ≥ 600,横竖屏都算)默认瀑布流;
/// 手机,以及 iPad 分屏把窗口挤成手机宽时,仍是等高行。
bool galleryUsesMasonry(BuildContext context) =>
    MediaQuery.sizeOf(context).shortestSide >= 600;

/// 图库网格的瀑布流几何(iPad 上的默认排法):每列一样宽,格高按图的长宽比,
/// 下一张总落在当时最矮的那列。手机仍走等高行([JustifiedGridDelegate])。
///
/// 和等高行一样,每格四周还有 [inset](缩略图的描边 + 让位):图本身按长宽比,
/// 格子再加回这一圈 —— 所以格高 = (格宽 − inset) / 长宽比 + inset。
///
/// 几何本身复用 [MasonryGridLayout](灵感页同一套:顶边单调、两头二分),
/// 这里只把 inset 折进比例里。按(列数, 可用宽, 方向)缓存在条目列表上:
/// 滚动时每帧都要取,换列过渡每帧要起点、目标两套。
class MasonryResultDelegate extends SliverGridDelegate {
  const MasonryResultDelegate(
    this.items, {
    required this.cols,
    required this.gap,
    required this.inset,
  });

  final List<ResultImage> items;
  final int cols;
  final double gap;
  final double inset;

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) {
    final width = constraints.crossAxisExtent;
    final reverse = axisDirectionIsReversed(constraints.crossAxisDirection);
    final byKey = _layouts[items] ??= {};
    final key = (cols, width, reverse);
    final hit = byKey[key];
    if (hit != null) return hit;
    // iPad 拖窗口改宽时每帧一个新宽度,别让一份列表上的缓存越攒越多
    if (byKey.length >= _kMaxCachedLayouts) byKey.clear();
    final columns = math.max(1, cols);
    final tile = math.max(0.0, (width - gap * (columns - 1)) / columns);
    final image = math.max(1.0, tile - inset);
    // MasonryGridLayout 的格高 = 格宽 / 比例 + 附加高。把比例放大 tile/image 倍、
    // 附加高给 inset,得到的正好是 image / 长宽比 + inset。
    final scale = tile / image;
    return byKey[key] = MasonryGridLayout(
      crossAxisExtent: width,
      crossAxisCount: columns,
      aspects: [for (final r in items) _aspect(r) * scale],
      extents: List<double>.filled(items.length, inset),
      mainAxisSpacing: gap,
      crossAxisSpacing: gap,
      reverseCrossAxis: reverse,
    );
  }

  @override
  bool shouldRelayout(MasonryResultDelegate old) =>
      old.cols != cols ||
      old.gap != gap ||
      old.inset != inset ||
      !identical(old.items, items);

  /// 超长 / 超宽图按这个范围算格子,图在格子里 cover —— 与等高行同一个范围,
  /// 免得一张 1:4 的长图在一列里拉出四屏高。
  static double _aspect(ResultImage r) {
    final a = r.aspect;
    return a.isFinite && a > 0 ? a.clamp(.5, 2.5) : 1.0;
  }
}

/// 同一份条目列表上最多留几套几何:换列过渡两套(起点、目标),再加转屏前后各一档。
const _kMaxCachedLayouts = 6;

final _layouts = Expando<Map<(int, double, bool), MasonryGridLayout>>();

/// 换列过渡的几何插值:每一格从 [from] 的位置连续走到 [to] 的位置(而不是整片
/// 缩放再交叉淡化)。[t] 由调用方按曲线给 0..1。同相册面板的换档过渡。
class GridMorphDelegate extends SliverGridDelegate {
  const GridMorphDelegate(this.from, this.to, this.t);

  final SliverGridDelegate from;
  final SliverGridDelegate to;
  final double t;

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) => _MorphLayout(
    from.getLayout(constraints),
    to.getLayout(constraints),
    t,
  );

  /// 过渡中每一帧 t 都在变,一律重排。
  @override
  bool shouldRelayout(GridMorphDelegate old) => true;
}

class _MorphLayout extends SliverGridLayout {
  const _MorphLayout(this.a, this.b, this.t);

  final SliverGridLayout a, b;
  final double t;

  double _l(double x, double y) => x + (y - x) * t;

  @override
  SliverGridGeometry getGeometryForChildIndex(int index) {
    final ga = a.getGeometryForChildIndex(index);
    final gb = b.getGeometryForChildIndex(index);
    return SliverGridGeometry(
      scrollOffset: _l(ga.scrollOffset, gb.scrollOffset),
      crossAxisOffset: _l(ga.crossAxisOffset, gb.crossAxisOffset),
      mainAxisExtent: _l(ga.mainAxisExtent, gb.mainAxisExtent),
      crossAxisExtent: _l(ga.crossAxisExtent, gb.crossAxisExtent),
    );
  }

  @override
  double computeMaxScrollOffset(int childCount) => _l(
    a.computeMaxScrollOffset(childCount),
    b.computeMaxScrollOffset(childCount),
  );

  // 可见区间取两套布局的并集:插值后的位置夹在两者之间,取并集才不漏建边上那几格
  @override
  int getMinChildIndexForScrollOffset(double scrollOffset) => math.min(
    a.getMinChildIndexForScrollOffset(scrollOffset),
    b.getMinChildIndexForScrollOffset(scrollOffset),
  );

  @override
  int getMaxChildIndexForScrollOffset(double scrollOffset) => math.max(
    a.getMaxChildIndexForScrollOffset(scrollOffset),
    b.getMaxChildIndexForScrollOffset(scrollOffset),
  );
}
