import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/store/ui_prefs.dart';
import '../../editor/editor_models.dart' show outputOf;
import '../../inspiration/public_tags.dart';
import '../../inspiration/tag_editor_page.dart';
import '../../inspiration/tag_library.dart';
import '../../inspiration/tag_models.dart';
import '../../inspiration/widgets/char_pick_sheet.dart' show panelTagCats;
import '../generate_state.dart';
import '../models.dart' show PromptSection;
import 'common.dart';
import '../../../l10n/l10n.dart';

/// 这一格存进灵感库的词:实际出图的那份(停用的不算、折叠展开)。主体只存正向,
/// 卡上负面那行是整张卡的。
({String positive, String negative}) sectionSaveText(
  PromptSection s,
  String mainPrompt,
) => s.isMain
    ? (positive: mainPrompt.trim(), negative: '')
    : (positive: s.positive.trim(), negative: s.negative.trim());

String _cleanPiece(String s) =>
    s.trim().replaceAll(RegExp(r'^[,，\s]+|[,，\s]+$'), '');

/// 勾中的一格或多格合并后要存进灵感库的词:按行序拼接,去掉每段头尾多余逗号。
({String positive, String negative}) sectionsSaveText(
  List<PromptSection> sections,
  String mainPrompt,
) {
  if (sections.isEmpty) return (positive: '', negative: '');
  if (sections.length == 1) return sectionSaveText(sections.single, mainPrompt);
  final parts = [for (final s in sections) sectionSaveText(s, mainPrompt)];
  return (
    positive: [
      for (final p in parts) _cleanPiece(p.positive),
    ].where((x) => x.isNotEmpty).join(', '),
    negative: [
      for (final p in parts) _cleanPiece(p.negative),
    ].where((x) => x.isNotEmpty).join(', '),
  );
}

/// 存进灵感库时默认落的分类:画风格是画风;从灵感库条目加进来的落那条的分类;
/// 名字就叫「画风」「角色」「场景」或某个自定义类别名的落那一类;别的不猜。
TagCategory? sectionSaveCategory(
  PromptSection s,
  List<TagCategory> cats,
  Iterable<TagEntry> known,
) {
  if (s.artist) return TagCategory.artist;
  for (final e in known) {
    if (s.sources.contains(e.id) && cats.contains(e.category)) {
      return e.category;
    }
  }
  final name = s.name.trim();
  for (final c in cats) {
    if (tagCategoryDef(c).label == name) return c;
  }
  return null;
}

/// 自己起的分区名,存进灵感库时直接当条目名。主体、「分区 N」、分类名、
/// 法典(含改过的名字)、来源条目的名字这类默认名不算。
String? customSectionName(
  PromptSection s,
  List<TagCategory> cats,
  Iterable<TagEntry> known,
) {
  final name = s.name.trim();
  if (name.isEmpty ||
      name == '主体' ||
      name == '法典' ||
      name == codexTabLabel() ||
      RegExp(r'^分区 \d+$').hasMatch(name) ||
      kTagCategoryDefs.any((d) => d.label == name) ||
      cats.any((c) => tagCategoryDef(c).label == name) ||
      known.any((e) => s.sources.contains(e.id) && e.name.trim() == name)) {
    return null;
  }
  return name;
}

/// 库里同分类已有同样词的那条(逗号两边的空白不算)。
TagEntry? sameLibraryEntry(
  Iterable<TagEntry> entries,
  TagCategory category,
  String positive,
  String negative,
) {
  String norm(String s) => outputOf(s)
      .split(RegExp(r'[,，]'))
      .map((x) => x.trim())
      .where((x) => x.isNotEmpty)
      .join(',');
  final p = norm(positive), n = norm(negative);
  for (final e in entries) {
    if (e.category == category &&
        norm(e.positive) == p &&
        norm(e.negative) == n) {
      return e;
    }
  }
  return null;
}

/// 「存到灵感库」上次落的类别记在偏好里的这一格。
const _kLastPage = 'sectionSave';

