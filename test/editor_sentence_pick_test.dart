// 中文整句的补全能连着点。
//
// 「女孩在凌乱的房间里」这种一句话对着好几枚 tag(messy room、1girl、messy…)。
// 原先点一枚就把整句换掉、补全条跟着收起,剩下的没法再点。现在第一下换掉整句,
// 补全条留着,接着点的一枚枚加在后面,再点一次撤掉;打字或点「完成」才收。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/features/editor/data/local_tag_db.dart';
import 'package:plana_app/features/editor/data/suggestions.dart';
import 'package:plana_app/features/editor/data/tag_completion.dart';
import 'package:plana_app/features/editor/data/tag_translation_service.dart';
import 'package:plana_app/features/editor/editor_page.dart';
import 'package:plana_app/features/editor/widgets/completion_bar.dart';

/// 什么词都回同一份:整句翻译一行 + 三枚 tag。
class _Fixed extends TagCompletion {
  _Fixed() : super(baseUrl: '', localDb: LocalTagDb());

  @override
  Stream<SuggestResult> watch(String raw, {bool online = true}) async* {
    yield SuggestResult(
      tags: [
        Suggestion(
          text: raw,
          kind: SuggestionKind.tag,
          trans: '翻译为英文',
          natural: true,
        ),
        const Suggestion(text: 'messy room', kind: SuggestionKind.tag),
        const Suggestion(text: '1girl', kind: SuggestionKind.tag),
        const Suggestion(text: 'messy', kind: SuggestionKind.tag),
      ],
    );
  }
}

void main() {
  Future<TextEditingController> pumpEditor(WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appStoresProvider.overrideWithValue(AppStores.ephemeral()),
          tagTranslationServiceProvider.overrideWith((ref) {
            final service = TagTranslationService(enabled: false, baseUrl: '');
            ref.onDispose(service.dispose);
            return service;
          }),
          tagCompletionProvider.overrideWithValue(_Fixed()),
        ],
        child: const MaterialApp(home: EditorPage(positive: true)),
      ),
    );
    await tester.pump();
    await tester.showKeyboard(find.byType(EditableText).first);
    return tester.widget<TextField>(find.byType(TextField).first).controller!;
  }

  Future<void> type(WidgetTester tester, String text) async {
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      ),
    );
    await tester.pump(const Duration(seconds: 1)); // 过补全防抖与在线那步
  }

  Finder chip(String name) => find.descendant(
    of: find.byType(CompletionBar),
    matching: find.text(name),
  );

  Future<void> tap(WidgetTester tester, Finder f) async {
    await tester.tap(f);
    await tester.pump(const Duration(milliseconds: 400));
  }

  /// 收尾:编辑器回写 → 工作区落盘还有一道防抖。
  Future<void> drain(WidgetTester tester) =>
      tester.pump(const Duration(seconds: 3));

  testWidgets('整句:点一枚换掉整句,补全条留着,接着点的加在后面,再点撤掉', (tester) async {
    final ctrl = await pumpEditor(tester);
    await type(tester, '女孩在凌乱的房间里');
    expect(chip('女孩在凌乱的房间里'), findsOneWidget, reason: '整句翻译那行');

    await tap(tester, chip('messy room'));
    expect(ctrl.text, 'messy room, ');
    expect(chip('1girl'), findsOneWidget, reason: '补全条没收');
    expect(chip('女孩在凌乱的房间里'), findsNothing, reason: '整句已经换掉了');
    expect(find.text('完成'), findsOneWidget);

    await tap(tester, chip('1girl'));
    await tap(tester, chip('messy'));
    expect(ctrl.text, 'messy room, 1girl, messy, ');

    await tap(tester, chip('1girl')); // 再点一次撤掉
    expect(ctrl.text, 'messy room, messy, ');
    await tap(tester, chip('messy'));
    expect(ctrl.text, 'messy room, ');

    await tap(tester, find.text('完成'));
    await tester.pump(const Duration(milliseconds: 500)); // 补全条收起的动画
    expect(find.byType(CompletionBar), findsNothing);
    expect(ctrl.text, 'messy room, ');
    await drain(tester);
  });

  testWidgets('连选中接着打字:收起连选,照常补全新词', (tester) async {
    final ctrl = await pumpEditor(tester);
    await type(tester, '女孩在凌乱的房间里');
    await tap(tester, chip('messy room'));
    expect(find.text('完成'), findsOneWidget);

    await type(tester, '${ctrl.text}银发');
    await tester.pump(const Duration(milliseconds: 500)); // 耳片换下去的动画
    expect(find.text('完成'), findsNothing);
    expect(chip('messy room'), findsOneWidget, reason: '新词的补全');
    await tap(tester, chip('1girl'));
    expect(ctrl.text, 'messy room, 1girl, ');
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(CompletionBar), findsNothing, reason: '短词点一枚就收');
    await drain(tester);
  });
}
