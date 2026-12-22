import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/features/generate/auto_text.dart';
import 'package:plana_app/features/generate/models.dart';
import 'package:plana_app/features/generate/prompt_presets.dart';
import 'package:plana_app/features/generate/prompt_sections.dart';
import 'package:plana_app/features/generate/section_layout.dart';
import 'package:plana_app/features/import/image_metadata.dart';
import 'package:plana_app/features/import/metadata_detail_page.dart';
import 'package:plana_app/l10n/app_localizations.dart';

// 1x1 透明 PNG，用于 MetadataDetailPage 头部缩略图展示。
final _tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
);

ImageMetadata _meta({
  required String prompt,
  String negativePrompt = '',
  String? sectionLayout,
  ImageSourceType sourceType = ImageSourceType.novelai,
  List<CharacterMeta> characters = const [],
  bool? useCoords,
  int? tagHintQt,
  int? tagHintUcPreset,
}) => ImageMetadata(
  source: 'NovelAI Diffusion V4.5',
  sourceType: sourceType,
  prompt: prompt,
  negativePrompt: negativePrompt,
  width: 832,
  height: 1216,
  seed: '12345',
  characters: characters,
  useCoords: useCoords,
  tagHintQt: tagHintQt,
  tagHintUcPreset: tagHintUcPreset,
  sectionLayout: sectionLayout,
);

List<PromptSection> _sampleRows({
  String stylePos = 'artist:wlop',
  String styleNeg = '',
  String mainPos = '1girl, smile',
  String mainNeg = 'bad hands',
  String scenePos = 'night',
  String sceneNeg = '',
}) => [
  PromptSection(
    id: 'a',
    name: '画风',
    positive: stylePos,
    negative: styleNeg,
    artist: true,
  ),
  PromptSection(
    id: kMainSectionId,
    name: '主体',
    positive: mainPos,
    negative: mainNeg,
  ),
  PromptSection(id: 'b', name: '场景', positive: scenePos, negative: sceneNeg),
];

