import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/features/editor/editor_models.dart';
import 'package:plana_app/features/editor/editor_state.dart';
import 'package:plana_app/features/generate/generate_state.dart';

void main() {
  group('历史折叠草稿兼容剥离', () {
    test('parseFolds 与 stripFolds 剥离新旧折叠记号,保留内容与权重', () {
      expect(outputOf('a, <#画风: b, c#>, d'), 'a, b, c, d');
      expect(outputOf('a, <#画风: b, c>, d'), 'a, b, c, d');
      expect(outputOf('<#画风: {b}, 1.2::c::#>'), '{b}, 1.2::c::');
      expect(stripFolds('a, <#画风: b, c#>, d'), 'a, b, c, d');
    });

    test('含嵌套尖括号与颜文字的历史折叠正确闭合', () {
      const legacy =
          '<#画师: <artist>\n0.5::artist:a::, artist:b\n</artist>>, solo';
      expect(parseFolds(legacy).single.name, '画师');
      expect(outputOf(legacy), '<artist>\n0.5::artist:a::, artist:b\n</artist>, solo');

      const modern = '<#串: <artist>\na, b\n</artist>#>, solo';
      expect(parseFolds(modern).single.name, '串');
      expect(outputOf(modern), '<artist>\na, b\n</artist>, solo');

      expect(outputOf('<#表情: >_<, <3, smile>'), '>_<, <3, smile');
    });

    test('成员全禁用时整段移除,不留空逗号', () {
      expect(outputOf('a, <#n: ~b~>, c'), 'a, c');
      expect(outputOf('<#n: ~b~>'), '');
      expect(outputOf('a, <#n: ~b~, c>, d'), 'a, c, d');
    });

    test('未闭合的历史折叠容忍到文末', () {
      expect(outputOf('a, <#n: b'), 'a, b');
    });

    test('对抗输入:真实提示词一个字都不能被改写', () {
      const untouched = [
        '1girl, >_<, smile',
        '1girl, <o>_<o>, smile',
        '1girl, :<, smile',
        '1girl, >:(, angry',
        '1girl, <3, heart',
        '1girl, <lora:anime_style:0.8>, smile',
        '1girl, <hypernet:foo:1>, smile',
        '<lora:a:1>',
        '1girl, <备注: 这是说明>, smile',
        '1girl, <#note:tight>, smile',
        '1girl, a>, b',
        '1girl, <, >',
      ];
      for (final t in untouched) {
        expect(outputOf(t), t, reason: '被改写了:$t');
        expect(parseFolds(t), isEmpty, reason: '被误判为折叠:$t');
      }
    });

    test('EditorNotifier.load 载入历史折叠草稿时自动摊平并落盘无折叠文本', () {
      final stores = AppStores.ephemeral();
      final c = ProviderContainer(
        overrides: [appStoresProvider.overrideWithValue(stores)],
      );
      addTearDown(c.dispose);
      c.read(generateProvider.notifier).setPrompts(positive: '1girl, a, b');

      final editor = c.read(editorProvider.notifier);
      editor.load(
        positive: '1girl, <#画风: a, ~x~, b#>',
        negative: '<#负面: lowres, blurry>',
        startPositive: true,
      );
      expect(c.read(editorProvider).positiveText, '1girl, a, ~x~, b');
      expect(c.read(editorProvider).negativeText, 'lowres, blurry');

      editor.flushWriteBack();
      final gen = c.read(generateProvider);
      expect(gen.prompt, '1girl, a, b');
      expect(gen.promptRaw, '1girl, a, ~x~, b');
      expect(gen.negativePrompt, 'lowres, blurry');
      expect(gen.negativePromptRaw, isEmpty);
    });
  });

  group('顶层单元批量操作', () {
    test('moveUnits 多选移动保持相对顺序与分隔', () {
      const t = 'a, b, c, d';
      expect(moveUnits(t, [0, 2], 4), 'b, d, a, c');
      expect(moveUnits(t, [0, 2], 0), 'a, c, b, d');
      expect(moveUnits(t, [0, 9], 4), 'b, c, d, a');
    });

    test('setUnitsDisabled 与 deleteUnits 倒序逐项生效', () {
      const t = 'a, b, c';
      final off = setUnitsDisabled(t, [0, 2], true);
      expect(off, '~a~, b, ~c~');
      expect(setUnitsDisabled(off, [0, 2], false), t);
      expect(deleteUnits(t, [0, 2]).$1, 'b');
    });

    test('batchWrapUnits / batchSetMultUnits / batchClearWeightUnits 按连续段处理', () {
      const t = 'a, b, c, d';
      expect(batchWrapUnits(t, [0, 1], up: true), '{a, b}, c, d');
      expect(batchWrapUnits(t, [0, 2], up: true), '{a}, b, {c}, d');
      expect(batchSetMultUnits(t, [0, 2], 1.2), '1.2::a::, b, 1.2::c::, d');
      expect(batchClearWeightUnits('{a, b}, 1.3::c::, d', [0, 1, 2]), t);
    });
  });
}
