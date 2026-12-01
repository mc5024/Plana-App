import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ui/app_modals.dart';
import '../../../core/store/ui_prefs.dart';
import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../fixed_tags/fixed_tags.dart';
import '../../fixed_tags/fixed_tags_page.dart';
import '../../../core/util/prompt_convert.dart';
import '../../../core/util/nai_tokenizer.dart';
import '../../editor/editor_models.dart'
    show outputOf, parseFolds, pickEditorText;
import '../../editor/editor_page.dart';
import '../../inspiration/codex/codex_favorites.dart' show CodexFavorite;
import '../../inspiration/codex/codex_models.dart' show CodexMeta, CodexType;
import '../../inspiration/codex/codex_providers.dart' show codexIndexProvider;
import '../../inspiration/codex/codex_sheets.dart' show codexAddToPrompt;
import '../../inspiration/tag_models.dart' show TagCategory, TagEntry;
import '../../inspiration/widgets/char_pick_sheet.dart'
    show showLibraryPickSheet;
import '../canvas_state.dart';
import '../generate_state.dart';
import '../models.dart' show PromptSection, maxCharactersOf, tokenLimitOf;
import '../prompt_presets.dart';
import '../prompt_sections.dart';
import '../style_recipes.dart';
import 'common.dart';
import 'section_card.dart';
import 'section_save.dart';
import '../../../l10n/l10n.dart';
import '../display_names.dart';

/// 提示词卡:正/负面可独立展开,分区支持多选、排序及批量操作。
/// 卡头保留固定词库和下划线替换入口。
///
/// 没分区时正文是两行段落预览;分了区就一格一行,操作照角色卡:点行编辑这一格、
/// 点名字改名、⏻ 停用、删除(可撤销)。
/// 主体那一行就是原来的主提示词,停用 / 删除只管它的正向(负面那行是整张卡的)。
/// 长按一格进多选:点行是勾选,拖左边的把手调顺序(顺序即拼接顺序);卡头换成
/// 选择栏:退出、已选几格,停用 / 删除 / 存到灵感库 / 合并。
class PromptCard extends ConsumerStatefulWidget {
  const PromptCard({super.key});

  @override
  ConsumerState<PromptCard> createState() => _PromptCardState();
}

class _PromptCardState extends ConsumerState<PromptCard> {
  bool _positiveExpanded = true;
  bool _negativeExpanded = false;

  /// 多选态(长按一格进,点卡头的退出或做完一次合并 / 删除 / 存就退)。
  bool _selecting = false;

  /// 勾了哪几格(分区 id,主体是 [kMainSectionId])。
  final _picked = <String>{};

  void _exitSelect() => setState(() {
    _selecting = false;
    _picked.clear();
  });

  /// 进多选,勾上 [id] 那一格。
  void _enterSelect(String id) => setState(() {
    _selecting = true;
    _picked
      ..clear()
      ..add(id);
  });

  void _togglePick(String id) => setState(
    () => _picked.contains(id) ? _picked.remove(id) : _picked.add(id),
  );

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(generateProvider);
    final notifier = ref.read(generateProvider.notifier);
    final scheme = context.scheme;
    final sections = withMainRow(state.sections, state.prompt);
    // 切了画布就退出多选:勾的是那张画布的格子
    ref.listen(
      canvasWorkspaceProvider.select((w) => w.activeId),
      (_, _) => _exitSelect(),
    );
    final selecting = _selecting && sections.isNotEmpty;
    // web totalTokenCount 口径:主串 + 启用分区 + 启用角色串 + 激活预设(都实际
    // 参与生成)。角色串取 countedCharactersProvider —— 模块不可见(anima 等)
    // 时为空,不然会出现「切到 anima 计数凭空变大」的幽灵。
    final tok = ref.watch(naiTokenizerProvider).value;
    final preset = ref.watch(activePromptPresetProvider);
    final chars = ref.watch(countedCharactersProvider);
    final fixed = ref.watch(fixedTagsProvider);
    // NSFW 开关拼的那个 tag 也实际发出去,一起算(同 _applyPreset 的拼法)
    final promptForCount = withNsfwTag(
      fixed.apply(
        mainEnabled(sections) ? state.prompt : '',
        FixedTagSide.positive,
      ),
      on: state.nsfw,
      preset: preset,
    );
    final negativeForCount = fixed.apply(
      state.negativePrompt,
      FixedTagSide.negative,
    );
    final promptTokens = totalPromptTokens(
      tok,
      main: promptForCount,
      parts: [
        ...sectionTexts(sections, positive: true),
        for (final c in chars) c.positive,
      ],
      preset: preset?.positive ?? '',
    );
    final negTokens = totalPromptTokens(
      tok,
      main: negativeForCount,
      parts: [
        ...sectionTexts(sections, positive: false),
        for (final c in chars) c.negative,
      ],
      preset: preset?.negative ?? '',
    );
    // 上限按当前模型取(NAI 5 抬到 703/1471,其余 512),读数与编辑器顶栏同源。
    final limit = tokenLimitOf(state.params.model);
    final over = promptTokens > limit;
    final ratio = (promptTokens / limit).clamp(0.0, 1.0);
    final barColor = over ? scheme.error : scheme.primary;
    // 窄屏只收紧公共圆形按钮尺寸,与角色卡头同一口径。
    final actionSize = MediaQuery.sizeOf(context).width < 350 ? 32.0 : 36.0;
    // 卡头四颗圆按钮各自可藏(生成设置里开关,见 UiPrefs.cardLibrary)
    final btn = ref.watch(
      uiPrefsProvider.select(
        (p) => (
          library: p.cardLibrary,
          fixed: p.cardFixedTags,
          underscore: p.cardUnderscore,
          section: p.cardAddSection,
        ),
      ),
    );