void main() {
  group('resolveMetadataPromptSections', () {
    test('无 sectionLayout 时正负均返回 null', () {
      final res = resolveMetadataPromptSections(
        _meta(prompt: '1girl, smile', negativePrompt: 'lowres'),
      );
      expect(res.positive, isNull);
      expect(res.negative, isNull);
    });

    test('无预设多分区：正向按分区拆开，负向仅主体时不拆、多分区时拆开', () {
      final rows1 = _sampleRows();
      final res1 = resolveMetadataPromptSections(
        _meta(
          prompt: 'artist:wlop, 1girl, smile, night',
          negativePrompt: 'bad hands',
          sectionLayout: encodeSectionLayout(rows1),
        ),
      );
      expect(res1.positive?.map((e) => (e.kind, e.name, e.text)).toList(), [
        (MetadataPromptSegmentKind.section, '画风', 'artist:wlop'),
        (MetadataPromptSegmentKind.section, '主体', '1girl, smile'),
        (MetadataPromptSegmentKind.section, '场景', 'night'),
      ]);
      expect(res1.negative, isNull);

      final rows2 = _sampleRows(styleNeg: 'ugly');
      final res2 = resolveMetadataPromptSections(
        _meta(
          prompt: 'artist:wlop, 1girl, smile, night',
          negativePrompt: 'ugly, bad hands',
          sectionLayout: encodeSectionLayout(rows2),
        ),
      );
      expect(res2.negative?.map((e) => (e.kind, e.name, e.text)).toList(), [
        (MetadataPromptSegmentKind.section, '画风', 'ugly'),
        (MetadataPromptSegmentKind.section, '主体', 'bad hands'),
      ]);
    });

    test('带后缀预设时识别分区并将预设保留在对应位置', () {
      final preset = kDefaultPromptPresets.firstWhere(
        (p) => p.id == 'v5-standard',
      );
      final rows = _sampleRows(styleNeg: 'ugly');
      final res = resolveMetadataPromptSections(
        _meta(
          prompt: 'artist:wlop, 1girl, smile, night, ${preset.positive}',
          negativePrompt: '${preset.negative}, ugly, bad hands',
          sectionLayout: encodeSectionLayout(rows),
          tagHintQt: 1,
          tagHintUcPreset: 0,
        ),
      );
      expect(res.positive?.map((e) => e.kind).toList(), [
        MetadataPromptSegmentKind.section,
        MetadataPromptSegmentKind.section,
        MetadataPromptSegmentKind.section,
        MetadataPromptSegmentKind.preset,
      ]);
      expect(res.positive?.last.text, preset.positive);
      expect(res.positive?.last.preset?.id, 'v5-standard');

      expect(res.negative?.map((e) => (e.kind, e.text)).toList(), [
        (MetadataPromptSegmentKind.preset, preset.negative),
        (MetadataPromptSegmentKind.section, 'ugly'),
        (MetadataPromptSegmentKind.section, 'bad hands'),
      ]);
    });

    test('带历史前缀预设时预设排在正向最前', () {
      final preset = kDefaultPromptPresets.firstWhere((p) => p.id == 'light');
      final rows = _sampleRows();
      final res = resolveMetadataPromptSections(
        _meta(
          prompt: '${preset.positive}, artist:wlop, 1girl, smile, night',
          negativePrompt: '${preset.negative}, bad hands',
          sectionLayout: encodeSectionLayout(rows),
        ),
      );
      expect(res.positive?.map((e) => e.kind).toList(), [
        MetadataPromptSegmentKind.preset,
        MetadataPromptSegmentKind.section,
        MetadataPromptSegmentKind.section,
        MetadataPromptSegmentKind.section,
      ]);
      expect(res.positive?.first.text, preset.positive);
    });

    test('带自动 teXt 与后缀预设时依次展示分区、预设和 teXt', () {
      final preset = kDefaultPromptPresets.firstWhere(
        (p) => p.id == 'v5-standard',
      );
      final rows = _sampleRows(mainPos: '1girl, speech bubble, "Hello"');
      final withPreset =
          'artist:wlop, 1girl, speech bubble, "Hello", night, ${preset.positive}';
      final fullPrompt = applyAutoText(withPreset);
      expect(fullPrompt, contains('teXt: Hello'));

      final res = resolveMetadataPromptSections(
        _meta(
          prompt: fullPrompt,
          negativePrompt: '${preset.negative}, bad hands',
          sectionLayout: encodeSectionLayout(rows),
        ),
      );
      expect(res.positive?.map((e) => e.kind).toList(), [
        MetadataPromptSegmentKind.section,
        MetadataPromptSegmentKind.section,
        MetadataPromptSegmentKind.section,
        MetadataPromptSegmentKind.preset,
        MetadataPromptSegmentKind.autoText,
      ]);
      expect(res.positive?.last.text, 'teXt: Hello');
    });

    test('正向被外部修改导致不匹配时整体回退 null；仅负向不匹配时只回退负向', () {
      final rows = _sampleRows(styleNeg: 'ugly');
      final tamperedPos = resolveMetadataPromptSections(
        _meta(
          prompt: 'completely edited prompt',
          negativePrompt: 'ugly, bad hands',
          sectionLayout: encodeSectionLayout(rows),
        ),
      );
      expect(tamperedPos.positive, isNull);
      expect(tamperedPos.negative, isNull);

      final tamperedNeg = resolveMetadataPromptSections(
        _meta(
          prompt: 'artist:wlop, 1girl, smile, night',
          negativePrompt: 'different negative',
          sectionLayout: encodeSectionLayout(rows),
        ),
      );
      expect(tamperedNeg.positive, hasLength(3));
      expect(tamperedNeg.negative, isNull);
    });

    test('停用主体时正向跳过空主体行且兼容旧版跨格去重图', () {
      final snap = composeSections(
        GenerateState.initial().copyWith(
          prompt: '1girl, smile',
          negativePrompt: 'lowres',
          sections: const [
            PromptSection(
              id: 'a',
              name: '画风',
              positive: 'artist:wlop, smile',
              artist: true,
            ),
            PromptSection.main(enabled: false),
            PromptSection(id: 'b', name: '场景', positive: 'night'),
          ],
        ),
      );
      final res = resolveMetadataPromptSections(
        _meta(
          prompt: snap.prompt,
          negativePrompt: snap.negativePrompt,
          sectionLayout: encodeSectionLayout(snap.composedSections),
        ),
      );
      expect(res.positive?.map((e) => e.name).toList(), ['画风', '场景']);
      expect(res.negative, isNull);

      // 旧版去重拼出的图仍能匹配
      final legacyRows = _sampleRows(
        stylePos: 'artist:wlop, smile',
        mainPos: '1girl, smile',
      );
      final legacyRes = resolveMetadataPromptSections(
        _meta(
          prompt: 'artist:wlop, smile, 1girl, night',
          sectionLayout: encodeSectionLayout(legacyRows),
        ),
      );
      expect(legacyRes.positive?.map((e) => e.name).toList(), [
        '画风',
        '主体',
        '场景',
      ]);
    });
  });

  testWidgets('MetadataDetailPage 识别并展示分区卡且支持整段与单格复制', (tester) async {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          final args = call.arguments as Map<Object?, Object?>;
          copied.add(args['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    final preset = kDefaultPromptPresets.firstWhere(
      (p) => p.id == 'v5-standard',
    );
    final rows = _sampleRows(styleNeg: 'ugly');
    final fullPrompt = 'artist:wlop, 1girl, smile, night, ${preset.positive}';
    final fullNeg = '${preset.negative}, ugly, bad hands';

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: MetadataDetailPage(
            meta: _meta(
              prompt: fullPrompt,
              negativePrompt: fullNeg,
              sectionLayout: encodeSectionLayout(rows),
            ),
            bytes: Uint8List.fromList(_tinyPng),
            fileName: 'sample.png',
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('画风'), findsNWidgets(2));
    expect(find.text('主体'), findsNWidgets(2));
    expect(find.text('场景'), findsOneWidget);
    expect(find.text('预设 Standard (标准)'), findsNWidgets(2));
    expect(find.text('artist:wlop'), findsOneWidget);
    expect(find.text('1girl, smile'), findsOneWidget);
    expect(find.text('night'), findsOneWidget);

    // 第一个「复制」是正向整段复制，第二个是「画风」单格复制
    final copyButtons = find.text('复制');
    await tester.tap(copyButtons.at(0));
    await tester.pump();
    expect(copied.last, fullPrompt);

    await tester.tap(copyButtons.at(1));
    await tester.pump();
    expect(copied.last, 'artist:wlop');
  });
}
