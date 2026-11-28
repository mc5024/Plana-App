import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/ui/masonry_grid.dart';

/// 原先灵感页里那份逐格线性扫描的瀑布流,作对照。
({List<SliverGridGeometry> g, double max}) _reference(
  double width,
  int cols,
  List<double> aspects,
  double gap,
) {
  final tileW = (width - gap * (cols - 1)) / cols;
  final ends = List<double>.filled(cols, 0);
  final out = <SliverGridGeometry>[];
  for (final a in aspects) {
    var c = 0;
    for (var k = 1; k < cols; k++) {
      if (ends[k] < ends[c]) c = k;
    }
    final h = tileW / a;
    out.add(
      SliverGridGeometry(
        scrollOffset: ends[c],
        crossAxisOffset: c * (tileW + gap),
        mainAxisExtent: h,
        crossAxisExtent: tileW,
      ),
    );
    ends[c] = ends[c] + h + gap;
  }
  return (g: out, max: ends.reduce(math.max) - gap);
}

int _refMin(List<SliverGridGeometry> g, double off) {
  for (var i = 0; i < g.length; i++) {
    if (g[i].scrollOffset + g[i].mainAxisExtent >= off) return i;
  }
  return g.length - 1;
}

int _refMax(List<SliverGridGeometry> g, double off) {
  var last = 0;
  for (var i = 0; i < g.length; i++) {
    if (g[i].scrollOffset > off) break;
    last = i;
  }
  return last;
}

void main() {
  test('二分查找与逐格扫描结果一致', () {
    final rnd = math.Random(7);
    for (var round = 0; round < 40; round++) {
      final cols = 1 + rnd.nextInt(6);
      final n = rnd.nextInt(120);
      final aspects = [for (var i = 0; i < n; i++) .5 + rnd.nextDouble() * 1.5];
      final width = 300 + rnd.nextDouble() * 900;
      final ref = _reference(width, cols, aspects, 10);
      final layout = MasonryGridLayout(
        crossAxisExtent: width,
        crossAxisCount: cols,
        aspects: aspects,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
      );
      for (var i = 0; i < n; i++) {
        final a = layout.getGeometryForChildIndex(i), b = ref.g[i];
        expect(a.scrollOffset, b.scrollOffset);
        expect(a.crossAxisOffset, b.crossAxisOffset);
        expect(a.mainAxisExtent, b.mainAxisExtent);
      }
      if (n > 0) expect(layout.computeMaxScrollOffset(n), ref.max);
      for (var k = 0; k < 60; k++) {
        final off = rnd.nextDouble() * (ref.max + 400) - 50;
        if (n == 0) {
          expect(layout.getMinChildIndexForScrollOffset(off), 0);
          expect(layout.getMaxChildIndexForScrollOffset(off), 0);
          continue;
        }
        expect(
          layout.getMinChildIndexForScrollOffset(off),
          _refMin(ref.g, off),
        );
        expect(
          layout.getMaxChildIndexForScrollOffset(off),
          _refMax(ref.g, off),
        );
      }
    }
  });

  test('同一份比例表复用缓存;附加高与无比例格按固定高算', () {
    final aspects = [1.0, double.infinity, .5];
    final extents = [20.0, 120.0, 0.0];
    final d = MasonryGridDelegate(
      crossAxisCount: 1,
      aspects: aspects,
      extents: extents,
      mainAxisSpacing: 8,
    );
    final layout = d.layoutFor(100);
    expect(identical(layout, d.layoutFor(100)), isTrue);
    expect(identical(layout, d.layoutFor(120)), isFalse);
    expect(layout.getGeometryForChildIndex(0).mainAxisExtent, 120);
    expect(layout.getGeometryForChildIndex(1).mainAxisExtent, 120);
    expect(layout.getGeometryForChildIndex(1).scrollOffset, 128);
    expect(layout.getGeometryForChildIndex(2).mainAxisExtent, 200);
    expect(layout.computeMaxScrollOffset(3), 128 + 128 + 200);
  });
}
