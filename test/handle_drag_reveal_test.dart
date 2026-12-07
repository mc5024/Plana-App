// 编辑页正文拖选区手柄时的贴边滚动。
//
// 安卓上拖**起点**手柄往上划选,框架每挪一下滚两次、方向相反(当场露起点往上,
// 帧尾露末尾往下),正文来回抽。这里用真的 TextField 和手柄走一遍,
// 逐帧看滚动位置:往上拖只许往上走。
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/core/theme/editor_theme.dart';
import 'package:plana_app/features/editor/data/tag_translation_service.dart';
import 'package:plana_app/features/editor/editor_page.dart';
import 'package:plana_app/features/editor/widgets/annotated_field.dart';
import 'package:plana_app/features/editor/widgets/editor_bottom_bar.dart';
import 'package:plana_app/features/editor/widgets/rich_tag_controller.dart';
import 'package:plana_app/features/editor/widgets/tag_panel.dart';
import 'package:plana_app/features/generate/generate_state.dart';

Future<({RichTagController ctrl, ScrollController scroll})> _pump(
  WidgetTester tester,
) async {
  final ctrl = RichTagController(
    text: List.generate(120, (i) => 'tag$i').join(', '),
  )..showTrans = false;
  final focus = FocusNode();
  final scroll = ScrollController();
  addTearDown(() {
    ctrl.dispose();
    focus.dispose();
    scroll.dispose();
  });
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Theme(
          data: editorTheme(context),
          child: Scaffold(
            body: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                height: 320,
                child: AnnotatedField(
                  controller: ctrl,
                  focusNode: focus,
                  hint: '',
                  showTrans: false,
                  showWeightWash: false,
                  scrollController: scroll,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  return (ctrl: ctrl, scroll: scroll);
}

void main() {
  testWidgets(
    '往上拖起点手柄:正文一路往上滚,不往回弹',
    (tester) async {
      final (:ctrl, :scroll) = await _pump(tester);
      final field = tester.getRect(find.byType(AnnotatedField));
      scroll.jumpTo(scroll.position.maxScrollExtent / 2);
      await tester.pumpAndSettle();

      // 长按视口靠下的一个词,选中它、出手柄
      await tester.longPressAt(Offset(field.left + 60, field.bottom - 60));
      await tester.pumpAndSettle();
      expect(ctrl.selection.isCollapsed, isFalse);

      // 起点手柄的触摸盒中心:锚点 = Material 左手柄 (22, 0) + 居中进 48 见方的内边距 (13, 13)
      final editable = tester.renderObject<RenderEditable>(
        find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Editable'),
      );
      final start = editable.localToGlobal(
        editable.getEndpointsForSelection(ctrl.selection).first.point,
      );
      final gesture = await tester.startGesture(start + const Offset(-11, 11));

      final offsets = <double>[scroll.offset];
      // 先一路拖到视口顶上,再在顶边一点点往上蹭,让框架持续贴边滚
      var y = start.dy + 11;
      while (y > field.top + 4) {
        await gesture.moveBy(const Offset(0, -12));
        y -= 12;
        await tester.pump(const Duration(milliseconds: 16));
        offsets.add(scroll.offset);
      }
      for (var i = 0; i < 40; i++) {
        await gesture.moveBy(const Offset(0, -2));
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump(const Duration(milliseconds: 120)); // 等帧尾那次动画跑完
        offsets.add(scroll.offset);
      }
      await gesture.up();
      await tester.pumpAndSettle();
      offsets.add(scroll.offset);

      expect(offsets.last, lessThan(offsets.first), reason: '应当贴边往上滚过');
      for (var i = 1; i < offsets.length; i++) {
        expect(
          offsets[i],
          lessThanOrEqualTo(offsets[i - 1] + 0.5),
          reason: '第 $i 帧往回滚了:$offsets',
        );
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('往下拖终点手柄:照旧一路往下滚', (tester) async {
    final (:ctrl, :scroll) = await _pump(tester);
    final field = tester.getRect(find.byType(AnnotatedField));
    scroll.jumpTo(scroll.position.maxScrollExtent / 2);
    await tester.pumpAndSettle();

    await tester.longPressAt(Offset(field.left + 60, field.top + 40));
    await tester.pumpAndSettle();
    expect(ctrl.selection.isCollapsed, isFalse);

    // 终点手柄:Material 右手柄锚点 (0, 0) + 内边距 (13, 13)
    final editable = tester.renderObject<RenderEditable>(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Editable'),
    );
    final end = editable.localToGlobal(
      editable.getEndpointsForSelection(ctrl.selection).last.point,
    );
    final gesture = await tester.startGesture(end + const Offset(11, 11));

    final offsets = <double>[scroll.offset];
    var y = end.dy + 11;
    while (y < field.bottom - 4) {
      await gesture.moveBy(const Offset(0, 12));
      y += 12;
      await tester.pump(const Duration(milliseconds: 16));
      offsets.add(scroll.offset);
    }
    for (var i = 0; i < 40; i++) {
      await gesture.moveBy(const Offset(0, 2));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 120));
      offsets.add(scroll.offset);
    }
    await gesture.up();
    await tester.pumpAndSettle();
    offsets.add(scroll.offset);

    expect(offsets.last, greaterThan(offsets.first), reason: '应当贴边往下滚过');
    for (var i = 1; i < offsets.length; i++) {
      expect(
        offsets[i],
        greaterThanOrEqualTo(offsets[i - 1] - 0.5),
        reason: '第 $i 帧往回滚了:$offsets',
      );
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('底部面板展开时拖终点手柄:腾出区域立刻归还正文,松手后终点不被新面板遮住', (tester) async {
    tester.view.physicalSize = const Size(400, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final trans = TagTranslationService(enabled: false, baseUrl: '');
    addTearDown(trans.dispose);
    final container = ProviderContainer(
      overrides: [
        appStoresProvider.overrideWithValue(AppStores.ephemeral()),
        tagTranslationServiceProvider.overrideWithValue(trans),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(generateProvider.notifier)
        .replacePrompts(
          positive: List.generate(140, (i) => 'tag_$i').join(', '),
        );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const EditorPage(positive: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final fieldFinder = find.byType(AnnotatedField);
    final barFinder = find.byType(EditorBottomBar);
    final scroll = tester
        .state<ScrollableState>(
          find
              .descendant(of: fieldFinder, matching: find.byType(Scrollable))
              .first,
        )
        .position;

    // 长按视口上方一词:选词并弹出词条栏
    final beforeField = tester.getRect(fieldFinder);
    await tester.longPressAt(Offset(beforeField.left + 60, beforeField.top + 80));
    await tester.pumpAndSettle();
    expect(find.byType(TagPanel), findsOneWidget);

    final fieldWithPanel = tester.getRect(fieldFinder);
    final barRect = tester.getRect(barFinder);
    final panelH = barRect.top - fieldWithPanel.bottom;
    expect(panelH, greaterThan(80), reason: '面板展开时应占用正文下方空间');

    final editable = tester.renderObject<RenderEditable>(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Editable'),
    );
    final ctrl = tester.widget<EditableText>(find.byType(EditableText)).controller;
    expect(ctrl.selection.isCollapsed, isFalse);

    final endPt = editable.localToGlobal(
      editable.getEndpointsForSelection(ctrl.selection).last.point,
    );
    final startOffset = scroll.pixels;
    final gesture = await tester.startGesture(endPt + const Offset(11, 11));

    // 先越过 panSlop(36) 进入拖动
    await gesture.moveBy(const Offset(0, 22));
    await gesture.moveBy(const Offset(0, 22));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    final fieldDuringDrag = tester.getRect(fieldFinder);
    expect(
      fieldDuringDrag.bottom,
      closeTo(barRect.top, 1.0),
      reason: '拖动期间面板收起腾出的区域应归还正文直抵底栏上沿',
    );
    expect(
      scroll.pixels,
      closeTo(startOffset, 0.5),
      reason: '起拖扩展视口时不改变滚动位置',
    );

    // 拖入原先被面板占据的区域(在 fieldWithPanel.bottom 之下、barRect.top 之上)
    final targetY = fieldWithPanel.bottom + panelH * 0.65;
    var curY = endPt.dy + 11 + 44;
    while (curY < targetY) {
      await gesture.moveBy(const Offset(0, 14));
      curY += 14;
      await tester.pump(const Duration(milliseconds: 16));
    }
    final selInReleasedZone = ctrl.selection;
    final endAfterDrag = editable.localToGlobal(
      editable.getEndpointsForSelection(selInReleasedZone).last.point,
    );
    expect(
      endAfterDrag.dy,
      greaterThan(fieldWithPanel.bottom),
      reason: '应能直接在腾出的底部区域内扩选正文',
    );

    // 松手:批量面板弹出,选区终点应被拉回面板上方可见区
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.byType(BatchPanel), findsOneWidget);

    final fieldAfterDrop = tester.getRect(fieldFinder);
    final endAfterDrop = editable.localToGlobal(
      editable.getEndpointsForSelection(ctrl.selection).last.point,
    );
    expect(
      endAfterDrop.dy,
      lessThanOrEqualTo(fieldAfterDrop.bottom + 1.0),
      reason: '松手后面板弹回时选区终点应留在可见区内',
    );
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('滚到底部且面板展开时拖起点手柄往上扩选:正文不平移、不回弹,松手留在起点', (tester) async {
    tester.view.physicalSize = const Size(400, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final trans = TagTranslationService(enabled: false, baseUrl: '');
    addTearDown(trans.dispose);
    final container = ProviderContainer(
      overrides: [
        appStoresProvider.overrideWithValue(AppStores.ephemeral()),
        tagTranslationServiceProvider.overrideWithValue(trans),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(generateProvider.notifier)
        .replacePrompts(
          positive: List.generate(160, (i) => 'tag_$i').join(', '),
        );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const EditorPage(positive: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final fieldFinder = find.byType(AnnotatedField);
    final barFinder = find.byType(EditorBottomBar);
    final scroll = tester
        .state<ScrollableState>(
          find
              .descendant(of: fieldFinder, matching: find.byType(Scrollable))
              .first,
        )
        .position;

    // 滚到最底后长按底部一词弹出词条栏,再确保贴最底
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();
    final f0 = tester.getRect(fieldFinder);
    await tester.longPressAt(Offset(f0.left + 60, f0.bottom - 40));
    await tester.pumpAndSettle();
    expect(find.byType(TagPanel), findsOneWidget);
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();

    final barRect = tester.getRect(barFinder);
    final editable = tester.renderObject<RenderEditable>(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Editable'),
    );
    final ctrl = tester.widget<EditableText>(find.byType(EditableText)).controller;
    final startPt = editable.localToGlobal(
      editable.getEndpointsForSelection(ctrl.selection).first.point,
    );
    final initialPixels = scroll.pixels;
    expect(initialPixels, greaterThan(100));

    final gesture = await tester.startGesture(startPt + const Offset(-11, 11));
    // 越过 panSlop(36):触发面板退场和视口扩大
    await gesture.moveBy(const Offset(0, -22));
    await gesture.moveBy(const Offset(0, -22));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(
      tester.getRect(fieldFinder).bottom,
      closeTo(barRect.top, 1.0),
      reason: '拖动期间视口应扩展到底栏上沿',
    );
    expect(
      scroll.pixels,
      closeTo(initialPixels, 1.0),
      reason: '滚到底部起拖扩大视口时,滚动位置不应被夹回',
    );

    final offsets = <double>[scroll.pixels];
    var curY = startPt.dy + 11 - 44;
    final topEdge = tester.getRect(fieldFinder).top;
    while (curY > topEdge + 4) {
      await gesture.moveBy(const Offset(0, -14));
      curY -= 14;
      await tester.pump(const Duration(milliseconds: 16));
      offsets.add(scroll.pixels);
    }
    for (var i = 0; i < 30; i++) {
      await gesture.moveBy(const Offset(0, -2));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 120));
      offsets.add(scroll.pixels);
    }
    final pixelsBeforeUp = scroll.pixels;
    await gesture.up();
    await tester.pumpAndSettle();

    expect(offsets.last, lessThan(initialPixels - 50), reason: '应当贴边一路往上滚过');
    for (var i = 1; i < offsets.length; i++) {
      expect(
        offsets[i],
        lessThanOrEqualTo(offsets[i - 1] + 0.5),
        reason: '第 $i 帧往回滚了:$offsets',
      );
    }
    expect(
      scroll.pixels,
      lessThanOrEqualTo(pixelsBeforeUp + 20),
      reason: '松手后面板弹回不应把视野拽回底部终点',
    );
    await tester.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
