// 图库瀑布流几何(MasonryResultDelegate,iPad 默认):去掉 inset 后图保持
// 长宽比、每格等宽且不出界、下一张落在最矮的列,以及首末下标不漏格。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/features/gallery/models.dart';
import 'package:plana_app/features/gallery/widgets/masonry_result_grid.dart';

ResultImage _r(int i, int w, int h) =>
    ResultImage(id: 'gen$i', width: w, height: h, seed: 0);

const _width = 616.0;

SliverConstraints _constraints(double width) => SliverConstraints(
  axisDirection: AxisDirection.down,
  growthDirection: GrowthDirection.forward,
  userScrollDirection: ScrollDirection.idle,
  scrollOffset: 0,
  precedingScrollExtent: 0,
  overlap: 0,
  remainingPaintExtent: 800,
  crossAxisExtent: width,
  crossAxisDirection: AxisDirection.right,
  viewportMainAxisExtent: 800,
  remainingCacheExtent: 1000,
  cacheOrigin: 0,
);

SliverGridLayout _layout(List<ResultImage> items, {int cols = 3}) =>
    MasonryResultDelegate(
      items,
      cols: cols,
      gap: 6,
      inset: 10,
    ).getLayout(_constraints(_width));

void main() {
  test('图本身保持长宽比(去掉四周 inset 之后),每格等宽', () {
    final items = [
      _r(0, 1216, 832),
      _r(1, 832, 1216),
      _r(2, 1024, 1024),
      _r(3, 832, 1216),
      _r(4, 1536, 640),
    ];
    final l = _layout(items);
    final tile = (_width - 6 * 2) / 3;
    for (var i = 0; i < items.length; i++) {
      final g = l.getGeometryForChildIndex(i);
      expect(g.crossAxisExtent, closeTo(tile, 1e-9));
      expect(
        (g.crossAxisExtent - 10) / (g.mainAxisExtent - 10),
        closeTo(items[i].aspect, 1e-9),
      );
    }
  });

  test('超长图按 1:2 截格子,不会一列拉出好几屏', () {
    final l = _layout([_r(0, 500, 4000)]);
    final g = l.getGeometryForChildIndex(0);
    expect(
      (g.crossAxisExtent - 10) / (g.mainAxisExtent - 10),
      closeTo(.5, 1e-9),
    );
  });

  test('下一张总落在当时最矮的那列(一样矮取靠左)', () {
    final items = [
      _r(0, 832, 1216),
      _r(1, 1216, 832),
      _r(2, 1024, 1024),
      _r(3, 832, 1216),
      _r(4, 1216, 832),
    ];
    final l = _layout(items);
    final tile = (_width - 6 * 2) / 3;
    final ends = List<double>.filled(3, 0);
    for (var i = 0; i < items.length; i++) {
      var col = 0;
      for (var c = 1; c < 3; c++) {
        if (ends[c] < ends[col]) col = c;
      }
      final g = l.getGeometryForChildIndex(i);
      expect(g.crossAxisOffset, closeTo(col * (tile + 6), 1e-9));
      expect(g.scrollOffset, closeTo(ends[col], 1e-9));
      ends[col] = g.trailingScrollOffset + 6;
    }
  });

  test('同一份列表、同一宽度复用同一套几何', () {
    final items = [for (var i = 0; i < 20; i++) _r(i, 832, 1216)];
    final d = MasonryResultDelegate(items, cols: 3, gap: 6, inset: 10);
    expect(
      identical(
        d.getLayout(_constraints(_width)),
        d.getLayout(_constraints(_width)),
      ),
      isTrue,
    );
  });

  test('随机比例:每格都在可用宽内,首末下标覆盖所有相交格', () {
    final rnd = math.Random(7);
    const sizes = [(832, 1216), (1216, 832), (1024, 1024), (640, 1536)];
    for (final cols in [2, 3, 4, 5]) {
      final items = [
        for (var i = 0; i < 300; i++)
          (() {
            final (w, h) = sizes[rnd.nextInt(sizes.length)];
            return _r(i, w, h);
          })(),
      ];
      final l = _layout(items, cols: cols);
      for (var i = 0; i < items.length; i++) {
        final g = l.getGeometryForChildIndex(i);
        expect(g.crossAxisOffset, greaterThanOrEqualTo(-1e-6));
        expect(
          g.crossAxisOffset + g.crossAxisExtent,
          lessThanOrEqualTo(_width + 1e-6),
        );
      }
      final end = l.computeMaxScrollOffset(items.length);
      for (var a = 0.0; a < end; a += 37) {
        final b = a + 600;
        final lo = l.getMinChildIndexForScrollOffset(a);
        final hi = l.getMaxChildIndexForScrollOffset(b);
        for (var i = 0; i < items.length; i++) {
          final g = l.getGeometryForChildIndex(i);
          if (g.scrollOffset < b && g.trailingScrollOffset > a) {
            expect(i >= lo && i <= hi, isTrue, reason: '[$a, $b) 第 $i 格');
          }
        }
      }
    }
  });
}