    // 提示词卡常开,圆角和展开态的折叠卡一致
    return Lifted(
      radius: BorderRadius.circular(SectionCard.expandedRadius),
      child: Material(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(SectionCard.expandedRadius),
        clipBehavior: Clip.antiAlias,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(selecting ? 9 : 15, 8, 13, 4),
              child: selecting
                  ? _selectHeader(context, sections, state.prompt, actionSize)
                  : Row(
                      children: [
                        const SkinIcon(Icons.subject),
                        const SizedBox(width: 9),
                        // 标题与读数共用动作按钮之外的剩余宽度(同 SectionCard:标题吃
                        // 省略号,右侧点击区保持完整)。合起来后卡头按钮变多(清空 /
                        // 灵感库 / 固定词库 / 下划线 / 添加分区 / chevron),369dp 窄屏与
                        // 平板左栏(约 340dp)放不下时,读数整组按比例缩小。
                        Expanded(
                          child: Row(
                            children: [
                              Flexible(
                                child: Text(
                                  context.l10n.prompt,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: context.texts.bodyLarge!.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 9),
                              Flexible(
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.centerLeft,
                                  child: Row(
                                    children: [
                                      Text(
                                        '$promptTokens',
                                        style:
                                            mono(
                                              context,
                                              size: 12,
                                              weight: FontWeight.w700,
                                            ).copyWith(
                                              color: over
                                                  ? scheme.error
                                                  : scheme.onSurface,
                                            ),
                                      ),
                                      Text(
                                        ' / $limit',
                                        style: mono(
                                          context,
                                          size: 12,
                                          weight: FontWeight.w500,
                                        ).copyWith(color: scheme.outline),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        // 没东西可清就不给(同角色卡:没有角色时不出清空)
                        if (state.prompt.trim().isNotEmpty ||
                            sections.isNotEmpty) ...[
                          RoundIconBtn(
                            Icons.delete_sweep_outlined,
                            size: actionSize,
                            tooltip: sections.isEmpty
                                ? context.l10n.clearPositivePrompt
                                : context.l10n.clearPromptAndSections,
                            color: scheme.onSurfaceVariant,
                            onTap: () => _clearPositive(context, ref),
                          ),
                          const SizedBox(width: 6),
                        ],
                        // 与角色卡头「角色库」同一枚图标、同一个位置
                        if (btn.library) ...[
                          RoundIconBtn(
                            Icons.grid_view,
                            size: actionSize,
                            tooltip: context.l10n.inspirationLibrary,
                            color: scheme.onSurfaceVariant,
                            onTap: () => _importFromLibrary(context, ref),
                          ),
                          const SizedBox(width: 6),
                        ],
                        // 与「灵感库」并列的固定词库入口(本地功能)
                        if (btn.fixed) ...[
                          RoundIconBtn(
                            Icons.push_pin_outlined,
                            size: actionSize,
                            tooltip: '固定词库',
                            color: scheme.onSurfaceVariant,
                            onTap: () => Navigator.of(
                              context,
                            ).push(sharedAxisRoute(const FixedTagsPage())),
                          ),
                          const SizedBox(width: 6),
                        ],
                        if (btn.underscore) ...[
                          RoundIconBtn(
                            Icons.space_bar_outlined,
                            size: actionSize,
                            tooltip: '下划线替换为空格',
                            color: scheme.onSurfaceVariant,
                            onTap: () {
                              final oldPositive = state.prompt;
                              final oldNegative = state.negativePrompt;
                              final positive = replacePromptUnderscores(
                                oldPositive,
                              );
                              final negative = replacePromptUnderscores(
                                oldNegative,
                              );
                              if (positive == oldPositive &&
                                  negative == oldNegative) {
                                return;
                              }
                              final count =
                                  '_'.allMatches(oldPositive).length +
                                  '_'.allMatches(oldNegative).length;
                              notifier.setPrompts(
                                positive: positive,
                                negative: negative,
                              );
                              hintSnack(
                                context,
                                '已将 $count 个下划线替换为空格',
                                icon: Icons.space_bar_outlined,
                                actionLabel: context.l10n.undo,
                                onAction: () => notifier.setPrompts(
                                  positive: oldPositive,
                                  negative: oldNegative,
                                ),
                              );
                            },
                          ),
                          const SizedBox(width: 6),
                        ],
                        if (btn.section) ...[
                          RoundIconBtn(
                            Icons.add,
                            size: actionSize,
                            tooltip: context.l10n.addSection,
                            onTap: notifier.addSection,
                          ),
                          const SizedBox(width: 6),
                        ],
                        Tooltip(
                          message: _positiveExpanded ? '收起正面提示词' : '展开正面提示词',
                          child: InkResponse(
                            key: const ValueKey('positive_expand_button'),
                            radius: 22,
                            onTap: () => setState(
                              () => _positiveExpanded = !_positiveExpanded,
                            ),
                            child: SizedBox.square(
                              dimension: 36,
                              child: AnimatedRotation(
                                turns: _positiveExpanded ? .5 : 0,
                                duration: Motion.medium,
                                curve: Motion.emphasized,
                                child: Icon(
                                  Icons.expand_more,
                                  size: 22,
                                  color: scheme.outline,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
            // token 用量进度条
            Padding(
              padding: const EdgeInsets.fromLTRB(15, 0, 15, 2),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: TweenAnimationBuilder<double>(
                  tween: Tween(begin: ratio, end: ratio),
                  duration: Motion.medium,
                  builder: (_, v, _) => LinearProgressIndicator(
                    value: v,
                    minHeight: 3,
                    backgroundColor: scheme.surfaceContainerHighest,
                    color: barColor,
                  ),
                ),
              ),
            ),
            // 正面正文:没分区是两行段落预览,分了区就一格一行。
            ExpandBody(
              expanded: _positiveExpanded,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // 段落预览 / 分区行切换与增删分区时,高度平滑过渡
                  AnimatedSize(
                    duration: Motion.medium,
                    curve: Motion.emphasized,
                    alignment: Alignment.topCenter,
                    child: sections.isEmpty
                        ? InkWell(
                            onTap: () => _openEditor(context, positive: true),
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(
                                15,
                                12,
                                15,
                                10,
                              ),
                              child: Text(
                                state.prompt.isEmpty
                                    ? context.l10n.tapToEditPositive
                                    : state.prompt,
                                style: context.texts.bodyLarge!.copyWith(
                                  height: 1.5,
                                  color: state.prompt.isEmpty
                                      ? scheme.outline
                                      : scheme.onSurface,
                                ),
                              ),
                            ),
                          )
                        : Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: _SectionRows(
                              selecting: selecting,
                              picked: _picked,
                              onToggle: _togglePick,
                              onHold: _enterSelect,
                            ),
                          ),
                  ),
                ],
              ),
            ),
            // 负面标题与正面展开体同级,收起正面时仍可独立操作。
            Padding(
              padding: const EdgeInsets.fromLTRB(15, 6, 9, 0),
              child: Row(
                children: [
                  Icon(Icons.block, size: 17, color: scheme.error),
                  const SizedBox(width: 8),
                  Expanded(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => _openEditor(context, positive: false),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Text(
                          // 收起时只报前 3 个 tag 与 +N 溢出,展开才给全文
                          _negativeExpanded
                              ? (state.negativePrompt.isEmpty
                                    ? context.l10n.tapToEditNegative
                                    : state.negativePrompt)
                              : switch (negativePreview(state.negativePrompt)) {
                                  '' => context.l10n.tapToEditNegative,
                                  final s => s,
                                },
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.texts.bodyMedium!.copyWith(
                            color: scheme.error,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '$negTokens',
                    style: mono(
                      context,
                      size: 13,
                      weight: FontWeight.w500,
                    ).copyWith(color: scheme.outline),
                  ),
                  const SizedBox(width: 2),
                  Tooltip(
                    message: _negativeExpanded ? '收起负面提示词' : '展开负面提示词',
                    child: InkResponse(
                      key: const ValueKey('negative_expand_button'),
                      radius: 20,
                      onTap: () => setState(
                        () => _negativeExpanded = !_negativeExpanded,
                      ),
                      child: SizedBox.square(
                        dimension: 36,
                        child: AnimatedRotation(
                          turns: _negativeExpanded ? .5 : 0,
                          duration: Motion.medium,
                          curve: Motion.emphasized,
                          child: Icon(
                            Icons.expand_more,
                            size: 21,
                            color: scheme.outline,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            ExpandBody(
              expanded: _negativeExpanded,
              child: InkWell(
                onTap: () => _openEditor(context, positive: false),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(15, 2, 15, 14),
                  child: Text(
                    state.negativePrompt.isEmpty
                        ? context.l10n.tapToEditNegative
                        : state.negativePrompt,
                    style: context.texts.bodyMedium!.copyWith(
                      height: 1.5,
                      color: scheme.error,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 多选态的卡头:左边退出 + 已选几格,右边停用 / 删除 / 存到灵感库 / 合并,
  /// 还是卡头那排圆钮。合并至少勾两格,存要勾的格里有不空的;用不了的灰着。
  Widget _selectHeader(
    BuildContext context,
    List<PromptSection> sections,
    String mainPrompt,
    double size,
  ) {
    final scheme = context.scheme;
    final notifier = ref.read(generateProvider.notifier);
    final picked = [
      for (final s in sections)
        if (_picked.contains(s.id)) s,
    ];
    final rows = picked;
    final anyOn = rows.any((s) => s.enabled);
    final canMerge = picked.length >= 2;
    final canSave = picked.any(
      (s) => sectionSaveText(s, mainPrompt).positive.isNotEmpty,
    );
    return Row(
      children: [
        RoundIconBtn(
          Icons.close,
          size: size,
          tooltip: context.l10n.exitMultiSelect,
          color: scheme.onSurfaceVariant,
          onTap: _exitSelect,
        ),
        const SizedBox(width: 9),
        Text(
          context.l10n.selectedCount(picked.length),
          style: context.texts.bodyLarge!.copyWith(fontWeight: FontWeight.w600),
        ),
        const Spacer(),
        RoundIconBtn(
          Icons.power_settings_new,
          size: size,
          tooltip: rows.isEmpty || anyOn
              ? context.l10n.disable
              : context.l10n.enable,
          color: rows.isEmpty ? scheme.outline : scheme.primary,
          onTap: rows.isEmpty
              ? null
              : () => notifier.setSectionsEnabled({
                  for (final s in rows) s.id,
                }, !anyOn),
        ),
        const SizedBox(width: 6),
        RoundIconBtn(
          Icons.delete_outline,
          size: size,
          tooltip: context.l10n.delete,
          color: rows.isEmpty ? scheme.outline : scheme.error,
          onTap: rows.isEmpty ? null : () => _deletePicked(context, rows),
        ),
        const SizedBox(width: 6),
        RoundIconBtn(
          Icons.save_outlined,
          size: size,
          tooltip: context.l10n.saveToInspiration,
          color: canSave ? scheme.primary : scheme.outline,
          onTap: !canSave
              ? null
              : picked.length == 1
              ? () => _savePicked(context, picked.single)
              : () => _savePickedAll(context, picked),
        ),
        const SizedBox(width: 6),
        // 合并是这一栏的正事:勾够两格就填主色
        Tooltip(
          message: context.l10n.merge,
          child: Material(
            color: canMerge ? scheme.primary : scheme.surfaceContainerHigh,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: canMerge ? () => _mergePicked(context, picked) : null,
              child: SizedBox(
                width: size,
                height: size,
                child: Icon(
                  Icons.call_merge,
                  size: 20,
                  color: canMerge ? scheme.onPrimary : scheme.outline,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 删掉勾的几格,提示条给撤销:整列分区放回,勾了主体还把它的正向放回,
  /// 还给删除时那张画布。
  void _deletePicked(BuildContext context, List<PromptSection> rows) {
    final s = ref.read(generateProvider);
    final old = (prompt: s.prompt, raw: s.promptRaw, sections: s.sections);
    final canvases = ref.read(canvasWorkspaceProvider.notifier);
    final canvasId = ref.read(canvasWorkspaceProvider).activeId;
    ref.read(generateProvider.notifier).removeSections({
      for (final s in rows) s.id,
    });
    _exitSelect();
    hintSnack(
      context,
      context.l10n.sectionsDeleted(rows.length),
      icon: Icons.delete_outline,
      actionLabel: context.l10n.undo,
      onAction: () => canvases.updatePrompts(
        canvasId,
        (p) => p.copyWith(
          prompt: old.prompt,
          promptRaw: old.raw,
          sections: old.sections,
        ),
      ),
    );
  }

  /// 合并勾的几格(见 mergeSectionsIn),提示条给撤销:主体的词和整列分区放回。
  void _mergePicked(BuildContext context, List<PromptSection> rows) {
    final s = ref.read(generateProvider);
    final old = (
      prompt: s.prompt,
      raw: s.promptRaw,
      neg: s.negativePrompt,
      negRaw: s.negativePromptRaw,
      sections: s.sections,
    );
    final canvases = ref.read(canvasWorkspaceProvider.notifier);
    final canvasId = ref.read(canvasWorkspaceProvider).activeId;
    final into = ref.read(generateProvider.notifier).mergeSections({
      for (final x in rows) x.id,
    });
    if (into == null) return;
    _exitSelect();
    hintSnack(
      context,
      context.l10n.mergedInto(sectionDisplayName(context.l10n, into.name)),
      icon: Icons.call_merge,
      actionLabel: context.l10n.undo,
      onAction: () => canvases.updatePrompts(
        canvasId,
        (p) => p.copyWith(
          prompt: old.prompt,
          promptRaw: old.raw,
          negativePrompt: old.neg,
          negativePromptRaw: old.negRaw,
          sections: old.sections,
        ),
      ),
    );
  }

  /// 勾的那一格进灵感页的新建页(见 saveSectionToLibrary),进了就退出多选。
  Future<void> _savePicked(BuildContext anchor, PromptSection section) async {
    if (await saveSectionToLibrary(anchor, ref, section) && mounted) {
      _exitSelect();
    }
  }

  /// 勾了几格:每格直接存成一条(见 saveSectionsToLibrary),存完退出多选。
  Future<void> _savePickedAll(
    BuildContext context,
    List<PromptSection> rows,
  ) async {
    final r = await saveSectionsToLibrary(ref, rows);
    if (!mounted || !context.mounted) return;
    _exitSelect();
    hintSnack(
      context,
      r.saved == 0
          ? context.l10n.inspirationAllExist
          : r.skipped > 0
          ? context.l10n.inspirationSavedSkipped(r.saved, r.skipped)
          : context.l10n.inspirationSaved(r.saved),
      icon: Icons.check_circle_outline,
    );
  }

  void _openEditor(BuildContext context, {required bool positive}) {
    Navigator.of(context).push(sharedAxisRoute(EditorPage(positive: positive)));
  }

  /// 清空:主体的正向清空,分区整列清掉,主体的负面留着。撤销条挂几秒,
  /// 期间切了画布也要还给清空的那张。
  void _clearPositive(BuildContext context, WidgetRef ref) {
    final s = ref.read(generateProvider);
    final old = (prompt: s.prompt, raw: s.promptRaw, sections: s.sections);
    if (old.prompt.isEmpty && old.sections.isEmpty) return;
    final canvases = ref.read(canvasWorkspaceProvider.notifier);
    final canvasId = ref.read(canvasWorkspaceProvider).activeId;
    ref.read(generateProvider.notifier).clearPositive();
    final oldIds = {for (final x in old.sections) x.id};
    hintSnack(
      context,
      old.sections.isEmpty
          ? context.l10n.clearedPositivePrompt
          : context.l10n.clearedPromptAndSections,
      icon: Icons.delete_sweep_outlined,
      actionLabel: context.l10n.undo,
      onAction: () => canvases.updatePrompts(
        canvasId,
        (p) => p.copyWith(
          prompt: old.prompt,
          promptRaw: old.raw,
          // 分区原样放回;撤销条挂着这几秒里新加的格子接在后面
          sections: old.sections.isEmpty
              ? null
              : normalizeSections([
                  ...old.sections,
                  for (final x in p.sections)
                    if (!x.isMain && !oldIds.contains(x.id)) x,
                ]),
        ),
      ),
    );
  }

  /// 卡头「灵感库」:角色、画风、场景与法典收藏都能挑。选完每条自成一格、
  /// 不折叠,格子名是条目名(角色也进分区,角色卡有自己的选择器),按勾选顺序
  /// 接在最后;法典收藏同法典页的「使用」(角色段照旧拆成角色卡),画师串词典
  /// 里收的算画风。
  Future<void> _importFromLibrary(BuildContext context, WidgetRef ref) async {
    final canvasId = ref.read(canvasWorkspaceProvider).activeId;
    final picks = await showLibraryPickSheet(context);
    if (picks == null || !context.mounted) return;
    // 面板是模态的,开着时切不了画布;真切了(不该发生)就不写,免得写错地方
    if (ref.read(canvasWorkspaceProvider).activeId != canvasId) return;
    final index = ref.read(codexIndexProvider).value ?? const <CodexMeta>[];
    bool artistString(CodexFavorite f) =>
        f.entry.tags.trim().isNotEmpty &&
        index.any((m) => m.id == f.codexId && m.type == CodexType.string);
    // 一条一条按勾选顺序加:新格子都接在最后,顺序就是勾的先后
    final notifier = ref.read(generateProvider.notifier);
    var dropped = 0;
    for (final p in picks) {
      final t = p.tag, f = p.codex;
      if (t != null) {
        notifier.addEntrySections([t.entry]);
      } else if (f != null && artistString(f)) {
        notifier.addEntrySections([
          TagEntry(
            id: 'codex_${f.entry.id}',
            category: TagCategory.artist,
            name: f.entry.title,
            positive: f.entry.tags,
          ),
        ]);
      } else if (f != null) {
        dropped += codexAddToPrompt(ref, f.entry, asSection: true).dropped;
      }
    }
    if (dropped > 0) {
      final cap = maxCharactersOf(ref.read(generateProvider).params.model);
      hintSnack(
        context,
        context.l10n.charactersFull(cap, dropped),
        icon: Icons.block_outlined,
      );
    }
    // 带推荐参数、且对得上当前模型的,弹窗问套不套(点了才写,不切模型)
    final artists = [
      for (final p in picks)
        if (p.tag?.entry.category == TagCategory.artist) p.tag!.entry,
    ];
    if (artists.isNotEmpty && context.mounted) {
      await offerStyleRecipe(context, ref, artists, canvasId: canvasId);
    }
  }
}

/// 分了区之后的正文:一格一行,长按一格进多选。多选态下点行是勾选,拖左边的
/// 把手排序。
class _SectionRows extends ConsumerWidget {
  const _SectionRows({
    required this.selecting,
    required this.picked,
    required this.onToggle,
    required this.onHold,
  });

  final bool selecting;
  final Set<String> picked;
  final ValueChanged<String> onToggle;

  /// 长按一格(多选态之外)。
  final ValueChanged<String> onHold;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(generateProvider);
    final notifier = ref.read(generateProvider.notifier);
    final tok = ref.watch(naiTokenizerProvider).value;
    final sections = withMainRow(state.sections, state.prompt);
    var k = 0; // 非主体分区的序号,改名留空时的默认名用
    return ReorderableListView(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      // 长按留给进多选,排序只走多选态每行左边的把手
      buildDefaultDragHandles: false,
      proxyDecorator: _rowDragProxy,
      onReorderStart: dragStartHaptic,
      onReorderEnd: dragEndHaptic,
      onReorderItem: notifier.reorderSections,
      children: [
        for (final (i, s) in sections.indexed)
          _SectionRow(
            key: ValueKey('sec${s.id}'),
            index: i,
            section: s,
            fallbackName: s.isMain
                ? '主体'
                : s.artist
                ? '画风'
                : '分区 ${++k}',
            draft: s.isMain
                ? pickEditorText(state.promptRaw, state.prompt)
                : pickEditorText(s.positiveRaw, s.positive),
            tokens: totalPromptTokens(
              tok,
              main: s.isMain ? state.prompt : s.positive,
            ),
            negTokens: totalPromptTokens(
              tok,
              main: s.isMain ? state.negativePrompt : s.negative,
            ),
            selecting: selecting,
            picked: picked.contains(s.id),
            onToggle: () => onToggle(s.id),
            onHold: () => onHold(s.id),
          ),
      ],
    );
  }
}

/// 拖起来的那一行垫一层底色,不然半透明地叠在别的行上。
Widget _rowDragProxy(Widget child, int index, Animation<double> animation) =>
    AnimatedBuilder(
      animation: animation,
      child: child,
      builder: (context, child) {
        final t = Curves.easeOut.transform(animation.value);
        return Transform.scale(
          scale: 1 + .03 * t,
          child: Material(
            color: context.scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(10),
            clipBehavior: Clip.antiAlias,
            child: child,
          ),
        );
      },
    );

class _SectionRow extends ConsumerWidget {
  const _SectionRow({
    super.key,
    required this.index,
    required this.section,
    required this.fallbackName,
    required this.draft,
    required this.tokens,
    required this.negTokens,
    this.selecting = false,
    this.picked = false,
    this.onToggle,
    this.onHold,
  });

  /// 多选态:点行 / 点名字都是勾选,行尾换成勾选圈,左边多出移动把手。
  final bool selecting;
  final bool picked;
  final VoidCallback? onToggle;

  /// 在列表里的位置(把手拖动用)。
  final int index;

  /// 长按这一行(多选态之外)。
  final VoidCallback? onHold;

  final PromptSection section;

  /// 改名留空时回落的名字。
  final String fallbackName;

  /// 这一格的编辑器草稿(折叠在预览里显示成名字)。
  final String draft;
  final int tokens;
  final int negTokens;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(generateProvider.notifier);
    final scheme = context.scheme;
    final s = section;
    // 停用只弱化内容,操作按钮保持可用(同角色卡)
    final on = s.enabled;
    // 与角色卡的开关 / 删除同一尺寸(窄屏同样收到 32)
    final btnSize = MediaQuery.sizeOf(context).width < 350 ? 32.0 : 36.0;
    final countStyle = mono(
      context,
      size: 12,
      weight: FontWeight.w500,
    ).copyWith(color: scheme.outline, height: 1.25);
    return InkWell(
      onLongPress: selecting ? null : onHold,
      onTap: selecting
          ? onToggle
          : () => Navigator.of(context).push(
              sharedAxisRoute(
                EditorPage(positive: true, sectionId: s.isMain ? null : s.id),
              ),
            ),
      child: Padding(
        padding: EdgeInsets.fromLTRB(selecting ? 0 : 15, 4, 13, 4),
        // 卡片展开时预览按整段换行显示(没分区时那段正文也是全文),名字、
        // 读数和按钮都对齐第一行 —— 只有一行时和原来居中一个样
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (selecting)
              // 按下就能拖;把手连同左边距一起算,图标和卡头的退出钮对齐
              ReorderableDragStartListener(
                index: index,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(15, 0, 8, 0),
                  child: SizedBox(
                    width: 24,
                    height: btnSize,
                    child: Icon(
                      Icons.drag_indicator,
                      size: 20,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            SizedBox(
              height: btnSize,
              child: Center(
                child: _NameChip(
                  name: sectionDisplayName(context.l10n, s.name),
                  enabled: on,
                  onTap: selecting
                      ? onToggle!
                      : () => _rename(context, notifier),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Padding(
                // 一行字的行高垫到按钮高度,首行和名字、按钮同一条中线
                padding: EdgeInsets.symmetric(
                  vertical: math.max(0, (btnSize - _previewLineHeight) / 2),
                ),
                child: _Preview(draft: draft, enabled: on),
              ),
            ),
            const SizedBox(width: 8),
            // 上正向、下负面
            Container(
              width: 30,
              height: btnSize,
              alignment: Alignment.centerRight,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text('$tokens', style: countStyle),
                  Text(
                    '$negTokens',
                    style: countStyle.copyWith(color: scheme.error),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            if (selecting)
              // 勾选圈放在删除钮那一格,和卡头最右那颗对齐
              SizedBox(
                width: btnSize,
                height: btnSize,
                child: Center(child: _PickDot(picked: picked)),
              )
            else ...[
              RoundIconBtn(
                Icons.power_settings_new,
                size: btnSize,
                color: on ? scheme.primary : scheme.outline,
                tooltip: on
                    ? context.l10n.disableKeepConfig
                    : context.l10n.enable,
                onTap: () => notifier.updateSection(s.id, enabled: !on),
              ),
              const SizedBox(width: 6),
              RoundIconBtn(
                Icons.delete_outline,
                size: btnSize,
                color: scheme.error,
                tooltip: context.l10n.deleteSection,
                onTap: () => _remove(context, ref),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 点名字改名,同角色卡:留空 = 回到默认名。默认名存原文,框里显示译名。
  Future<void> _rename(BuildContext context, GenerateNotifier notifier) async {
    final l = context.l10n;
    final shown = sectionDisplayName(l, section.name);
    final ctrl = TextEditingController(text: shown);
    final name = await showAppDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.rename),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(
            isDense: true,
            hintText: sectionDisplayName(l, fallbackName),
          ),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, ctrl.text),
            child: Text(l.save),
          ),
        ],
      ),
    );
    if (name == null) return; // 取消
    final trimmed = name.trim();
    if (trimmed.isNotEmpty && trimmed == shown) return;
    notifier.updateSection(
      section.id,
      name: trimmed.isEmpty ? fallbackName : trimmed,
    );
  }

  /// 直接删,不弹确认;提示条给撤销,还回删除时那张画布的原位。删的是主体:
  /// 它的正向一并清空,撤销连正向一起放回。
  void _remove(BuildContext context, WidgetRef ref) {
    final canvases = ref.read(canvasWorkspaceProvider.notifier);
    final canvasId = ref.read(canvasWorkspaceProvider).activeId;
    final s = ref.read(generateProvider);
    final old = (prompt: s.prompt, raw: s.promptRaw);
    final r = ref.read(generateProvider.notifier).removeSection(section.id);
    if (r == null) return;
    hintSnack(
      context,
      context.l10n.deletedNamed(
        sectionDisplayName(context.l10n, r.section.name),
      ),
      icon: Icons.delete_outline,
      actionLabel: context.l10n.undo,
      onAction: () => canvases.updatePrompts(
        canvasId,
        (p) => p.sections.any((x) => x.id == r.section.id)
            ? p
            : p.copyWith(
                prompt: r.section.isMain ? old.prompt : null,
                promptRaw: r.section.isMain ? old.raw : null,
                sections: restoreSection(
                  p.sections,
                  r.section,
                  r.index,
                  main: r.main,
                ),
              ),
      ),
    );
  }
}

/// 多选态行尾的勾选圈。
class _PickDot extends StatelessWidget {
  const _PickDot({required this.picked});

  final bool picked;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return AnimatedContainer(
      duration: Motion.fast,
      width: 24,
      height: 24,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: picked ? scheme.primary : Colors.transparent,
        border: picked ? null : Border.all(color: scheme.outline, width: 1.5),
      ),
      child: picked
          ? Icon(Icons.check, size: 16, color: scheme.onPrimary)
          : null,
    );
  }
}

/// 分区名:填色小签,最多显示 6 个字,停用时改成描边、灰字。点它改名。
class _NameChip extends StatelessWidget {
  const _NameChip({
    required this.name,
    required this.enabled,
    required this.onTap,
  });

  final String name;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Material(
      color: enabled
          ? context.solidFill(scheme.primaryContainer)
          : Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(6),
        side: enabled
            ? BorderSide.none
            : BorderSide(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
          child: Text(
            name.characters.take(6).toString(),
            maxLines: 1,
            softWrap: false,
            style: context.texts.labelMedium!.copyWith(
              fontWeight: FontWeight.w600,
              color: enabled
                  ? context.onSolidFill(scheme.onPrimaryContainer)
                  : scheme.outline,
            ),
          ),
        ),
      ),
    );
  }
}

/// 一行预览:折叠(画师串等)显示成它的名字,其余照定稿写法。
/// 分区预览的行高(bodyMedium 14 × 1.43),行的对齐按它算。
const _previewLineHeight = 20.0;

class _Preview extends StatelessWidget {
  const _Preview({required this.draft, required this.enabled});

  final String draft;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    // 停用:字灰掉再加一道删除线,一眼看出这一格不进载荷
    final style = context.texts.bodyMedium!.copyWith(
      height: _previewLineHeight / 14,
      fontSize: 14,
      color: enabled ? scheme.onSurfaceVariant : scheme.outline,
      decoration: enabled ? null : TextDecoration.lineThrough,
      decorationColor: scheme.outline,
      decorationThickness: 2,
    );
    final pieces = previewPieces(draft);
    if (pieces.isEmpty) {
      return Text(
        context.l10n.tapToEdit,
        maxLines: 1,
        style: context.texts.bodyMedium!.copyWith(color: scheme.outline),
      );
    }
    final spans = <InlineSpan>[];
    for (var i = 0; i < pieces.length; i++) {
      final p = pieces[i];
      if (i > 0) {
        // 折叠签之间空一格就够,纯文本之间照写逗号
        final pill = p.fold || pieces[i - 1].fold;
        spans.add(TextSpan(text: pill ? ' ' : ', '));
      }
      spans.add(
        p.fold
            ? WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    p.text,
                    style: context.texts.labelMedium!.copyWith(
                      color: style.color,
                      decoration: style.decoration,
                      decorationColor: style.decorationColor,
                    ),
                  ),
                ),
              )
            : TextSpan(text: p.text),
      );
    }
    return Text.rich(TextSpan(children: spans), style: style);
  }
}

/// 预览片段:折叠只取名字,折叠之间的文字取定稿(禁用词剔掉)。
List<({String text, bool fold})> previewPieces(String draft) {
  String clean(String s) =>
      outputOf(s).replaceAll(RegExp(r'^[,，\s]+|[,，\s]+$'), '');
  final out = <({String text, bool fold})>[];
  var at = 0;
  for (final f in parseFolds(draft)) {
    final before = clean(draft.substring(at, f.start));
    if (before.isNotEmpty) out.add((text: before, fold: false));
    if (f.name.trim().isNotEmpty) out.add((text: f.name.trim(), fold: true));
    at = f.end;
  }
  final rest = clean(draft.substring(at));
  if (rest.isNotEmpty) out.add((text: rest, fold: false));
  return out;
}

/// 负面预览:前 3 个 tag + "+N" 溢出提示;没写返回空串。提示词卡与角色卡共用。
String negativePreview(String neg) {
  final tags = neg
      .split(',')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
  if (tags.isEmpty) return '';
  final shown = tags.take(3).join(', ');
  final extra = tags.length - 3;
  return extra > 0 ? '$shown +$extra' : shown;
}
