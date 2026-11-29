// 中文输入法选字上屏后要接着联想;在线语义搜索要停够久、选完字才问。
//
// iOS 拼音输入法选字是两下:先把拼音换成汉字(仍标着 composing),再单独发一下
// 只清 composing、字和光标都不动的更新。后一下曾被当成「挪光标」,把刚排上的
// 补全查询清掉 —— 打完一个词什么都不联想,得退一格才出来。
//
// 中文先在停手 0.25 秒时出本地词库的(不上网),停够设置里的时长(默认 0.6 秒)
// 且输入法选完字,才问一次在线的 —— 对方的免费额度全网共享。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/features/editor/data/local_tag_db.dart';
import 'package:plana_app/features/editor/data/suggestions.dart';
import 'package:plana_app/features/editor/data/tag_completion.dart';
import 'package:plana_app/features/editor/data/tag_translation_service.dart';
import 'package:plana_app/features/editor/editor_page.dart';
import 'package:plana_app/features/editor/editor_settings.dart';

/// 只记下问了哪些词、上没上网,每次回一条固定结果。
class _Recorder extends TagCompletion {
  _Recorder() : super(baseUrl: '', localDb: LocalTagDb());

  final asked = <(String, bool)>[];

  @override
  Stream<SuggestResult> watch(String raw, {bool online = true}) async* {
    asked.add((raw, online));
    yield const SuggestResult(
      tags: [Suggestion(text: 'zqxw_hair', kind: SuggestionKind.tag)],
    );
  }
}

void main() {
  late _Recorder engine;

  Future<void> pumpEditor(WidgetTester tester) async {
    engine = _Recorder();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appStoresProvider.overrideWithValue(AppStores.ephemeral()),
          tagTranslationServiceProvider.overrideWith((ref) {
            final service = TagTranslationService(enabled: false, baseUrl: '');
            ref.onDispose(service.dispose);
            return service;
          }),
          tagCompletionProvider.overrideWithValue(engine),
        ],
        child: const MaterialApp(home: EditorPage(positive: true)),
      ),
    );
    await tester.pump();
    await tester.showKeyboard(find.byType(EditableText).first);
  }

  Future<void> ime(WidgetTester tester, String text, {bool composing = true}) {
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
        composing: composing
            ? TextRange(start: 0, end: text.length)
            : TextRange.empty,
      ),
    );
    return tester.pump(const Duration(milliseconds: 20));
  }

  /// 收尾:编辑器回写 → 工作区落盘还有一道防抖。
  Future<void> drain(WidgetTester tester) =>
      tester.pump(const Duration(seconds: 3));

  testWidgets('选字上屏(先换汉字、再清 composing)后照样联想', (tester) async {
    await pumpEditor(tester);

    await ime(tester, 'yin fa');
    await ime(tester, '银发'); // 选字:拼音换成汉字,还标着 composing
    await ime(tester, '银发', composing: false); // 输入法收尾:只清 composing
    await tester.pump(const Duration(milliseconds: 300)); // 过补全防抖

    expect(engine.asked, [('银发', false)], reason: '先出本地的');
    expect(find.textContaining('zqxw'), findsWidgets);

    await tester.pump(const Duration(milliseconds: 400)); // 停够 0.6 秒
    expect(engine.asked, [('银发', false), ('银发', true)]);
    expect(find.textContaining('zqxw'), findsWidgets);
    await drain(tester);
  });

  testWidgets('还没选字不上网;选完字(只清 composing)再排一次,停够了才上网', (tester) async {
    await pumpEditor(tester);

    await ime(tester, '银发'); // 还标着 composing,迟迟不收
    await tester.pump(const Duration(seconds: 1));
    expect(engine.asked, [('银发', false)], reason: '组字中只查本地');
    expect(find.textContaining('zqxw'), findsWidgets);

    await ime(tester, '银发', composing: false);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('zqxw'), findsWidgets, reason: '没被收起');
    await tester.pump(const Duration(milliseconds: 400));
    expect(engine.asked.last, ('银发', true));
    await drain(tester);
  });

  testWidgets('一直在打就一次都不上网', (tester) async {
    await pumpEditor(tester);

    for (final w in ['银', '银发', '银发少', '银发少女']) {
      await ime(tester, w, composing: false);
      await tester.pump(const Duration(milliseconds: 400)); // 打字间隔 0.4 秒
    }
    expect(engine.asked.where((a) => a.$2), isEmpty);
    await tester.pump(const Duration(milliseconds: 300));
    expect(engine.asked.where((a) => a.$2), [('银发少女', true)]);
    await drain(tester);
  });

  testWidgets('停手时长可调:调到 1.5 秒,0.6 秒时还不上网', (tester) async {
    await pumpEditor(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(EditorPage)),
    );
    // 状态是同步改的;落盘那一步在假时钟里等不完,不等它
    unawaited(
      container
          .read(editorSettingsProvider.notifier)
          .patch((c) => c.copyWith(onlineTagDelay: 1.5)),
    );
    await tester.pump();

    await ime(tester, '银发', composing: false);
    await tester.pump(const Duration(milliseconds: 700));
    expect(engine.asked, [('银发', false)]);
    await tester.pump(const Duration(milliseconds: 850));
    expect(engine.asked, [('银发', false), ('银发', true)]);
    await drain(tester);
  });

  testWidgets('英文照旧一次查完', (tester) async {
    await pumpEditor(tester);
    await ime(tester, 'whi', composing: false);
    await tester.pump(const Duration(seconds: 1));
    expect(engine.asked, [('whi', true)]);
    await drain(tester);
  });
}
