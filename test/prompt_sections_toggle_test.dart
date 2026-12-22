import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/store/gen_settings.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/features/assistant/application/proposal_service.dart';
import 'package:plana_app/features/assistant/assistant_settings.dart';
import 'package:plana_app/features/assistant/domain/conversation.dart';
import 'package:plana_app/features/assistant/widgets/settings_sheet.dart';
import 'package:plana_app/features/editor/data/tag_translation_service.dart';
import 'package:plana_app/features/editor/editor_page.dart';
import 'package:plana_app/features/generate/canvas_state.dart';
import 'package:plana_app/features/generate/generate_state.dart';
import 'package:plana_app/features/generate/models.dart';
import 'package:plana_app/features/generate/prompt_presets.dart';
import 'package:plana_app/features/generate/prompt_sections.dart';
import 'package:plana_app/features/generate/section_layout.dart';
import 'package:plana_app/features/generate/widgets/prompt_card.dart';
import 'package:plana_app/features/import/import_panel.dart';
import 'package:plana_app/features/inspiration/codex/codex_models.dart';
import 'package:plana_app/features/inspiration/codex/codex_sheets.dart';
import 'package:plana_app/features/inspiration/tag_models.dart';
import 'package:plana_app/features/profile/gen_settings_page.dart';
import 'package:plana_app/l10n/l10n.dart';

class _FixedGenSettings extends GenSettingsNotifier {
  _FixedGenSettings(this._initial);

  final GenSettings _initial;

  @override
  Future<GenSettings> build() async => _initial;
}

class _FixedPresets extends PromptPresetsNotifier {
  @override
  Future<PromptPresetsState> build() async =>
      const PromptPresetsState(presets: kDefaultPromptPresets);
}

class _FixedAssistantSettings extends AssistantSettingsNotifier {
  _FixedAssistantSettings(this._initial);

  final AssistantSettings _initial;

  @override
  Future<AssistantSettings> build() async => _initial;
}

Uint8List _pngWithComment(String comment) {
  final out = BytesBuilder()
    ..add([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  void chunk(String type, List<int> data) {
    final t = ascii.encode(type);
    out
      ..add((ByteData(4)..setUint32(0, data.length)).buffer.asUint8List())
      ..add(t)
      ..add(data)
      ..add(
        (ByteData(
          4,
        )..setUint32(0, getCrc32([...t, ...data]))).buffer.asUint8List(),
      );
  }

  chunk(
    'IHDR',
    (ByteData(13)
          ..setUint32(0, 1)
          ..setUint32(4, 1)
          ..setUint8(8, 8))
        .buffer
        .asUint8List(),
  );
  chunk('IDAT', const [0x78, 1, 1, 0, 0, 0xFF, 0xFF, 0, 0, 0, 1]);
  chunk('tEXt', [...latin1.encode('Comment'), 0, ...utf8.encode(comment)]);
  chunk('IEND', const []);
  return out.toBytes();
}

Widget _app(ProviderContainer container, Widget home) =>
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: AppTheme.light(),
        home: home,
      ),
    );

