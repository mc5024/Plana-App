// 编辑器「一键转换」:整串 SD → NAI(convertSdPrompt)。
//
// 编辑器里本来就是 NAI 文本,这里钉的是「只改认不错的 SD 写法」:
// Danbooru 消歧后缀 `名字 (作品)`、颜文字这类字面括号必须原样留着。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/features/editor/data/tag_translation_service.dart';
import 'package:plana_app/features/editor/editor_models.dart';
import 'package:plana_app/features/editor/editor_page.dart';
import 'package:plana_app/features/editor/editor_settings.dart';

String _conv(String s, {bool newlines = false}) =>
    convertSdPrompt(s, newlines: newlines).text;

void main() {
  group('SD 权重', () {
    test('数值权重 / 裸括号 / 1.05 / 0.95 / ≈1', () {
      expect(
        _conv('(masterpiece:1.2), (best quality), 1girl'),
        '1.2::masterpiece::, {best quality}, 1girl',
      );
      expect(
        _conv('((masterpiece)), (a:1.05), (b:0.95), (c:1.0), (d:2)'),
        '{{masterpiece}}, {a}, [b], c, 2::d::',
      );
      expect(_conv('(x:-1)'), '-1::x::');
    });

    test('多词权重组转成跨词条数值组', () {
      expect(
        _conv('(red hair, blue eyes:1.3), solo'),
        '1.3::red hair, blue eyes::, solo',
      );
    });

    test('段中的数值权重照转,段中的裸括号是消歧后缀不动', () {
      expect(_conv('1girl (smile:1.2)'), '1girl 1.2::smile::');
      final r = convertSdPrompt('hatsune miku (vocaloid), 1girl');
      expect(r.text, 'hatsune miku (vocaloid), 1girl');
      expect(r.changed, isFalse);
      expect(
        _conv('(hatsune miku (vocaloid):1.2)'),
        '1.2::hatsune miku (vocaloid)::',
      );
    });

    test('NAI 括号 / 禁用号之后也算段首', () {
      expect(_conv('{(smile)}, ~(sad)~'), '{{smile}}, ~{sad}~');
    });

    test('内容以数字结尾:收口前补空格', () {
      expect(_conv('(year 2025:1.2)'), '1.2::year 2025 ::');
    });

    test('数值不嵌套:数值组里的 SD 权重折成括号档', () {
      expect(_conv('((a:1.2), b:1.3)'), '1.3::{{{{a}}}}, b::');
      expect(_conv('1.5::a, (b:1.1), c::'), '1.5::a, {{b}}, c::');
      expect(_conv('1.5::a, (b:0.9), c::'), '1.5::a, [[b]], c::');
    });
  });

  group('转义与 SD 专有记号', () {
    test('转义括号还原,成对算一处', () {
      final r = convertSdPrompt(r'ganyu \(genshin impact\), 1girl');
      expect(r.text, 'ganyu (genshin impact), 1girl');
      expect(r.sdCount, 1);
      expect(
        _conv(r'(ganyu \(genshin impact\):1.2)'),
        '1.2::ganyu (genshin impact)::',
      );
    });

    test(r'颜文字 \(^o^)/ 的反斜杠是名字的一部分', () {
      final r = convertSdPrompt(r'\(^o^)/, 1girl');
      expect(r.text, r'\(^o^)/, 1girl');
      expect(r.changed, isFalse);
    });

    test('LoRA / LyCORIS / hypernet 内联标签删掉并收拾逗号', () {
      expect(
        _conv('<lora:foo:0.8>, 1girl, <LyCo:bar:1>, solo, <hypernet:x:1>'),
        '1girl, solo',
      );
      expect(_conv('1girl <lora:foo:0.8>, solo'), '1girl, solo');
    });

    test('BREAK 换成逗号;独占一行时保留分行', () {
      expect(_conv('a, b BREAK c, d'), 'a, b, c, d');
      expect(_conv('a, b,\nBREAK\nc'), 'a, b,\nc');
      expect(_conv('a\nBREAK\nb'), 'a\nb');
      // 词里的 BREAK 不算
      expect(convertSdPrompt('BREAKING, jailbreak').changed, isFalse);
    });

    test('颜文字 / 冒号标签不受影响', () {
      const s = ':), ;), >_<, ^_^, :3, artist:foo, 1.2::bar::, {baz}, [qux]';
      final r = convertSdPrompt(s);
      expect(r.text, s);
      expect(r.changed, isFalse);
    });
  });

  group('换行开关', () {
    test('关着:换行与转义原样', () {
      final r = convertSdPrompt('a\nb, c\\nd');
      expect(r.text, 'a\nb, c\\nd');
      expect(r.changed, isFalse);
    });

    test('开着:真换行改成逗号分隔,空行与原有逗号合并', () {
      final r = convertSdPrompt('a,\nb\n\nc\n', newlines: true);
      expect(r.text, 'a, b, c');
      expect(r.sdCount, 0);
      expect(r.newlineCount, 3);
    });

    test(r'开着:\n \r\n \t 这类转义同样处理', () {
      expect(_conv(r'a\nb\r\nc\td', newlines: true), 'a, b, c, d');
      expect(_conv('(a:1.2)\\nBREAK\\n(b)', newlines: true), '1.2::a::, {b}');
    });

    test('开着:括号内侧与数值前缀之后不留逗号', () {
      expect(_conv('1.2::\nfoo, bar\n::', newlines: true), '1.2::foo, bar::');
      expect(_conv('{\nfoo\n}', newlines: true), '{foo}');
    });
  });

  test('折叠占位符原样跳过', () {
    final ref = foldRefLiteral('A');
    final bodies = {'A': '(x:1.2)'};
    final r = convertSdPrompt(
      '$ref\n(b:1.2), c',
      newlines: true,
      foldBodies: bodies,
    );
    expect(r.text, '$ref, 1.2::b::, c');
  });

  test('幂等:转完再转没有改动', () {
    for (final s in [
      '(masterpiece:1.2), ((best quality)), 1girl',
      r'ganyu \(genshin impact\), <lora:x:1>, a BREAK b',
      '((a:1.2), b:1.3)\n\nc\\nd',
      '1.5::a, (b:1.1), c::',
      '(year 2025:1.2), (x:0.95)',
    ]) {
      for (final nl in [false, true]) {
        final once = convertSdPrompt(s, newlines: nl).text;
        final twice = convertSdPrompt(once, newlines: nl);
        expect(twice.changed, isFalse, reason: '$s → $once → ${twice.text}');
        expect(twice.text, once);
      }
    }
  });

  test('设置 JSON 往返:提示条默认开、换行默认关', () {
    const d = EditorSettings();
    expect(d.sdConvertBar, isTrue);
    expect(d.sdConvertNewlines, isFalse);
    final s = d.copyWith(sdConvertBar: false, sdConvertNewlines: true);
    expect(EditorSettings.fromJson(s.toJson()), s);
    expect(EditorSettings.fromJson(const {}).sdConvertNewlines, isFalse);
  });

  group('编辑器提示条', () {
    Future<TextField> pumpEditor(
      WidgetTester tester, {
      bool newlines = false,
    }) async {
      final container = ProviderContainer(
        overrides: [
          appStoresProvider.overrideWithValue(AppStores.ephemeral()),
          // 测试里不连后端:注音翻译通道关掉,不然 400 之后会挂一个重试计时器
          tagTranslationServiceProvider.overrideWith((ref) {
            final service = TagTranslationService(enabled: false, baseUrl: '');
            ref.onDispose(service.dispose);
            return service;
          }),
        ],
      );
      addTearDown(container.dispose);
      await container.read(editorSettingsProvider.future);
      unawaited(
        container
            .read(editorSettingsProvider.notifier)
            .patch(
              (c) => c.copyWith(
                enableCompletion: false,
                sdConvertNewlines: newlines,
              ),
            ),
      );
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: EditorPage(positive: true)),
        ),
      );
      await tester.pump();
      await tester.pump();
      return tester.widget<TextField>(find.byType(TextField).first);
    }

    void paste(TextField field, String text) =>
        field.controller!.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );

    Future<void> tearDownEditor(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 4));
    }

    testWidgets('粘进 SD 提示词出提示条,一键转换后收起', (tester) async {
      final field = await pumpEditor(tester);
      paste(field, 'hatsune miku (vocaloid), 1girl');
      await tester.pump();
      expect(find.text('一键转为 NAI'), findsNothing);

      paste(field, '(masterpiece:1.2), ((best quality)), <lora:x:0.8>, solo');
      await tester.pump();
      expect(find.text('一键转为 NAI'), findsOneWidget);

      await tester.tap(find.text('一键转为 NAI'));
      await tester.pump();
      expect(
        field.controller!.text,
        '1.2::masterpiece::, {{best quality}}, solo',
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('一键转为 NAI'), findsNothing);
      await tearDownEditor(tester);
    });

    testWidgets('换行开关:关着不提示,开着改成逗号', (tester) async {
      var field = await pumpEditor(tester);
      paste(field, '1girl\nsolo\nsmile');
      await tester.pump();
      expect(find.text('一键转为 NAI'), findsNothing);
      await tearDownEditor(tester);

      field = await pumpEditor(tester, newlines: true);
      paste(field, '1girl\nsolo\\nsmile');
      await tester.pump();
      expect(find.text('检测到 2 处换行'), findsOneWidget);
      await tester.tap(find.text('一键转为 NAI'));
      await tester.pump();
      expect(field.controller!.text, '1girl, solo, smile');
      await tearDownEditor(tester);
    });
  });
}
