// 法典瀑布流几何(CodexMasonryLayout)。
//
// 这份几何交给 SliverGrid 按下标取,SliverGrid 只按「首个 / 末个可能可见的下标」
// 去建子项 —— 两个下标算紧了,滚到某些位置就会凭空缺一张;而瀑布流的底边不单调,
// 最容易在这儿算错。所以除了摆放规则,还拿随机数据把可见区间扫一遍,换列数过渡
// 的插值布局也一起扫。
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/ui/pinch_columns.dart';
import 'package:plana_app/features/inspiration/codex/codex_masonry.dart';
import 'package:plana_app/features/inspiration/codex/codex_models.dart';

CodexEntry _e(int i, int w, int h) =>
    CodexEntry(id: '$i', title: '', tags: '', imageWidth: w, imageHeight: h);

SliverConstraints _constraints(double width) => SliverConstraints(
  axisDirection: AxisDirection.down,
  growthDirection: GrowthDirection.forward,
  userScrollDirection: ScrollDirection.idle,
  scrollOffset: 0,
  precedingScrollExtent: 0,
  overlap: 0,
  remainingPaintExtent: 600,
  crossAxisExtent: width,
  crossAxisDirection: AxisDirection.right,
  viewportMainAxisExtent: 600,
  remainingCacheExtent: 1100,
  cacheOrigin: 0,
);

/// 与 [a, b) 相交的下标,都得落在 SliverGrid 会去建的区间里。
void _expectCovers(SliverGridLayout layout, int n, double a, double b) {
  final lo = layout.getMinChildIndexForScrollOffset(a);
  final hi = layout.getMaxChildIndexForScrollOffset(b);
  for (var i = 0; i < n; i++) {
    final g = layout.getGeometryForChildIndex(i);
    if (g.scrollOffset < b && g.trailingScrollOffset > a) {
      expect(
        i >= lo && i <= hi,
        isTrue,
        reason: '[$a, $b) 里的第 $i 条不在 [$lo, $hi]',
      );
    }
  }
  if (lo < n) expect(hi, greaterThanOrEqualTo(lo), reason: '末位不能早于首位');
}

