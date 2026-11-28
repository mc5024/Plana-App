// 动效令牌与「减弱动态效果」:弹簧曲线的形状、总开关的来源、iOS 转场的两种模式。
// 曲线是给隐式动画用的,终点必须正好是 1、中途不能倒退,否则动画收尾会跳一下。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/theme/app_theme.dart';

void main() {
  group('SpringCurve', () {
    test('smooth:端点准确、全程不倒退、起步不突兀、前半段走掉大部分', () {
      const c = SpringCurve.smooth;
      expect(c.transform(0), 0);
      expect(c.transform(1), 1);
      var last = 0.0;
      for (var i = 1; i <= 1000; i++) {
        final v = c.transform(i / 1000);
        expect(v, greaterThanOrEqualTo(last - 1e-12), reason: 't=${i / 1000}');
        expect(v, lessThanOrEqualTo(1 + 1e-9));
        last = v;
      }
      // 起步速度为 0:第一个 1% 时间里只走一点点
      expect(c.transform(.01), lessThan(.01));
      expect(c.transform(.5), greaterThan(.85));
    });

    test('snappy:有一丝过冲但不到 1%,终点归 1', () {
      const c = SpringCurve.snappy;
      var peak = 0.0;
      for (var i = 1; i < 1000; i++) {
        final v = c.transform(i / 1000);
        if (v > peak) peak = v;
      }
      expect(peak, greaterThan(1));
      expect(peak, lessThan(1.01));
      expect(c.transform(1), 1);
    });

    test('bouncy:庆祝用的那条,一次看得见但不夸张的回弹', () {
      const c = SpringCurve.bouncy;
      var peak = 0.0;
      for (var i = 1; i < 1000; i++) {
        final v = c.transform(i / 1000);
        if (v > peak) peak = v;
      }
      expect(peak, greaterThan(1.02));
      expect(peak, lessThan(1.08));
    });
  });

  group('Motion.reduced', () {
    Future<bool> probe(WidgetTester tester, MediaQueryData data) async {
      late bool reduced;
      await tester.pumpWidget(
        MediaQuery(
          data: data,
          child: Builder(
            builder: (context) {
              reduced = Motion.reduced(context);
              return const SizedBox();
            },
          ),
        ),
      );
      return reduced;
    }

    testWidgets('iOS 减弱动态效果、安卓移除动画都算;默认不算', (tester) async {
      expect(await probe(tester, const MediaQueryData()), isFalse);
      expect(
        await probe(tester, const MediaQueryData(reduceMotion: true)),
        isTrue,
      );
      expect(
        await probe(tester, const MediaQueryData(disableAnimations: true)),
        isTrue,
      );
    });

    testWidgets('没有 MediaQuery 的地方按不减弱算,不抛', (tester) async {
      late bool reduced;
      await tester.pumpWidget(
        Builder(
          builder: (context) {
            reduced = Motion.reduced(context);
            return const SizedBox();
          },
        ),
      );
      expect(reduced, isFalse);
    });
  });

  group('MotionLoop', () {
    testWidgets('平时循环;减弱动态效果时停在静止值,设置改回来接着转', (tester) async {
      final c = AnimationController(
        vsync: const TestVSync(),
        duration: const Duration(milliseconds: 900),
      );
      addTearDown(c.dispose);
      Future<void> sync({required bool reduced}) => tester.pumpWidget(
        MediaQuery(
          data: MediaQueryData(reduceMotion: reduced),
          child: Builder(
            builder: (context) {
              c.loopUnlessReduced(context, reverse: true, rest: .5);
              return const SizedBox();
            },
          ),
        ),
      );
      await sync(reduced: false);
      expect(c.isAnimating, isTrue);
      await sync(reduced: true);
      expect(c.isAnimating, isFalse);
      expect(c.value, .5);
      await sync(reduced: false);
      expect(c.isAnimating, isTrue);
      c.stop();
    });
  });

  group('iOS 二级页转场', () {
    Future<void> pushHalfway(WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light().copyWith(platform: TargetPlatform.iOS),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(body: Text('second')),
                  ),
                ),
                child: const Text('go'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
    }

    double opacityOf(WidgetTester tester) {
      final fades = tester.widgetList<FadeTransition>(
        find.ancestor(
          of: find.text('second'),
          matching: find.byType(FadeTransition),
        ),
      );
      return fades.fold(1.0, (v, f) => v * f.opacity.value);
    }

    double leftOf(WidgetTester tester) =>
        tester.getTopLeft(find.text('second')).dx;

    testWidgets('平时:从右侧滑入,不淡', (tester) async {
      await pushHalfway(tester);
      expect(leftOf(tester), greaterThan(20));
      expect(opacityOf(tester), 1);
      await tester.pumpAndSettle();
      expect(leftOf(tester), 0);
    });

    testWidgets('减弱动态效果:原地淡入,不滑', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(reduceMotion: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await pushHalfway(tester);
      expect(leftOf(tester), 0);
      expect(opacityOf(tester), inExclusiveRange(0, 1));
      await tester.pumpAndSettle();
      expect(opacityOf(tester), 1);
    });
  });
}
