import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/rendering.dart';

/// 无第三方依赖的瀑布流 Sliver 布局。每格高 = 格宽 / [aspects] 里的宽高比
/// + [extents] 里的固定高(卡片底下的标题行之类,不随格宽缩放),下一格总是落在
/// 当前最短列;滚动协议仍是标准 SliverGrid,懒构建与回收不变。
///
/// 宽高比为 `double.infinity` 表示这格没有按比例的那一截,整格只有 [extents]
/// 给的高(加载占位之类);NaN、≤0 按 1 算。
///
/// 几何按(列数, 可用宽, 间距, 方向, 附加高)缓存在**比例列表对象**上:滚动时每帧
/// 都要取一次布局,换列过渡每帧要起点、目标两套,现算就是每帧把整片重排一遍。
/// 所以同一份内容要传同一个列表对象(内容变了才换);换了列表,旧缓存随之回收。
class MasonryGridDelegate extends SliverGridDelegate {
  const MasonryGridDelegate({
    required this.crossAxisCount,
    required this.aspects,
    this.extents,
    this.mainAxisSpacing = 0,
    this.crossAxisSpacing = 0,
  });

  final int crossAxisCount;
  final List<double> aspects;

  /// 每格在按比例那一截之外再加的固定高;null = 都不加。长度与 [aspects] 一致。
  final List<double>? extents;
  final double mainAxisSpacing;
  final double crossAxisSpacing;

