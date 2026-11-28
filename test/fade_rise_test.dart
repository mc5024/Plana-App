// FadeRise:浮动胶囊 / dock 冒出来的「淡入 + 轻轻浮上来」。
// 减弱动态效果时只淡不移;两种模式结构一样,切设置时子树不重建。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/core/ui/fade_rise.dart';

Widget _host(bool show) => MaterialApp(
  home: Scaffold(
    body: Center(
      child: AnimatedSwitcher(
        duration: Motion.fast,
        switchInCurve: Motion.emphasized,
        switchOutCurve: Motion.standard,
        transitionBuilder: FadeRise.transition(dy: .5),
        child: show
            ? const SizedBox(
                key: ValueKey('pill'),
                width: 100,
                height: 40,
                child: Text('pill'),
              )
            : const SizedBox.shrink(key: ValueKey('none')),
      ),
    ),
  ),
);

void main() {
  testWidgets('平时:从下面浮上来并淡入', (tester) async {
    await tester.pumpWidget(_host(false));
    await tester.pumpWidget(_host(true));
    await tester.pump(const Duration(milliseconds: 40));
    final mid = tester.getTopLeft(find.text('pill')).dy;
    await tester.pumpAndSettle();
    expect(mid, greaterThan(tester.getTopLeft(find.text('pill')).dy));
  });

  testWidgets('减弱动态效果:原地淡入,不移', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(_host(false));
    await tester.pumpWidget(_host(true));
    await tester.pump(const Duration(milliseconds: 40));
    final mid = tester.getTopLeft(find.text('pill')).dy;
    final fade = tester.widget<FadeTransition>(
      find
          .ancestor(
            of: find.text('pill'),
            matching: find.byType(FadeTransition),
          )
          .first,
    );
    expect(fade.opacity.value, inExclusiveRange(0, 1));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('pill')).dy, mid);
  });
}
