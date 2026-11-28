// PressScale:按下微缩、松手弹回。它只听原始指针,钉住的是「不抢手势」——
// 点按照常触发、滚动照常滚、长按照常认 —— 以及滚动时卡片不跟着闪。
import 'package:flutter/gestures.dart' show kPressTimeout, kTouchSlop;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/ui/press_scale.dart';

double _scale(WidgetTester tester) => tester
    .widget<ScaleTransition>(
      find.descendant(
        of: find.byType(PressScale),
        matching: find.byType(ScaleTransition),
      ),
    )
    .scale
    .value;

Widget _card({VoidCallback? onTap, VoidCallback? onLongPress}) => MaterialApp(
  home: Scaffold(
    body: Center(
      child: PressScale(
        child: GestureDetector(
          onTap: onTap,
          onLongPress: onLongPress,
          child: const ColoredBox(
            color: Colors.blue,
            child: SizedBox(width: 120, height: 120),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('按住:过了按压延迟才缩,松手弹回原尺寸', (tester) async {
    await tester.pumpWidget(_card(onTap: () {}));
    expect(_scale(tester), 1);
    final g = await tester.startGesture(
      tester.getCenter(find.byType(PressScale)),
    );
    await tester.pump(kPressTimeout ~/ 2);
    expect(_scale(tester), 1, reason: '延迟内不缩,滚动列表里一划而过的不闪');
    await tester.pump(kPressTimeout);
    await tester.pumpAndSettle();
    expect(_scale(tester), closeTo(.97, 1e-3));
    await g.up();
    await tester.pumpAndSettle();
    expect(_scale(tester), 1);
  });

  testWidgets('快速轻点:补一下缩—弹,点按照常触发', (tester) async {
    var taps = 0;
    await tester.pumpWidget(_card(onTap: () => taps++));
    await tester.tap(find.byType(PressScale));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(_scale(tester), lessThan(1));
    await tester.pumpAndSettle();
    expect(_scale(tester), 1);
    expect(taps, 1);
  });

  testWidgets('长按照常认,松手后弹回', (tester) async {
    var long = 0;
    await tester.pumpWidget(_card(onLongPress: () => long++));
    await tester.longPress(find.byType(PressScale));
    await tester.pumpAndSettle();
    expect(long, 1);
    expect(_scale(tester), 1);
  });

  testWidgets('手指挪出触摸容差(开始滚动 / 拖动)立刻弹回', (tester) async {
    await tester.pumpWidget(_card(onTap: () {}));
    final g = await tester.startGesture(
      tester.getCenter(find.byType(PressScale)),
    );
    await tester.pump(kPressTimeout * 2);
    await tester.pumpAndSettle();
    expect(_scale(tester), lessThan(1));
    await g.moveBy(const Offset(0, kTouchSlop + 2));
    await tester.pumpAndSettle();
    expect(_scale(tester), 1, reason: '手指还按着,但已经是滚动了');
    await g.up();
    await tester.pumpAndSettle();
  });

  testWidgets('列表里照常能滚,滚过去的卡不缩', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ListView(
          children: [
            for (var i = 0; i < 20; i++)
              PressScale(
                key: ValueKey(i),
                child: SizedBox(height: 100, child: Text('$i')),
              ),
          ],
        ),
      ),
    );
    await tester.fling(find.text('0'), const Offset(0, -500), 1500);
    await tester.pump(const Duration(milliseconds: 50));
    for (final s in tester.widgetList<ScaleTransition>(
      find.byType(ScaleTransition),
    )) {
      expect(s.scale.value, 1);
    }
    await tester.pumpAndSettle();
    expect(find.text('0'), findsNothing);
  });

  testWidgets('减弱动态效果:不缩', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    var taps = 0;
    await tester.pumpWidget(_card(onTap: () => taps++));
    final g = await tester.startGesture(
      tester.getCenter(find.byType(PressScale)),
    );
    await tester.pump(kPressTimeout * 3);
    expect(_scale(tester), 1);
    await g.up();
    await tester.pumpAndSettle();
    expect(taps, 1);
  });
}