void main() {
  test('按顺序进当时最矮的一列,一样矮取靠左;卡高 = 列宽 / 比例', () {
    // 宽 210、缝 10、两列:列宽 100
    final layout = CodexMasonryLayout(
      [_e(0, 100, 100), _e(1, 100, 200), _e(2, 100, 100), _e(3, 200, 100)],
      cols: 2,
      width: 210,
      gap: 10,
    );
    SliverGridGeometry g(int i) => layout.getGeometryForChildIndex(i);
    expect(layout.columnWidth, 100);

    expect((g(0).crossAxisOffset, g(0).scrollOffset), (0, 0));
    expect(g(0).mainAxisExtent, 100);
    expect((g(1).crossAxisOffset, g(1).scrollOffset), (110, 0));
    expect(g(1).mainAxisExtent, 200);
    // 左列到 110 比右列 210 矮
    expect((g(2).crossAxisOffset, g(2).scrollOffset), (0, 110));
    // 左列 220 比右列 210 高,进右列;横图只有 50 高
    expect((g(3).crossAxisOffset, g(3).scrollOffset), (110, 210));
    expect(g(3).mainAxisExtent, 50);

    expect(layout.computeMaxScrollOffset(4), 260);
  });

  test('没有尺寸的词条按竖图 .75 排,不塌成 0 高', () {
    final layout = CodexMasonryLayout(
      [const CodexEntry(id: 'x', title: '', tags: '')],
      cols: 1,
      width: 300,
      gap: 10,
    );
    expect(layout.getGeometryForChildIndex(0).mainAxisExtent, 400);
  });

  test('越界下标给末尾的空格子,空批次不崩', () {
    final layout = CodexMasonryLayout(
      [_e(0, 1, 1)],
      cols: 2,
      width: 210,
      gap: 10,
    );
    final g = layout.getGeometryForChildIndex(5);
    expect(g.scrollOffset, 100);
    expect(g.mainAxisExtent, 0);

    final empty = CodexMasonryLayout([], cols: 3, width: 300, gap: 10);
    expect(empty.computeMaxScrollOffset(0), 0);
    expect(empty.getMinChildIndexForScrollOffset(0), 0);
    expect(empty.getMaxChildIndexForScrollOffset(500), 0);
  });

  test('随机批次:任意可见区间里的每一条都在建的范围内(含换列过渡的插值)', () {
    final r = math.Random(7);
    final entries = [
      for (var i = 0; i < 400; i++)
        _e(i, 200 + r.nextInt(1800), 200 + r.nextInt(1800)),
    ];
    final masonry = CodexMasonry(gap: 10);
    const width = 341.0;
    for (var cols = 1; cols <= 4; cols++) {
      final layout = masonry.layout(entries, cols, width);
      final end = layout.computeMaxScrollOffset(entries.length);
      for (var k = 0; k < 300; k++) {
        final a = r.nextDouble() * end;
        _expectCovers(layout, entries.length, a, a + 20 + r.nextDouble() * 900);
      }
    }
    for (final (from, to) in [(2, 3), (3, 1), (4, 2)]) {
      for (final t in [.2, .5, .9]) {
        final layout = ZoomGridDelegate(
          (n) => masonry.delegate(entries, n),
          from,
          to,
          t,
        ).getLayout(_constraints(width));
        final end = layout.computeMaxScrollOffset(entries.length);
        for (var k = 0; k < 200; k++) {
          final a = r.nextDouble() * end;
          _expectCovers(layout, entries.length, a, a + 600);
        }
      }
    }
  });

  group('版式:顶上横跨块、图下文字、长图裁切', () {
    // 宽 430、缝 10、四列:列宽 100
    final entries = [_e(0, 100, 100), _e(1, 100, 400), _e(2, 100, 100)];
    MasonryStyle style({double heroH = 300, double sideH = 120}) =>
        MasonryStyle(
          key: (heroH, sideH),
          minAspect: .75,
          footer: (_) => 20,
          leads: (cols) => cols >= 3
              ? [
                  MasonryLead(span: 2, height: (_) => heroH),
                  MasonryLead(span: cols - 2, height: (_) => sideH),
                ]
              : [
                  MasonryLead(span: cols, height: (_) => heroH),
                  MasonryLead(span: cols, height: (_) => sideH),
                ],
        );

    test('并排:大块占左两列,右块占右两列;卡片先补矮的那边', () {
      final layout = CodexMasonryLayout(
        entries,
        cols: 4,
        width: 430,
        gap: 10,
        style: style(),
      );
      SliverGridGeometry g(int i) => layout.getGeometryForChildIndex(i);
      expect((g(0).crossAxisOffset, g(0).scrollOffset), (0, 0));
      expect((g(0).crossAxisExtent, g(0).mainAxisExtent), (210, 300));
      expect((g(1).crossAxisOffset, g(1).scrollOffset), (220, 0));
      expect((g(1).crossAxisExtent, g(1).mainAxisExtent), (210, 120));
      // 词条从右边(130 处)接着排:图高 100 + 文字 20
      expect((g(2).crossAxisOffset, g(2).scrollOffset), (220, 130));
      expect(g(2).mainAxisExtent, 120);
      // 1:4 的长图按 .75 裁:133.3 + 20
      expect((g(3).crossAxisOffset, g(3).scrollOffset), (330, 130));
      expect(g(3).mainAxisExtent, closeTo(100 / .75 + 20, 1e-9));
      expect(g(3).crossAxisExtent, 100);
      expect((g(4).crossAxisOffset, g(4).scrollOffset), (220, 260));
    });

    test('两列以下:两块各占一整行,上下叠', () {
      final layout = CodexMasonryLayout(
        entries,
        cols: 2,
        width: 210,
        gap: 10,
        style: style(),
      );
      SliverGridGeometry g(int i) => layout.getGeometryForChildIndex(i);
      expect((g(0).scrollOffset, g(0).crossAxisExtent), (0, 210));
      expect((g(1).scrollOffset, g(1).crossAxisExtent), (310, 210));
      expect((g(2).crossAxisOffset, g(2).scrollOffset), (0, 440));
      expect((g(3).crossAxisOffset, g(3).scrollOffset), (110, 440));
    });

    test('版式的 key 变了才作废缓存', () {
      final masonry = CodexMasonry(gap: 10);
      final first = masonry.layout(entries, 4, 430, style: style());
      expect(
        identical(masonry.layout(entries, 4, 430, style: style()), first),
        isTrue,
      );
      final taller = masonry.layout(entries, 4, 430, style: style(heroH: 500));
      expect(identical(taller, first), isFalse);
      expect(taller.getGeometryForChildIndex(0).mainAxisExtent, 500);
    });

    test('随机批次 + 横跨块:可见区间不漏建(含换列过渡)', () {
      final r = math.Random(11);
      final many = [
        for (var i = 0; i < 300; i++)
          _e(i, 200 + r.nextInt(1800), 200 + r.nextInt(1800)),
      ];
      final masonry = CodexMasonry(gap: 10);
      const width = 800.0;
      final st = style(heroH: 640, sideH: 260);
      final n = many.length + 2;
      for (var cols = 1; cols <= 6; cols++) {
        final layout = masonry.layout(many, cols, width, style: st);
        final end = layout.computeMaxScrollOffset(n);
        for (var k = 0; k < 200; k++) {
          final a = r.nextDouble() * end;
          _expectCovers(layout, n, a, a + 20 + r.nextDouble() * 900);
        }
      }
      for (final (from, to) in [(2, 3), (4, 2), (5, 6)]) {
        for (final t in [.2, .5, .9]) {
          final layout = ZoomGridDelegate(
            (c) => masonry.delegate(many, c, style: st),
            from,
            to,
            t,
          ).getLayout(_constraints(width));
          final end = layout.computeMaxScrollOffset(n);
          for (var k = 0; k < 150; k++) {
            final a = r.nextDouble() * end;
            _expectCovers(layout, n, a, a + 600);
          }
        }
      }
    });
  });

  test('几何按(批次, 列数, 宽)缓存;换一批词条整份作废', () {
    final masonry = CodexMasonry(gap: 10);
    final a = [_e(0, 1, 1), _e(1, 1, 2)];
    final first = masonry.layout(a, 2, 300);
    expect(identical(masonry.layout(a, 2, 300), first), isTrue);
    expect(identical(masonry.layout(a, 3, 300), first), isFalse);
    expect(identical(masonry.layout([...a], 2, 300), first), isFalse);
  });

  testWidgets('交给 SliverGrid 真跑:滚到底、来回跳、过渡中都不缺格也不报断言', (tester) async {
    final r = math.Random(3);
    final entries = [
      for (var i = 0; i < 300; i++)
        _e(i, 300 + r.nextInt(1500), 300 + r.nextInt(1500)),
    ];
    final masonry = CodexMasonry(gap: 10);
    final ctrl = ScrollController();
    addTearDown(ctrl.dispose);

    Future<void> pumpGrid(SliverGridDelegate delegate) => tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: CustomScrollView(
          controller: ctrl,
          slivers: [
            SliverGrid(
              gridDelegate: delegate,
              delegate: SliverChildBuilderDelegate(
                (_, i) => SizedBox(key: ValueKey(i)),
                childCount: entries.length,
              ),
            ),
          ],
        ),
      ),
    );

    // 800 宽的测试画布,三列时列宽 260
    await pumpGrid(masonry.delegate(entries, 3));
    final layout = masonry.layout(entries, 3, 800);
    for (final to in [0.0, 3000.0, 1e9, 1234.0, 0.0]) {
      ctrl.jumpTo(to.clamp(0, ctrl.position.maxScrollExtent));
      await tester.pump();
      // 视口里该有的每一张都建出来了,位置对得上
      final top = ctrl.offset;
      for (var i = 0; i < entries.length; i++) {
        final g = layout.getGeometryForChildIndex(i);
        if (g.scrollOffset < top + 600 && g.trailingScrollOffset > top) {
          final rect = tester.getRect(find.byKey(ValueKey(i)));
          expect(rect.left, closeTo(g.crossAxisOffset, .01));
          expect(rect.top, closeTo(g.scrollOffset - top, .01));
        }
      }
    }
    expect(
      ctrl.position.maxScrollExtent,
      closeTo(layout.computeMaxScrollOffset(entries.length) - 600, .01),
    );

    for (final t in [.1, .4, .8]) {
      ctrl.jumpTo(1500);
      await pumpGrid(
        ZoomGridDelegate((n) => masonry.delegate(entries, n), 3, 2, t),
      );
    }
    expect(tester.takeException(), isNull);
  });
}
