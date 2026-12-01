// M3 Expressive 基础件:按钮变形边框、弹簧曲线、连接式按钮组、形状加载指示器、
// 波浪进度、分组列表。钉住的是「形状算对了、插值是连续的、交互语义跟分段按钮一致」。
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/core/ui/expressive/expressive.dart';
import 'package:plana_app/core/ui/shapes/shapes.dart';

/// 左上角那一点在不在形状里:圆角越小,越靠角的点越先被包进去。
bool _covers(OutlinedBorder b, Rect r, double d) =>
    b.getOuterPath(r).contains(Offset(r.left + d, r.top + d));

Widget _app(Widget child, {ThemeData? theme}) => MaterialApp(
  theme: theme ?? AppTheme.light(),
  home: Scaffold(body: Center(child: child)),
);

void main() {
  group('PressMorphBorder', () {
    const rect = Rect.fromLTWH(0, 0, 200, 40);

    test('平时是胶囊,按下圆角收到短边的 0.2,选中停在 0.3', () {
      // 40 高:胶囊圆角 20、按下 8、选中 12
      expect(_covers(PressMorphBorder.pressed, rect, 3), isTrue);
      expect(_covers(PressMorphBorder.selected, rect, 3), isFalse);
      expect(_covers(PressMorphBorder.selected, rect, 4.5), isTrue);
      expect(_covers(PressMorphBorder.rest, rect, 4.5), isFalse);
      expect(_covers(PressMorphBorder.rest, rect, 6.5), isTrue);
    });

    test('两个 PressMorphBorder 之间连续插值,和胶囊边框也能插', () {
      final mid = ShapeBorder.lerp(
        PressMorphBorder.rest,
        PressMorphBorder.pressed,
        .5,
      )!;
      expect(mid, isA<PressMorphBorder>());
      expect((mid as PressMorphBorder).squeeze, closeTo(.5, 1e-9));
      final fromStadium = ShapeBorder.lerp(
        const StadiumBorder(),
        PressMorphBorder.pressed,
        .25,
      );
      expect(fromStadium, isA<PressMorphBorder>());
      expect((fromStadium as PressMorphBorder).squeeze, closeTo(.25, 1e-9));
    });

    test('copyWith 带上描边(描边按钮靠它)时形状进度不丢', () {
      final b = PressMorphBorder.pressed.copyWith(
        side: const BorderSide(width: 2),
      );
      expect(b.squeeze, 1);
      expect(b.side.width, 2);
    });

    testWidgets('主题里的实心按钮按下时形状变成按下态', (tester) async {
      await tester.pumpWidget(
        _app(FilledButton(onPressed: () {}, child: const Text('生成'))),
      );
      OutlinedBorder shape() =>
          tester
                  .widget<Material>(
                    find.descendant(
                      of: find.byType(FilledButton),
                      matching: find.byType(Material),
                    ),
                  )
                  .shape!
              as OutlinedBorder;
      expect(shape(), PressMorphBorder.rest);
      final g = await tester.startGesture(
        tester.getCenter(find.byType(FilledButton)),
      );
      await tester.pump();
      expect(shape(), PressMorphBorder.pressed);
      await g.up();
      await tester.pumpAndSettle();
      expect(shape(), PressMorphBorder.rest);
    });
  });

  group('M3E 弹簧', () {
    test('快速空间曲线:看得见的过冲,终点正好是 1', () {
      var peak = 0.0;
      for (var i = 1; i < 1000; i++) {
        final v = Motion.spatialFast.transform(i / 1000);
        if (v > peak) peak = v;
      }
      expect(peak, greaterThan(1.05));
      expect(peak, lessThan(1.15));
      expect(Motion.spatialFast.transform(1), 1);
      expect(Motion.spatial.transform(1), 1);
      expect(Motion.spatialSlow.transform(0), 0);
    });

    test('SpringCurve.fit 照抄阻尼比', () {
      final c = SpringCurve.fit(
        Springs.defaultSpatial,
        const Duration(milliseconds: 350),
      );
      expect(c.dampingRatio, closeTo(.8, 1e-6));
      expect(c.omega, closeTo(6.82, .01));
      expect(c.transform(1), 1);
    });

    test('令牌阻尼比与规范一致', () {
      double ratio(SpringDescription s) =>
          s.damping / (2 * math.sqrt(s.stiffness * s.mass));
      expect(ratio(Springs.fastSpatial), closeTo(.6, 1e-6));
      expect(ratio(Springs.defaultSpatial), closeTo(.8, 1e-6));
      expect(ratio(Springs.defaultEffects), closeTo(1, 1e-6));
    });
  });

  group('ButtonGroup', () {
    Future<void> pump(
      WidgetTester tester,
      Set<int> selected,
      ValueChanged<Set<int>> onChanged, {
      bool multi = false,
      bool empty = false,
      double? width,
    }) => tester.pumpWidget(
      _app(
        SizedBox(
          width: width,
          child: ButtonGroup<int>(
            segments: const [
              ButtonSegment(value: 0, label: Text('今日')),
              ButtonSegment(value: 1, label: Text('本周的数据')),
              ButtonSegment(value: 2, label: Text('本月')),
            ],
            selected: selected,
            multiSelectionEnabled: multi,
            emptySelectionAllowed: empty,
            onSelectionChanged: onChanged,
          ),
        ),
      ),
    );

    testWidgets('单选:点别的段换选中,点已选的不取消', (tester) async {
      Set<int>? got;
      await pump(tester, {1}, (s) => got = s);
      await tester.tap(find.text('今日'));
      expect(got, {0});
      got = null;
      await tester.tap(find.text('本周的数据'));
      expect(got, isNull);
    });

    testWidgets('允许空选时点已选的取消;多选时累加', (tester) async {
      Set<int>? got;
      await pump(tester, {1}, (s) => got = s, empty: true);
      await tester.tap(find.text('本周的数据'));
      expect(got, <int>{});
      await pump(tester, {1}, (s) => got = s, multi: true);
      await tester.tap(find.text('本月'));
      expect(got, {1, 2});
    });

    testWidgets('各段等宽;父级给满宽时平分', (tester) async {
      await pump(tester, {1}, (_) {});
      final widths = [
        for (final t in ['今日', '本周的数据', '本月'])
          tester
              .getSize(
                find.ancestor(
                  of: find.text(t),
                  matching: find.byType(
                    TweenAnimationBuilder<(double, double)>,
                  ),
                ),
              )
              .width,
      ];
      expect(widths[0], closeTo(widths[1], .01));
      expect(widths[1], closeTo(widths[2], .01));

      await pump(tester, {1}, (_) {}, width: 302);
      final w = tester
          .getSize(
            find.ancestor(
              of: find.text('今日'),
              matching: find.byType(TweenAnimationBuilder<(double, double)>),
            ),
          )
          .width;
      expect(w, closeTo((302 - 2 * ButtonGroup.gap) / 3, .01));
    });

    testWidgets('选中段报 selected 语义', (tester) async {
      await pump(tester, {2}, (_) {});
      expect(
        tester.getSemantics(find.text('本月')),
        matchesSemantics(
          isButton: true,
          isSelected: true,
          hasSelectedState: true,
          isEnabled: true,
          hasEnabledState: true,
          isInMutuallyExclusiveGroup: true,
          hasTapAction: true,
          isFocusable: true,
          hasFocusAction: true,
          label: '本月',
        ),
      );
    });

    testWidgets('多选组不报「多选一」', (tester) async {
      await pump(tester, {2}, (_) {}, multi: true);
      expect(
        tester.getSemantics(find.text('本月')),
        matchesSemantics(
          isButton: true,
          isSelected: true,
          hasSelectedState: true,
          isEnabled: true,
          hasEnabledState: true,
          hasTapAction: true,
          isFocusable: true,
          hasFocusAction: true,
          label: '本月',
        ),
      );
    });
  });

  group('LoadingIndicator / 波浪进度', () {
    testWidgets('加载指示器一直在动,能正常画', (tester) async {
      await tester.pumpWidget(_app(const LoadingIndicator(contained: true)));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 900));
      expect(tester.takeException(), isNull);
      expect(tester.hasRunningAnimations, isTrue);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('减弱动态效果下也照常画(只转不变形)', (tester) async {
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: _app(const LoadingIndicator()),
        ),
      );
      await tester.pump(const Duration(milliseconds: 700));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    test('七个形状首尾相接地变形', () {
      expect(LoadingIndicator.sequence, hasLength(7));
      final m = Morph(MaterialShapes.softBurst, MaterialShapes.cookie9Sided);
      expect(m.toCubics(0), isNotEmpty);
      expect(m.toCubics(1), isNotEmpty);
    });

    testWidgets('波浪进度:确定 / 不确定都能画,确定时报百分比', (tester) async {
      await tester.pumpWidget(
        _app(
          const SizedBox(
            width: 200,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                WavyLinearProgressIndicator(value: .42, semanticsLabel: '同步'),
                WavyLinearProgressIndicator(),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
      expect(find.bySemanticsLabel('同步'), findsOneWidget);
      expect(tester.getSemantics(find.bySemanticsLabel('同步')).value, '42%');
      expect(
        tester.getSize(find.byType(WavyLinearProgressIndicator).first).height,
        10,
      );
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('ListGroup:首块上圆角大、末块下圆角大,中间都是小圆角', (tester) async {
    await tester.pumpWidget(
      _app(
        const SizedBox(
          width: 300,
          child: ListGroup(
            children: [
              SizedBox(height: 40),
              SizedBox(height: 40),
              SizedBox(height: 40),
            ],
          ),
        ),
      ),
    );
    final shapes = tester
        .widgetList<Material>(
          find.descendant(
            of: find.byType(ListGroup),
            matching: find.byType(Material),
          ),
        )
        .map((m) => (m.shape! as RoundedRectangleBorder).borderRadius)
        .cast<BorderRadius>()
        .toList();
    expect(shapes, hasLength(3));
    expect(shapes[0].topLeft.x, Corners.largeIncreased);
    expect(shapes[0].bottomLeft.x, Corners.extraSmall);
    expect(shapes[1].topLeft.x, Corners.extraSmall);
    expect(shapes[2].bottomLeft.x, Corners.largeIncreased);
  });
}
