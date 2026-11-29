// 灵感库「读图填词」:导进来的图里只读它自己带着的提示词(元数据 / 图库快照),
// 不反推。整段剥掉自动拼的预设,分区和角色各成一个候选,按条目类别挑默认项;
// 卡片上点词划掉、填入 / 替换 / 追加 / 撤销都落到输入框里。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/util/prompt_convert.dart';
import 'package:plana_app/features/editor/data/tag_translation_service.dart';
import 'package:plana_app/features/generate/models.dart';
import 'package:plana_app/features/generate/prompt_presets.dart';
import 'package:plana_app/features/generate/prompt_sections.dart';
import 'package:plana_app/features/generate/section_layout.dart';
import 'package:plana_app/features/import/image_metadata.dart';
import 'package:plana_app/features/inspiration/image_prompt.dart';
import 'package:plana_app/features/inspiration/tag_models.dart';
import 'package:plana_app/features/inspiration/widgets/image_prompt_card.dart';
import 'package:plana_app/l10n/l10n.dart';

PromptPreset _preset(String id) =>
    kDefaultPromptPresets.firstWhere((p) => p.id == id);

ImageMetadata _meta({
  required String prompt,
  String negative = '',
  ImageSourceType type = ImageSourceType.novelai,
  PromptSyntax syntax = PromptSyntax.nai,
  List<CharacterMeta> characters = const [],
  String? sections,
}) => ImageMetadata(
  source: 'NovelAI Diffusion V4.5 1229B44F',
  sourceType: type,
  promptSyntax: syntax,
  prompt: prompt,
  negativePrompt: negative,
  width: 832,
  height: 1216,
  seed: '1',
  characters: characters,
  sectionLayout: sections,
);