  /// 给定可用宽下的布局,走缓存。页面自己算落点(字母条跳转等)也用它,
  /// 和网格实际排出来的是同一份。
  MasonryGridLayout layoutFor(
    double crossAxisExtent, {
    bool reverseCrossAxis = false,
  }) {
    final byKey = _layouts[aspects] ??= {};
    final key = (
      crossAxisCount,
      crossAxisExtent,
      mainAxisSpacing,
      crossAxisSpacing,
      reverseCrossAxis,
      extents,
    );
    final hit = byKey[key];
    if (hit != null) return hit;
    // iPad 拖窗口改宽时每帧一个新宽度,别让一份列表上的缓存越攒越多
    if (byKey.length >= _kMaxCachedLayouts) byKey.clear();
    return byKey[key] = MasonryGridLayout(
      crossAxisExtent: crossAxisExtent,
      reverseCrossAxis: reverseCrossAxis,
      crossAxisCount: crossAxisCount,
      aspects: aspects,
      extents: extents,
      mainAxisSpacing: mainAxisSpacing,
      crossAxisSpacing: crossAxisSpacing,
    );
  }

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) => layoutFor(
    constraints.crossAxisExtent,
    reverseCrossAxis: axisDirectionIsReversed(constraints.crossAxisDirection),
  );

  @override
  bool shouldRelayout(covariant MasonryGridDelegate oldDelegate) {
    if (crossAxisCount != oldDelegate.crossAxisCount ||
        mainAxisSpacing != oldDelegate.mainAxisSpacing ||
        crossAxisSpacing != oldDelegate.crossAxisSpacing) {
      return true;
    }
    return !_sameValues(aspects, oldDelegate.aspects) ||
        !_sameValues(extents, oldDelegate.extents);
  }

  static bool _sameValues(List<double>? a, List<double>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// 同一份比例列表上最多留几套几何。换列过渡只要两套(起点、目标),再加转屏
/// 前后各一档也够了。
const _kMaxCachedLayouts = 6;

final _layouts =
    Expando<
      Map<(int, double, double, double, bool, List<double>?), MasonryGridLayout>
    >();

/// [MasonryGridDelegate] 排出来的几何。
///
/// 每格都落在当时最短的那列,而最短列的底只增不减,所以各格**顶边单调不减**;
/// 底边不单调(短卡可能排在长卡之后),另记一份前缀最大值,两头都能二分。
class MasonryGridLayout extends SliverGridLayout {
  factory MasonryGridLayout({
    required double crossAxisExtent,
    required int crossAxisCount,
    required List<double> aspects,
    List<double>? extents,
    double mainAxisSpacing = 0,
    double crossAxisSpacing = 0,
    bool reverseCrossAxis = false,
  }) {
    assert(extents == null || extents.length == aspects.length);
    final columns = crossAxisCount < 1 ? 1 : crossAxisCount;
    // 窄到放不下间距时格宽记 0:负宽会让列底往回退,顶边就不单调了
    final tileWidth = math.max(
      0.0,
      (crossAxisExtent - crossAxisSpacing * (columns - 1)) / columns,
    );
    final n = aspects.length;
    final top = Float64List(n), cross = Float64List(n);
    final h = Float64List(n), reach = Float64List(n);
    final ends = List<double>.filled(columns, 0);
    var deepest = 0.0;
    for (var i = 0; i < n; i++) {
      var column = 0;
      for (var c = 1; c < columns; c++) {
        if (ends[c] < ends[column]) column = c;
      }
      final start = ends[column];
      final a = aspects[i];
      final ratio = a == double.infinity
          ? 0.0
          : tileWidth / (a.isFinite && a > 0 ? a : 1);
      final extra = extents?[i] ?? 0;
      final height = ratio + (extra > 0 ? extra : 0);
      final rawCross = column * (tileWidth + crossAxisSpacing);
      top[i] = start;
      cross[i] = reverseCrossAxis
          ? crossAxisExtent - rawCross - tileWidth
          : rawCross;
      h[i] = height;
      deepest = math.max(deepest, start + height);
      reach[i] = deepest;
      ends[column] = start + height + mainAxisSpacing;
    }
    final maxEnd = ends.reduce((a, b) => a > b ? a : b);
    return MasonryGridLayout._(
      top,
      cross,
      h,
      reach,
      tileWidth,
      maxEnd - mainAxisSpacing,
    );
  }

  const MasonryGridLayout._(
    this._top,
    this._cross,
    this._h,
    this._reach,
    this._tileWidth,
    this._maxScrollOffset,
  );

  final Float64List _top;
  final Float64List _cross;
  final Float64List _h;

  /// 前 i 格(含)底边的最大值。
  final Float64List _reach;
  final double _tileWidth;
  final double _maxScrollOffset;

  @override
  SliverGridGeometry getGeometryForChildIndex(int index) {
    // 越界的下标 RenderSliverGrid 只拿来试探「还有没有下一个」,给个末尾的空格子
    if (index < 0 || index >= _top.length) {
      return SliverGridGeometry(
        scrollOffset: computeMaxScrollOffset(_top.length),
        crossAxisOffset: 0,
        mainAxisExtent: 0,
        crossAxisExtent: 0,
      );
    }
    return SliverGridGeometry(
      scrollOffset: _top[index],
      crossAxisOffset: _cross[index],
      mainAxisExtent: _h[index],
      crossAxisExtent: _tileWidth,
    );
  }

  /// 第一格底边够到 [scrollOffset] 的下标(再往前的都整个在它上方);
  /// 一格都够不到给最后一格。
  @override
  int getMinChildIndexForScrollOffset(double scrollOffset) {
    final n = _reach.length;
    if (n == 0) return 0;
    var lo = 0, hi = n;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_reach[mid] >= scrollOffset) {
        hi = mid;
      } else {
        lo = mid + 1;
      }
    }
    return lo < n ? lo : n - 1;
  }

  /// 最后一格顶边不晚于 [scrollOffset] 的下标(之后的都整个在它下方)。
  @override
  int getMaxChildIndexForScrollOffset(double scrollOffset) {
    var lo = 0, hi = _top.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_top[mid] > scrollOffset) {
        hi = mid;
      } else {
        lo = mid + 1;
      }
    }
    return lo > 0 ? lo - 1 : 0;
  }

  @override
  double computeMaxScrollOffset(int childCount) {
    if (childCount <= 0 || _top.isEmpty) return 0;
    return math.max(0.0, _maxScrollOffset);
  }
}
