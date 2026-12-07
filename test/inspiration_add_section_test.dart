// 灵感页与法典页「加入提示词」:未分区时也直接新建分区,不折叠进主提示词。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/auth/bot_session_store.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/store/gen_settings.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/features/generate/generate_state.dart';
import 'package:plana_app/features/generate/models.dart';
import 'package:plana_app/features/inspiration/codex/codex_models.dart';
import 'package:plana_app/features/inspiration/codex/codex_sheets.dart';
import 'package:plana_app/features/inspiration/inspiration_page.dart';
import 'package:plana_app/features/inspiration/public_tags.dart';
import 'package:plana_app/features/inspiration/tag_library.dart';
import 'package:plana_app/features/inspiration/tag_models.dart';
import 'package:plana_app/l10n/l10n.dart';

class _Library extends TagLibrary {
  _Library(this._initial);

  final TagLibraryState _initial;

  @override
  Future<TagLibraryState> build() async => _initial;

  @override
  Future<void> markUsed(TagCategory category, List<String> ids) async {}
}

class _Session extends BotSessionNotifier {
  @override
  Future<BotSession?> build() async => null;
}

class _GenSettings extends GenSettingsNotifier {
  @override
  Future<GenSettings> build() async => const GenSettings(notifyPrimed: true);
}

const _styleA12 = TagEntry(
  id: 'style_a12',
  category: TagCategory.artist,
  name: 'A12',
  positive: 'artist:wlop, artist:ask',
  negative: 'lowres, blurry',
);

void main() {
  testWidgets('灵感页未分区时添加画风:直接新建画风分区,主提示词不折叠', (tester) async {
    final container = ProviderContainer(
      overrides: [
        appStoresProvider.overrideWithValue(AppStores.ephemeral()),
        tagLibraryProvider.overrideWith(
          () => _Library(const TagLibraryState(entries: [_styleA12])),
        ),
        botSessionProvider.overrideWith(_Session.new),
        genSettingsProvider.overrideWith(_GenSettings.new),
        publicTagsProvider(
          TagCategory.character,
        ).overrideWith((_) async => const []),
        publicTagsProvider(
          TagCategory.artist,
        ).overrideWith((_) async => const []),
        tagAuthorNamesProvider.overrideWith((_) async => const {}),
      ],
    );
    addTearDown(container.dispose);

    container.read(generateProvider.notifier).setPrompts(positive: '1girl');
    expect(container.read(generateProvider).sections, isEmpty);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: AppTheme.light(),
          home: const InspirationPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 切到画风页签并勾选画风
    await tester.tap(find.text('画风'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('style_a12')));
    await tester.pumpAndSettle();

    // 点击底栏「添加 (1)」
    await tester.tap(find.text('添加 (1)'));
    await tester.pumpAndSettle();

    final gen = container.read(generateProvider);
    expect(gen.prompt, '1girl');
    expect(gen.promptRaw, isEmpty);
    expect([for (final s in gen.sections) s.name], ['主体', 'A12']);
    expect(gen.sections[1].artist, isTrue);
    expect(gen.sections[1].positive, 'artist:wlop, artist:ask');
    expect(gen.sections[1].positiveRaw, isEmpty);
    expect(gen.sections[1].negative, 'lowres, blurry');
    expect(gen.sections[1].sources, ['style_a12']);

    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('法典页未分区时加入提示词:普通法典/画师串词典/角色段与非NAI均直接建分区', (tester) async {
    final container = ProviderContainer(
      overrides: [appStoresProvider.overrideWithValue(AppStores.ephemeral())],
    );
    addTearDown(container.dispose);

    late WidgetRef ref;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Consumer(
            builder: (context, r, _) {
              ref = r;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );

    final notifier = container.read(generateProvider.notifier);
    notifier.setPrompts(positive: '1girl');
    expect(container.read(generateProvider).sections, isEmpty);

    // 1. 普通法典(含角色段):公共部分新建分区,角色拆成角色卡,主提示词不折叠
    final r1 = codexAddToPrompt(
      ref,
      const CodexEntry(
        id: 'e1',
        title: '双人构图',
        tags: 'rain, night',
        characters: [CodexCharacter('char1', 'girl, smile')],
      ),
    );
    expect(r1, (added: 1, dropped: 0));
    var gen = container.read(generateProvider);
    expect(gen.prompt, '1girl');
    expect(gen.promptRaw, isEmpty);
    expect([for (final s in gen.sections) s.name], ['主体', '双人构图']);
    expect(gen.sections[1].artist, isFalse);
    expect(gen.sections[1].positive, 'rain, night');
    expect(gen.characters, hasLength(1));
    expect(gen.characters.single.positive, 'girl, smile');

    // 2. 画师串词典(artist: true):新建画风分区
    notifier.clearPositive();
    notifier.clearCharacters();
    notifier.setPrompts(positive: '1girl');
    codexAddToPrompt(
      ref,
      const CodexEntry(id: 'e2', title: '厚涂串', tags: 'wlop, impasto'),
      artist: true,
    );
    gen = container.read(generateProvider);
    expect([for (final s in gen.sections) s.name], ['主体', '厚涂串']);
    expect(gen.sections[1].artist, isTrue);

    // 3. 公共部分为空、只有角色段:不建空分区,只加角色卡
    notifier.clearPositive();
    notifier.clearCharacters();
    notifier.setPrompts(positive: '1girl');
    final r3 = codexAddToPrompt(
      ref,
      const CodexEntry(
        id: 'e3',
        title: '纯角色',
        tags: '',
        characters: [CodexCharacter('char1', 'boy, glasses')],
      ),
    );
    expect(r3, (added: 1, dropped: 0));
    gen = container.read(generateProvider);
    expect(gen.sections, isEmpty);
    expect(gen.characters, hasLength(1));

    // 4. 非 NAI 模型:整段(含角色段)新建一个分区,不拆角色卡
    notifier.clearPositive();
    notifier.clearCharacters();
    notifier.setModel(animaModels.first);
    notifier.setPrompts(positive: '1girl');
    final r4 = codexAddToPrompt(
      ref,
      const CodexEntry(
        id: 'e4',
        title: 'Anima词条',
        tags: 'sunset',
        characters: [CodexCharacter('char1', 'girl, hat')],
      ),
    );
    expect(r4, (added: 0, dropped: 0));
    gen = container.read(generateProvider);
    expect(gen.prompt, '1girl');
    expect(gen.promptRaw, isEmpty);
    expect([for (final s in gen.sections) s.name], ['主体', 'Anima词条']);
    expect(gen.sections[1].positive, contains('sunset'));
    expect(gen.sections[1].positive, contains('girl, hat'));
    expect(gen.characters, isEmpty);

    await tester.pump(const Duration(seconds: 5));
  });
}
