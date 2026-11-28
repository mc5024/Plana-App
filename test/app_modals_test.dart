// showAppSheet / showAppDialog:全 app 的弹层与对话框入口。
// 钉住三件事:iOS 节奏(弹层进慢出快、对话框缩回原尺寸)、拖拽下滑照旧能关、
// 「减弱动态效果」时只淡不动。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/core/ui/app_modals.dart';

Widget _app(void Function(BuildContext context) open) => MaterialApp(
  theme: AppTheme.light(),
  home: Builder(
    builder: (context) => Scaffold(
      body: Center(
        child: TextButton(
          onPressed: () => open(context),
          child: const Text('open'),
        ),
      ),
    ),
  ),
);

Widget _sheetBody(BuildContext context) =>
    const SizedBox(height: 300, child: Center(child: Text('sheet')));

Widget _dialog(BuildContext context) => AlertDialog(
  content: const Text('dialog'),
  actions: [
    TextButton(
      onPressed: () => Navigator.pop(context),
      child: const Text('close'),
    ),
  ],
);

void _reduceMotion(WidgetTester tester) {
  tester.platformDispatcher.accessibilityFeaturesTestValue =
      const FakeAccessibilityFeatures(reduceMotion: true);
  addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
}

double _opacityAbove(WidgetTester tester, Finder target) => tester
    .widgetList<FadeTransition>(
      find.ancestor(of: target, matching: find.byType(FadeTransition)),
    )
    .fold(1.0, (v, f) => v * f.opacity.value);

void main() {
  group('showAppSheet', () {
    testWidgets('进场按 Motion.sheet、收起更快;路由仍是 ModalBottomSheetRoute', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app((c) => showAppSheet<void>(context: c, builder: _sheetBody)),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      final route =
          ModalRoute.of(tester.element(find.text('sheet')))!
              as ModalBottomSheetRoute<void>;
      expect(route, isA<AppSheetRoute<void>>());
      expect(route.transitionDuration, Motion.sheet.duration);
      expect(route.reverseTransitionDuration, Motion.sheet.reverseDuration);
      expect(
        route.reverseTransitionDuration,
        lessThan(route.transitionDuration),
      );
      await tester.pumpAndSettle();
      expect(find.text('sheet'), findsOneWidget);
    });

    testWidgets('拖着往下甩照旧能关', (tester) async {
      await tester.pumpWidget(
        _app((c) => showAppSheet<void>(context: c, builder: _sheetBody)),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.fling(find.text('sheet'), const Offset(0, 400), 2000);
      await tester.pumpAndSettle();
      expect(find.text('sheet'), findsNothing);
    });

    testWidgets('减弱动态效果:不滑,原地淡入', (tester) async {
      _reduceMotion(tester);
      await tester.pumpWidget(
        _app((c) => showAppSheet<void>(context: c, builder: _sheetBody)),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final settled = tester.getTopLeft(find.text('sheet')).dy;
      Navigator.of(tester.element(find.text('sheet'))).pop();
      await tester.pumpAndSettle();

      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(tester.getTopLeft(find.text('sheet')).dy, settled);
      expect(_opacityAbove(tester, find.text('sheet')), inExclusiveRange(0, 1));
      await tester.pumpAndSettle();
      expect(_opacityAbove(tester, find.text('sheet')), 1);
    });
  });

  group('showAppDialog', () {
    double scaleOf(WidgetTester tester) => tester
        .widgetList<ScaleTransition>(
          find.ancestor(
            of: find.text('dialog'),
            matching: find.byType(ScaleTransition),
          ),
        )
        .fold(1.0, (v, s) => v * s.scale.value);

    testWidgets('进场从略大缩回原尺寸;离场只淡出、不再放大', (tester) async {
      await tester.pumpWidget(
        _app((c) => showAppDialog<void>(context: c, builder: _dialog)),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(scaleOf(tester), greaterThan(1));
      await tester.pumpAndSettle();
      expect(scaleOf(tester), 1);

      await tester.tap(find.text('close'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(scaleOf(tester), 1);
      expect(_opacityAbove(tester, find.text('dialog')), lessThan(1));
      await tester.pumpAndSettle();
      expect(find.text('dialog'), findsNothing);
    });

    testWidgets('减弱动态效果:不缩放,只淡入', (tester) async {
      _reduceMotion(tester);
      await tester.pumpWidget(
        _app((c) => showAppDialog<void>(context: c, builder: _dialog)),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(scaleOf(tester), 1);
      expect(
        _opacityAbove(tester, find.text('dialog')),
        inExclusiveRange(0, 1),
      );
      await tester.pumpAndSettle();
      expect(find.text('dialog'), findsOneWidget);
    });
  });
}