/// 猜不出分类时落哪一类:上次存到的那类,没有就是第一类。
TagCategory _fallbackCategory(WidgetRef ref, List<TagCategory> cats) {
  final last = ref.read(uiPrefsProvider).lastPages[_kLastPage];
  final c = last == null ? null : tagCategoryByWebId(last);
  return c != null && cats.contains(c) ? c : cats.first;
}

/// 有词的格子都归同一类时落该类,否则不猜。
TagCategory? _sectionsSaveCategory(
  List<PromptSection> sections,
  List<TagCategory> cats,
  Iterable<TagEntry> known,
) {
  TagCategory? out;
  for (final s in sections) {
    final c = sectionSaveCategory(s, cats, known);
    if (c == null) return null;
    if (out != null && out != c) return null;
    out = c;
  }
  return out;
}

/// 只有一个有效格时沿用它的自起名,多格合并不沿用单格名字。
String? _sectionsCustomName(
  List<PromptSection> sections,
  List<TagCategory> cats,
  Iterable<TagEntry> known,
) => sections.length == 1
    ? customSectionName(sections.single, cats, known)
    : null;

/// 多选栏「存到灵感库」:勾中的一格或多格按行序合并正负向,进入灵感页的新建页,
/// 词、分类、画风编号都填好,封面、标签在那页补,存不存也由那页定。分类猜不出
/// 或多格分属不同类时落上次存到的那类,新建页标题可点换类别。同分类里已有
/// 一样的词就不新建,提示是哪一条。进了新建页(或碰到已有的)返回 true,
/// 调用方据此退出多选。
Future<bool> saveSectionsToLibrary(
  BuildContext anchor,
  WidgetRef ref,
  List<PromptSection> sections,
) async {
  final mainPrompt = ref.read(generateProvider).prompt;
  final text = sectionsSaveText(sections, mainPrompt);
  if (text.positive.isEmpty) return false;
  final lib = await ref.read(tagLibraryProvider.future);
  if (!anchor.mounted) return false;
  final cats = panelTagCats(lib);
  if (cats.isEmpty) return false;
  final known = _knownEntries(ref, lib);
  final effective = [
    for (final s in sections)
      if (sectionSaveText(s, mainPrompt) case final t
          when t.positive.isNotEmpty || t.negative.isNotEmpty)
        s,
  ];
  final cat =
      _sectionsSaveCategory(effective, cats, known) ??
      _fallbackCategory(ref, cats);
  // 调用方随后退出多选,这颗钮就没了:导航先拿在手里
  final nav = Navigator.of(anchor);
  if (sameLibraryEntry(lib.entries, cat, text.positive, text.negative)
      case final e?) {
    hintSnack(
      anchor,
      anchor.l10n.inspirationAlreadyHas(e.name),
      actionLabel: anchor.l10n.edit,
      onAction: () =>
          nav.push(sharedAxisRoute(TagEditorPage(cat: e.category, edit: e))),
    );
    return true;
  }
  final code = cat == TagCategory.artist
      ? suggestArtistCode(_artistNames(ref, lib))
      : null;
  unawaited(
    nav.push(
      sharedAxisRoute(
        TagEditorPage(
          cat: cat,
          draft: (
            name: _sectionsCustomName(effective, cats, known) ?? code ?? '',
            positive: text.positive,
            negative: text.negative,
            tags: const [],
          ),
          categories: cats,
          lastPageKey: _kLastPage,
        ),
      ),
    ),
  );
  return true;
}

/// 分区来源条目(按 id 认分类和默认名):本地库和公共库。
List<TagEntry> _knownEntries(WidgetRef ref, TagLibraryState lib) => [
  ...lib.entries,
  ...?ref.read(publicTagsProvider(TagCategory.character)).value,
  ...?ref.read(publicTagsProvider(TagCategory.artist)).value,
];

/// 画风编号要避开的名字:本地和公共库(公共库没拉到就只看本地,同新建页的「编号」)。
Set<String> _artistNames(WidgetRef ref, TagLibraryState lib) => {
  for (final e in lib.of(TagCategory.artist)) e.name,
  for (final e
      in ref.read(publicTagsProvider(TagCategory.artist)).value ??
          const <TagEntry>[])
    e.name,
};