void main() {
  group('元数据 → 候选', () {
    test('NovelAI:剥掉拼进去的质量词 / 负面档,角色各成一个候选', () {
      final baked = applyPromptPreset(
        _preset('v5-standard'),
        '2girls, park',
        'bad hands',
      );
      final m = _meta(
        prompt: baked.positive,
        negative: baked.negative,
        characters: const [
          CharacterMeta(prompt: 'hatsune miku, twintails', uc: 'short hair'),
          CharacterMeta(prompt: '  '),
          CharacterMeta(prompt: 'kagamine rin'),
        ],
      );
      final p = imagePromptFromMetadata(
        m,
        cat: TagCategory.scene,
        presets: kDefaultPromptPresets,
      )!;
      expect(p.origin, ImagePromptOrigin.novelai);
      expect(p.preset?.id, 'v5-standard');
      expect(p.converted, isFalse);
      expect(
        [for (final x in p.picks) x.kind],
        [
          PromptPickKind.main,
          PromptPickKind.character,
          PromptPickKind.character,
        ],
      );
      expect(p.picks[0].positive, '2girls, park');
      expect(p.picks[0].negative, 'bad hands');
      // 空的那个角色跳过,序号仍按图里的位置数
      expect(p.picks[1].positive, 'hatsune miku, twintails');
      expect(p.picks[1].negative, 'short hair');
      expect(p.picks[1].number, 1);
      expect(p.picks[2].number, 3);
      // 场景类拿整段
      expect(p.preferred, 0);
    });

    test('认不出预设就原样给,不瞎剥', () {
      final p = imagePromptFromMetadata(
        _meta(prompt: '1girl, best quality', negative: 'lowres'),
        cat: TagCategory.other,
        presets: kDefaultPromptPresets,
      )!;
      expect(p.preset, isNull);
      expect(p.picks.single.positive, '1girl, best quality');
      expect(p.picks.single.negative, 'lowres');
    });

    test('按类别挑默认:角色类先拿角色,画风类先拿画风那一格', () {
      final snap = composeSections(
        GenerateState.initial().copyWith(
          prompt: '1girl, smile',
          negativePrompt: 'lowres',
          sections: const [
            PromptSection(
              id: 'a',
              name: '画风',
              positive: 'artist:wlop, ciloranko',
              artist: true,
            ),
            PromptSection.main(),
            PromptSection(id: 'b', name: '场景', positive: 'night'),
          ],
        ),
      );
      final m = _meta(
        prompt: snap.prompt,
        negative: snap.negativePrompt,
        sections: encodeSectionLayout(snap.composedSections),
        characters: const [CharacterMeta(prompt: 'amiya (arknights)')],
      );

      final artist = imagePromptFromMetadata(m, cat: TagCategory.artist)!;
      expect(
        [for (final x in artist.picks) x.kind],
        [
          PromptPickKind.main,
          PromptPickKind.section,
          PromptPickKind.section,
          PromptPickKind.section,
          PromptPickKind.character,
        ],
      );
      final style = artist.picks[artist.preferred];
      expect(style.kind, PromptPickKind.section);
      expect(style.artist, isTrue);
      expect(style.name, '画风');
      expect(style.positive, 'artist:wlop, ciloranko');

      final character = imagePromptFromMetadata(m, cat: TagCategory.character)!;
      expect(
        character.picks[character.preferred].positive,
        'amiya (arknights)',
      );

      final scene = imagePromptFromMetadata(m, cat: TagCategory.scene)!;
      expect(scene.picks[scene.preferred].kind, PromptPickKind.main);
    });

    test('分区拼回去和整段对不上(中间被改过)就只给整段', () {
      final rows = [
        const PromptSection(id: 'a', name: '画风', positive: 'artist:x'),
        const PromptSection(id: kMainSectionId, name: '主体', positive: '1girl'),
      ];
      final p = imagePromptFromMetadata(
        _meta(
          prompt: 'nsfw, artist:x, 1girl',
          sections: encodeSectionLayout(rows),
        ),
        cat: TagCategory.artist,
      )!;
      expect(p.picks.single.kind, PromptPickKind.main);
    });

    test('SD / ComfyUI:权重写法转成 NAI 的', () {
      const sd = '(masterpiece:1.2), 1girl, (smile)';
      final p = imagePromptFromMetadata(
        _meta(
          prompt: sd,
          negative: '(worst quality:1.4)',
          type: ImageSourceType.stableDiffusion,
          syntax: PromptSyntax.a1111,
        ),
        cat: TagCategory.scene,
        presets: kDefaultPromptPresets,
      )!;
      expect(p.origin, ImagePromptOrigin.stableDiffusion);
      expect(p.converted, isTrue);
      expect(p.picks.single.positive, convertSdToNai(sd));
      expect(p.picks.single.negative, convertSdToNai('(worst quality:1.4)'));
      // SD 图不认 NAI 预设
      expect(p.preset, isNull);
    });

    test('一段词都没有返回 null', () {
      expect(
        imagePromptFromMetadata(
          _meta(prompt: '  ', negative: 'lowres'),
          cat: TagCategory.scene,
        ),
        isNull,
      );
    });
  });

  group('图库快照 → 候选', () {
    test('原文直接用,停用的角色跳过,角色卡名带上', () {
      final snap = composeSections(
        GenerateState.initial().copyWith(
          prompt: '2girls, smile',
          negativePrompt: 'lowres',
          sections: const [
            PromptSection(
              id: 'a',
              name: '画风',
              positive: 'artist:wlop',
              artist: true,
            ),
            PromptSection.main(),
          ],
          characters: const [
            CharacterPrompt(id: 'c1', name: '初音', positive: 'hatsune miku'),
            CharacterPrompt(
              id: 'c2',
              name: '停用',
              positive: 'rin',
              enabled: false,
            ),
            CharacterPrompt(
              id: 'c3',
              name: '',
              positive: 'luka',
              negative: 'long hair',
            ),
          ],
        ),
      );
      final p = imagePromptFromSnapshot(snap, cat: TagCategory.character)!;
      expect(p.origin, ImagePromptOrigin.history);
      expect(p.picks.first.positive, 'artist:wlop, 2girls, smile');
      final chars = [
        for (final x in p.picks)
          if (x.kind == PromptPickKind.character) x,
      ];
      expect([for (final c in chars) c.name], ['初音', '']);
      expect(chars.last.number, 2);
      expect(chars.last.negative, 'long hair');
      expect(p.picks[p.preferred].name, '初音');

      final style = imagePromptFromSnapshot(snap, cat: TagCategory.artist)!;
      expect(style.picks[style.preferred].positive, 'artist:wlop');
    });

    test('空快照返回 null', () {
      expect(
        imagePromptFromSnapshot(
          GenerateState.initial(),
          cat: TagCategory.scene,
        ),
        isNull,
      );
    });
  });

  group('卡片', () {
    Future<void> pump(
      WidgetTester tester,
      ImagePrompt prompt, {
      bool hasExisting = false,
      required void Function(String, String, bool) onApply,
    }) async {
      // 不联网问译名:芯片区没有加载态脉动,pumpAndSettle 才停得下来
      final svc = TagTranslationService(enabled: false, baseUrl: '');
      addTearDown(svc.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [tagTranslationServiceProvider.overrideWithValue(svc)],
          child: MaterialApp(
            locale: const Locale('zh'),
            supportedLocales: kSupportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: Scaffold(
              body: SingleChildScrollView(
                child: ImagePromptCard(
                  prompt: prompt,
                  hasExisting: hasExisting,
                  onApply: (p, n, {required append}) => onApply(p, n, append),
                  onDismiss: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    const prompt = ImagePrompt(
      origin: ImagePromptOrigin.novelai,
      preferred: 1,
      picks: [
        PromptPick(
          kind: PromptPickKind.main,
          positive: '1girl, smile, artist:wlop',
          negative: 'lowres, blurry',
        ),
        PromptPick(
          kind: PromptPickKind.character,
          positive: 'hatsune miku, twintails',
          number: 1,
        ),
      ],
    );

    testWidgets('默认选中按类别挑的那段;点词划掉后只填剩下的', (tester) async {
      final got = <(String, String, bool)>[];
      await pump(tester, prompt, onApply: (p, n, a) => got.add((p, n, a)));

      expect(find.text('图里读到提示词'), findsOneWidget);
      expect(find.text('NovelAI'), findsOneWidget);
      // 角色那段没有负面,不出「连负面一起」
      expect(find.textContaining('连负面一起'), findsNothing);

      await tester.tap(find.text('twintails'));
      await tester.pumpAndSettle();
      expect(find.text('填入 1 个词'), findsOneWidget);
      await tester.tap(find.text('填入 1 个词'));
      expect(got.single, ('hatsune miku', '', false));
    });

    testWidgets('换到整段:负面默认一起,可以取消;已有字时给替换 / 追加', (tester) async {
      final got = <(String, String, bool)>[];
      await pump(
        tester,
        prompt,
        hasExisting: true,
        onApply: (p, n, a) => got.add((p, n, a)),
      );

      await tester.tap(find.text('整段'));
      await tester.pumpAndSettle();
      expect(find.text('连负面一起 · 2 个词'), findsOneWidget);

      await tester.tap(find.text('替换'));
      expect(got.last, ('1girl, smile, artist:wlop', 'lowres, blurry', false));

      await tester.tap(find.text('连负面一起 · 2 个词'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('追加'));
      expect(got.last, ('1girl, smile, artist:wlop', '', true));
    });

    testWidgets('全划掉时按钮不可点', (tester) async {
      final got = <(String, String, bool)>[];
      await pump(tester, prompt, onApply: (p, n, a) => got.add((p, n, a)));
      await tester.tap(find.text('hatsune miku'));
      await tester.tap(find.text('twintails'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('填入 0 个词'));
      expect(got, isEmpty);
    });

    testWidgets('词多时收起成几行,展开全部', (tester) async {
      final many = ImagePrompt(
        origin: ImagePromptOrigin.history,
        preferred: 0,
        picks: [
          PromptPick(
            kind: PromptPickKind.main,
            positive: [for (var i = 0; i < 60; i++) 'tag number $i'].join(', '),
          ),
        ],
      );
      await pump(tester, many, onApply: (_, _, _) {});
      expect(find.text('展开全部 60 个'), findsOneWidget);
      await tester.tap(find.text('展开全部 60 个'));
      await tester.pumpAndSettle();
      expect(find.text('收起'), findsOneWidget);
      expect(find.text('图库记录'), findsOneWidget);
    });
  });
}