void main() {
  group('GenSettings.promptSections 持久化与纯函数', () {
    test('默认开启，缺省与异常类型回退开启，false 正常回环', () {
      expect(const GenSettings().promptSections, isTrue);
      expect(GenSettings.fromJson({}).promptSections, isTrue);
      expect(
        GenSettings.fromJson({'promptSections': 'off'}).promptSections,
        isTrue,
      );
      const off = GenSettings(promptSections: false);
      expect(GenSettings.fromJson(off.toJson()), off);
      expect(GenSettings.fromJson(off.toJson()).promptSections, isFalse);
    });

    test('flattenSectionsIn 按行序合并，停用分区标为禁用，主体负面保持启用', () {
      final state = GenerateState.initial().copyWith(
        prompt: '1girl',
        promptRaw: '1girl, ~hat~',
        negativePrompt: 'lowres',
        sections: const [
          PromptSection(
            id: 's1',
            name: '画风',
            positive: 'artist:wlop',
            negative: 'blurry',
            artist: true,
          ),
          PromptSection.main(),
          PromptSection(
            id: 's2',
            name: '场景',
            positive: 'sunset, rain',
            negative: 'daytime',
            enabled: false,
          ),
        ],
      );

      final flat = flattenSectionsIn(state);
      expect(flat.sections, isEmpty);
      expect(flat.prompt, 'artist:wlop, 1girl');
      expect(flat.promptRaw, 'artist:wlop, 1girl, ~hat~, ~sunset~, ~rain~');
      expect(flat.negativePrompt, 'blurry, lowres');
      expect(flat.negativePromptRaw, 'blurry, lowres, ~daytime~');
    });

    test('flattenSectionsIn 全部分区(含主体)停用时，主体正向也标为禁用且不复活', () {
      final state = GenerateState.initial().copyWith(
        prompt: '1girl',
        negativePrompt: 'lowres',
        sections: const [
          PromptSection.main(enabled: false),
          PromptSection(
            id: 's1',
            name: '画风',
            positive: 'wlop',
            enabled: false,
          ),
        ],
      );

      final flat = flattenSectionsIn(state);
      expect(flat.sections, isEmpty);
      expect(flat.prompt, isEmpty);
      expect(flat.promptRaw, '~1girl~, ~wlop~');
      expect(flat.negativePrompt, 'lowres');
      expect(flat.negativePromptRaw, isEmpty);
    });

    test('flattenSectionsIn 主体行已删时仍保留主体负面并合并剩余分区', () {
      final state = GenerateState.initial().copyWith(
        prompt: '',
        negativePrompt: 'lowres',
        sections: const [
          PromptSection(
            id: 's1',
            name: '场景',
            positive: 'night',
            negative: 'blurry',
          ),
        ],
      );

      final flat = flattenSectionsIn(state);
      expect(flat.sections, isEmpty);
      expect(flat.prompt, 'night');
      expect(flat.negativePrompt, 'lowres, blurry');
    });

    test('appendPromptText 与 appendTagPositives 保留禁用词并正确去重', () {
      final appended = appendPromptText('1girl', '1girl, ~hat~', ', sunset, ');
      expect(appended.text, '1girl, sunset');
      expect(appended.raw, '1girl, ~hat~, sunset');

      final unchanged = appendPromptText('1girl', '1girl, ~hat~', ' , ');
      expect(unchanged.text, '1girl');
      expect(unchanged.raw, '1girl, ~hat~');

      final draft = appendTagPositives('1girl, ~hat~', const [
        TagEntry(
          id: 'e1',
          category: TagCategory.artist,
          name: 'A1',
          positive: '1girl',
        ),
        TagEntry(
          id: 'e2',
          category: TagCategory.scene,
          name: '夜景',
          positive: 'night, ~day~',
        ),
      ]);
      expect(draft, '1girl, ~hat~, night, ~day~');
    });
  });

  group('生成设置页开关与存量分区确认弹窗', () {
    testWidgets('无存量分区时直接切换，不弹确认窗', (tester) async {
      final container = ProviderContainer(
        overrides: [appStoresProvider.overrideWithValue(AppStores.ephemeral())],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(_app(container, const GenSettingsPage()));
      await tester.pumpAndSettle();

      await tester.tap(find.text('分区提示词'));
      await tester.pumpAndSettle();

      expect(find.text('关闭分区提示词?'), findsNothing);
      expect(container.read(promptSectionsEnabledProvider), isFalse);

      // 重新开启
      await tester.tap(find.text('分区提示词'));
      await tester.pumpAndSettle();
      expect(container.read(promptSectionsEnabledProvider), isTrue);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('有存量分区时弹窗确认，取消不动，确认后合并全部画布分区', (tester) async {
      final container = ProviderContainer(
        overrides: [appStoresProvider.overrideWithValue(AppStores.ephemeral())],
      );
      addTearDown(container.dispose);

      final gen = container.read(generateProvider.notifier);
      final canvases = container.read(canvasWorkspaceProvider.notifier);

      // 画布 1(非当前):带启用和停用分区
      gen.setPrompts(positive: '1girl', negative: 'lowres');
      gen.addPromptSection(positive: 'wlop', negative: 'blurry');
      gen.addPromptSection(positive: 'rain');
      gen.updateSection(gen.state.sections.last.id, enabled: false);
      final firstId = container.read(canvasWorkspaceProvider).activeId;

      // 切到画布 2(当前):也建一个分区
      canvases.create();
      gen.setPrompts(positive: '1boy');
      gen.addPromptSection(positive: 'sunset');

      await tester.pumpWidget(_app(container, const GenSettingsPage()));
      await tester.pumpAndSettle();

      // 点击关闭 → 弹确认框
      await tester.tap(find.text('分区提示词'));
      await tester.pumpAndSettle();
      expect(find.text('关闭分区提示词?'), findsOneWidget);

      // 点取消 → 保持开启、分区不动
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(container.read(promptSectionsEnabledProvider), isTrue);
      expect(container.read(generateProvider).sections, hasLength(2));

      // 再次点击关闭 → 确认合并
      await tester.tap(find.text('分区提示词'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      expect(container.read(promptSectionsEnabledProvider), isFalse);
      final active = container.read(generateProvider);
      expect(active.sections, isEmpty);
      expect(active.prompt, '1boy, sunset');

      final firstCanvas = container.read(canvasWorkspaceProvider).find(firstId)!;
      expect(firstCanvas.prompts.sections, isEmpty);
      expect(firstCanvas.prompts.prompt, '1girl, wlop');
      expect(firstCanvas.prompts.promptRaw, '1girl, wlop, ~rain~');
      expect(firstCanvas.prompts.negativePrompt, 'lowres, blurry');

      await tester.pump(const Duration(seconds: 5));
    });
  });

  group('关闭分区后的各入口行为', () {
    testWidgets('提示词卡隐藏添加分区按钮，灵感库与法典直接追加主提示词，历史恢复自动合并', (tester) async {
      final container = ProviderContainer(
        overrides: [
          appStoresProvider.overrideWithValue(AppStores.ephemeral()),
          genSettingsProvider.overrideWith(
            () => _FixedGenSettings(const GenSettings(promptSections: false)),
          ),
          promptPresetsProvider.overrideWith(_FixedPresets.new),
        ],
      );
      addTearDown(container.dispose);

      late WidgetRef ref;
      await tester.pumpWidget(
        _app(
          container,
          Scaffold(
            body: Consumer(
              builder: (_, r, _) {
                ref = r;
                return const SingleChildScrollView(child: PromptCard());
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byTooltip('添加分区'), findsNothing);
      expect(find.byTooltip('灵感库'), findsOneWidget);

      final gen = container.read(generateProvider.notifier);
      gen.setPrompts(
        positive: '1girl',
        positiveRaw: '1girl, ~hat~',
        negative: 'lowres',
      );
      // addSection 不生效
      gen.addSection();
      expect(container.read(generateProvider).sections, isEmpty);

      // 灵感条目直接追加主提示词，保留禁用词与负面去重追加
      gen.addEntrySections(const [
        TagEntry(
          id: 't1',
          category: TagCategory.artist,
          name: 'A12',
          positive: 'artist:wlop, artist:ask',
          negative: 'lowres, blurry',
        ),
      ]);
      var s = container.read(generateProvider);
      expect(s.sections, isEmpty);
      expect(s.prompt, '1girl, artist:wlop, artist:ask');
      expect(s.promptRaw, '1girl, ~hat~, artist:wlop, artist:ask');
      expect(s.negativePrompt, 'lowres, blurry');

      // 法典词条:公共部分追加主提示词，NAI 下角色段仍拆到角色卡
      final r = codexAddToPrompt(
        ref,
        const CodexEntry(
          id: 'c1',
          title: '雨夜构图',
          tags: 'rain, night',
          characters: [CodexCharacter('char1', 'girl, smile')],
        ),
      );
      expect(r, (added: 1, dropped: 0));
      s = container.read(generateProvider);
      expect(s.sections, isEmpty);
      expect(s.prompt, '1girl, artist:wlop, artist:ask, rain, night');
      expect(s.characters, hasLength(1));

      // 从画布历史恢复旧的带分区快照时自动合并为主提示词
      final canvases = container.read(canvasWorkspaceProvider.notifier);
      final activeId = container.read(canvasWorkspaceProvider).activeId;
      canvases.replace(
        activeId,
        const CanvasPrompts(
          prompt: 'old_main',
          sections: [
            PromptSection.main(),
            PromptSection(id: 'old1', name: '画风', positive: 'oil painting'),
          ],
        ),
      );
      s = container.read(generateProvider);
      expect(s.sections, isEmpty);
      expect(s.prompt, 'old_main, oil painting');

      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('读图导入隐藏分区逐格勾选，支持完全覆盖与追加到末尾', (tester) async {
      final snap = composeSections(
        GenerateState.initial().copyWith(
          prompt: '1girl',
          negativePrompt: 'lowres',
          sections: const [
            PromptSection.main(),
            PromptSection(
              id: 'a',
              name: '画风',
              positive: 'artist:wlop',
              negative: 'blurry',
              artist: true,
            ),
          ],
        ),
      );
      final comment = jsonEncode({
        'prompt': snap.prompt,
        'uc': snap.negativePrompt,
      });
      final png = withSectionLayout(
        _pngWithComment(comment),
        snap.composedSections,
      );

      final container = ProviderContainer(
        overrides: [
          appStoresProvider.overrideWithValue(AppStores.ephemeral()),
          genSettingsProvider.overrideWith(
            () => _FixedGenSettings(const GenSettings(promptSections: false)),
          ),
          promptPresetsProvider.overrideWith(_FixedPresets.new),
        ],
      );
      addTearDown(container.dispose);

      final gen = container.read(generateProvider.notifier);
      gen.setPrompts(
        positive: 'existing',
        positiveRaw: 'existing, ~old~',
        negative: 'bad hands',
      );

      await tester.pumpWidget(
        _app(
          container,
          ImportImagePanel(
            bytes: png,
            fileName: 'test.png',
            displayName: 'test',
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 不展示图内分区逐格列表，也不显示「新建分区」
      expect(find.text('画风'), findsNothing);
      expect(find.text('主体'), findsNothing);
      expect(find.text('新建分区'), findsNothing);
      expect(find.text('完全覆盖'), findsOneWidget);
      expect(find.text('追加到末尾'), findsOneWidget);

      // 选择追加到末尾并导入
      await tester.tap(find.text('追加到末尾'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.download));
      await tester.pumpAndSettle();

      final after = container.read(generateProvider);
      expect(after.sections, isEmpty);
      expect(after.prompt, 'existing, 1girl, artist:wlop');
      expect(after.promptRaw, 'existing, ~old~, 1girl, artist:wlop');
      expect(after.negativePrompt, 'bad hands, lowres, blurry');

      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('AI 助手设置隐藏导入方式，导入与撤销均不产生分区', (tester) async {
      final container = ProviderContainer(
        overrides: [
          appStoresProvider.overrideWithValue(AppStores.ephemeral()),
          genSettingsProvider.overrideWith(
            () => _FixedGenSettings(const GenSettings(promptSections: false)),
          ),
          assistantSettingsProvider.overrideWith(
            () => _FixedAssistantSettings(
              const AssistantSettings(importTo: SectionImport.newSection),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _app(
          container,
          Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showAssistantSettings(context),
                child: const Text('打开设置'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开设置'));
      await tester.pumpAndSettle();
      expect(find.text('导入方式'), findsNothing);

      // 即使设置里旧值是 newSection，导入与 sendState 仍按替换主提示词执行
      final svcProvider = Provider((ref) => ProposalService(ref));
      final svc = container.read(svcProvider);
      container
          .read(generateProvider.notifier)
          .setPrompts(positive: 'before', negative: 'old_neg');

      const proposal = DrawProposal(positive: 'ai_pos', negative: 'ai_neg');
      final sent = svc.sendState(proposal);
      expect(sent.sections, isEmpty);
      expect(sent.prompt, 'ai_pos');
      expect(sent.negativePrompt, 'ai_neg');

      svc.importProposal(proposal);
      expect(container.read(generateProvider).sections, isEmpty);
      expect(container.read(generateProvider).prompt, 'ai_pos');

      // 撤销一条关分区前留下的带分区历史记录时，合并为主提示词而不复活分区
      final activeId = container.read(canvasWorkspaceProvider).activeId;
      svc.revert(
        AssistantChange(
          canvasId: activeId,
          before: const PromptSnapshot(
            positive: 'main_tag',
            negative: 'lowres',
            sections: [
              PromptSection.main(),
              PromptSection(id: 's1', name: '画风', positive: 'wlop'),
              PromptSection(
                id: 's2',
                name: '停用',
                positive: 'rain',
                enabled: false,
              ),
            ],
          ),
          after: const PromptSnapshot(positive: 'ai_pos', negative: 'ai_neg'),
        ),
      );
      final reverted = container.read(generateProvider);
      expect(reverted.sections, isEmpty);
      expect(reverted.prompt, 'main_tag, wlop');
      expect(reverted.promptRaw, 'main_tag, wlop, ~rain~');

      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('编辑器关闭分区时批量面板隐藏「提取为新分区」', (tester) async {
      final transSvc = TagTranslationService(enabled: false, baseUrl: '');
      addTearDown(transSvc.dispose);
      final container = ProviderContainer(
        overrides: [
          appStoresProvider.overrideWithValue(AppStores.ephemeral()),
          genSettingsProvider.overrideWith(
            () => _FixedGenSettings(const GenSettings(promptSections: false)),
          ),
          promptPresetsProvider.overrideWith(_FixedPresets.new),
          tagTranslationServiceProvider.overrideWithValue(transSvc),
        ],
      );
      addTearDown(container.dispose);

      container
          .read(generateProvider.notifier)
          .setPrompts(positive: '1girl, solo, smile');

      await tester.pumpWidget(
        _app(container, const EditorPage(positive: true)),
      );
      await tester.pumpAndSettle();

      // 切到芯片模式并选中两枚标签触发批量面板
      await tester.tap(find.byIcon(Icons.grid_view_rounded));
      await tester.pumpAndSettle();
      await tester.tap(find.text('1girl'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('solo'));
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.content_copy), findsOneWidget);
      expect(find.byIcon(Icons.playlist_add), findsNothing);
      await tester.pump(const Duration(seconds: 5));
    });
  });
}
