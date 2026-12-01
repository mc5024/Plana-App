import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/bot_session_store.dart';
import '../../core/net/backend_client.dart';
import '../../core/store/ui_prefs.dart';
import '../../core/theme/app_skin.dart';
import '../../core/theme/app_theme.dart';
import '../../core/ui/fast_scroll_handle.dart';
import '../../core/ui/lift_menu.dart';
import '../../core/ui/masonry_grid.dart';
import '../../core/ui/pinch_columns.dart';
import '../../core/ui/responsive_grid.dart';
import '../../core/ui/scroll_memory.dart';
import '../../core/ui/selection_bar.dart';
import '../editor/editor_models.dart' show draftOf, outputOf, pickEditorText;
import '../generate/canvas_state.dart';
import '../generate/gen_modules.dart';
import '../generate/generate_state.dart';
import '../generate/models.dart' show maxCharactersOf;
import '../generate/style_recipes.dart';
import '../generate/widgets/common.dart' show hintSnack, sharedAxisRoute;
import '../online_gallery/online_gallery_page.dart';
import '../shell/shell_state.dart';
import 'codex/codex_view.dart';
import 'artist_models.dart';
import 'public_tags.dart';
import 'tag_editor_page.dart';
import 'tag_library.dart';
import 'tag_models.dart';
import 'widgets/category_sheets.dart';
import 'widgets/category_tabs.dart';
import 'widgets/scope_seg_tabs.dart';
import 'widgets/tag_card.dart';
import 'widgets/tag_filter_chips.dart';
import 'widgets/tag_filter_sheet.dart';
import 'widgets/tag_sheets.dart';
import '../../core/util/haptics.dart';
import '../../l10n/l10n.dart';
import '../../core/ui/expressive/empty_art.dart';

/// 顶部各行统一的左右边距;行尾若是 IconButton,用 [_kIconEdge]
/// (减去按钮 8px 内衬)让图标视觉边与其他行对齐。
const _kEdge = 14.0;
const _kIconEdge = 6.0;

/// 网格分组:一个区头 + 该组条目(我的/收藏的/公共/各作者)。
/// 区头 null = 只有这一组、条数已在分段上,不再单起一行。
typedef _Group = ({Widget? header, List<TagEntry> items});

/// 网格卡片间距(骨架与真实网格共用,保证切换时不跳位)。
const _gap = 10.0;

/// 灵感页:web Tag 管理器的移动端形态(底部 tab 常驻页,非弹窗)。
/// 顶栏是分类页签,正文每个分类一页、左右滑切换;页里是搜索 + 我的/公共库
/// 分段 + 标签筛选 + 网格,底部操作条在外层。
class InspirationPage extends ConsumerStatefulWidget {
  const InspirationPage({super.key});

  @override
  ConsumerState<InspirationPage> createState() => _InspirationPageState();
}

class _InspirationPageState extends ConsumerState<InspirationPage>
    with AutomaticKeepAliveClientMixin {
  /// 当前页签的分类;在法典页时停在进法典之前那一类。
  TagCategory _cat = TagCategory.character;

  /// 当前在法典页。法典不属于 [TagCategory](无我的/公共库、无新建),
  /// 故独立成一个模式位。
  bool _codex = false;
  static const _kCodexSel = '__codex__';

  /// 当前在在线画廊页。它固定排在所有页签最右(不进类别管理,不能藏、不能挪),
  /// 和法典一样没有我的/公共库、新建与底栏。
  bool _gallery = false;
  static const _kGallerySel = '__gallery__';

  /// 上次停在在线画廊时记进偏好的值(与各分类 webId / 法典键并列)。
  static const _kGalleryLast = 'online_gallery';

  /// 每页一页的正文;顶栏页签跟着它的位置走。
  PageController? _pc;
  final _pagePos = ValueNotifier<double>(0);

  /// 每分类已选 id(我的/公共库两 scope 共用一套,对齐 web selectionMap)。
  final Map<TagCategory, Set<String>> _selected = {};

  /// 每分类当前停在哪个 scope(0 = 我的,1 = 公共库),底栏按它换动作。
  final Map<TagCategory, int> _scopes = {};

  /// 批量操作进行中(禁重入)。
  bool _busy = false;

  /// 上次停在哪一页记在偏好里的键。
  static const _kLastPage = 'inspiration';

  @override
  void initState() {
    super.initState();
    // 回到上次停的那一页
    final last = ref.read(uiPrefsProvider).lastPages[_kLastPage];
    if (last == _kGalleryLast) {
      _gallery = true;
    } else if (last == kCodexTabKey) {
      _codex = true;
    } else if (last != null) {
      _cat = tagCategoryByWebId(last) ?? TagCategory.character;
    }
  }

  @override
  void dispose() {
    _pc?.dispose();
    _pagePos.dispose();
    super.dispose();
  }

  @override
  bool get wantKeepAlive => true;

  TagCategoryDef get _def => tagCategoryDef(_cat);

  Set<String> _selOf(TagCategory c) => _selected[c] ??= {};

  Set<String> get _sel => _selOf(_cat);

  void _toggle(TagCategory c, TagEntry e) {
    // 角色分类的单次可选数 = 角色卡槽位,跟当前模型走(NAI 5 是 20);
    // 其余分类仍用注册表里的静态上限。
    final cap = c == TagCategory.character
        ? maxCharactersOf(ref.read(generateProvider).params.model)
        : tagCategoryDef(c).maxSelectable;
    final sel = _selOf(c);
    setState(() {
      if (sel.contains(e.id)) {
        sel.remove(e.id);
      } else if (sel.length < cap) {
        sel.add(e.id);
      } else {
        hintSnack(
          context,
          context.l10n.maxSelectN(cap),
          icon: Icons.block_outlined,
        );
      }
    });
  }

  void _onScope(TagCategory c, int i) {
    if (_scopes[c] == i) return;
    setState(() => _scopes[c] = i);
  }

  // ---- 回填(语义对齐 web;app 编辑器无芯片协议,按约定插裸内容) ----

  List<TagEntry> _resolveSelected(TagLibraryState lib) {
    final uid = ref.read(botSessionProvider).value?.botUserId;
    final pub = ref.read(publicTagsProvider(_cat)).value;
    final byId = {
      for (final e in mergeMineTags(lib.of(_cat), uid, pub)) e.id: e,
    };
    if (pub != null) {
      for (final e in pub) {
        byId.putIfAbsent(e.id, () => e);
      }
    }
    return [
      for (final id in _sel)
        if (byId[id] case final TagEntry e) e,
    ];
  }

  Future<void> _afterConfirm(
    List<TagEntry> used,
    String message, {
    void Function()? onUndo,
  }) async {
    // 写进的是此刻的当前画布,提示条里的「套用」也按它回写
    final canvasId = ref.read(canvasWorkspaceProvider).activeId;
    await ref.read(tagLibraryProvider.notifier).markUsed(_cat, [
      for (final e in used) e.id,
    ]);
    // 公共画师串使用计数上报(fire-and-forget)
    if (_cat == TagCategory.artist) {
      final session = ref.read(botSessionProvider).value;
      if (session != null) {
        final client = ref.read(backendClientProvider);
        for (final e in used) {
          if (e.id.startsWith('pub_') && e.publicId != null) {
            unawaited(client.reportArtistUse(session.sessionId, e.publicId!));
          }
        }
      }
    }
    setState(() => _sel.clear());
    if (!mounted) return;
    hintSnack(
      context,
      message,
      icon: Icons.check_circle_outline,
      actionLabel: onUndo == null ? null : context.l10n.undo,
      onAction: onUndo,
    );
    ref.read(shellIndexProvider.notifier).select(kTabCreate);
    // 画风带推荐参数、且对得上当前模型的,弹窗问套不套
    if (_cat == TagCategory.artist) {
      await offerStyleRecipe(context, ref, used, canvasId: canvasId);
    }
  }

  /// 角色 → 加入角色卡(带名追加,上限按模型截断,见 maxCharactersOf)。
  Future<void> _confirmAsCharacters(TagLibraryState lib) async {
    final entries = _resolveSelected(lib);
    if (entries.isEmpty) return;
    final cap = maxCharactersOf(ref.read(generateProvider).params.model);
    final pubPreview = publicPreviewsOf(
      ref.read(publicTagsProvider(_cat)).value,
    );
    final added = ref.read(generateProvider.notifier).addNamedCharactersFrom([
      for (final e in entries)
        (
          name: e.name,
          positive: e.positive,
          negative: e.negative,
          avatar: tagPreviewOf(e, pubPreview),
          source: e.id,
        ),
    ]);
    if (added == 0) {
      hintSnack(
        context,
        context.l10n.charsFullN(cap),
        icon: Icons.block_outlined,
      );
      return;
    }
    await _afterConfirm(
      entries,
      added < entries.length
          ? context.l10n.addedCharsTruncated(added, cap)
          : context.l10n.addedChars(added),
    );
  }

  /// 角色「主提示词」/ 画风/场景/其他「确认选择」:正负向拼进主提示词。
  /// 主提示词分过区时,每个条目自成一格、不折叠(同提示词卡头的「灵感库」)。
  ///
  /// 「清除并添加」开着时先清空正向和分区(负面照旧追加),再走同一条链路;
  /// 提示条带撤销,整份放回清空前。
  Future<void> _confirmToPrompt(TagLibraryState lib) async {
    final entries = _resolveSelected(lib);
    if (entries.isEmpty) return;
    final undo = ref.read(uiPrefsProvider).inspirationReplace
        ? ref.read(canvasWorkspaceProvider.notifier).clearPositiveWithUndo()
        : null;
    final message = undo == null
        ? context.l10n.addedToPrompt
        : context.l10n.replacedPrompt;
    final gen = ref.read(generateProvider);
    if (gen.sections.isNotEmpty) {
      ref.read(generateProvider.notifier).addEntrySections(entries);
      await _afterConfirm(entries, message, onUndo: undo);
      return;
    }
    // 追加到编辑器原文草稿(带回既有的禁用/折叠),每个条目自成一个折叠组;
    // 定稿由 outputOf 从草稿导出 —— 两者必须同时写,只写定稿的话草稿会被
    // 判过期作废,这次加进去的折叠(以及用户原有的禁用词)就一起没了。
    final draft = appendTagPositivesFolded(
      pickEditorText(gen.promptRaw, gen.prompt),
      entries,
    );
    final positive = outputOf(draft);
    ref
        .read(generateProvider.notifier)
        .setPrompts(
          positive: positive,
          negative: appendTagNegatives(gen.negativePrompt, entries),
          positiveRaw: draftOf(draft, positive),
        );
    await _afterConfirm(entries, message, onUndo: undo);
  }

  // ---- build ----

  /// 顶栏页签:按类别管理里排的顺序,藏起来的不出;在线画廊固定垫在最右。
  List<Object> _tabKeys(TagLibraryState lib) => [
    for (final k in lib.visibleTabKeys)
      if (k == kCodexTabKey) _kCodexSel else ?tagCategoryByWebId(k),
    _kGallerySel,
  ];

  Object get _current => _gallery
      ? _kGallerySel
      : _codex
      ? _kCodexSel
      : _cat;

  /// 页签键 → PageView 子页的键 / 签名用的名字。
  static String _selOfKey(Object k) => k is TagCategory ? k.name : k as String;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final scheme = context.scheme;
    final lib = ref.watch(tagLibraryProvider).value ?? const TagLibraryState();
    final keys = _tabKeys(lib);
    var index = keys.indexOf(_current);
    // 当前这一类被删了 / 藏起来了:回到角色
    if (index < 0) {
      _codex = false;
      _gallery = false;
      _cat = TagCategory.character;
      index = keys.indexOf(_cat);
    }
    if (_pc == null) {
      _pc = PageController(initialPage: index)..addListener(_onPageScroll);
      _pagePos.value = index.toDouble();
    }
    final pc = _pc!;
    // 页签增删、换序后,页码对不上当前分类了:原地跳回去
    final sig = keys.map(_selOfKey).join('|');
    if (_keysSig != null && _keysSig != sig) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && pc.hasClients) pc.jumpToPage(index);
      });
    }
    _keysSig = sig;

    return Scaffold(
      body: Column(
        children: [
          _topBar(scheme, keys, index),
          Expanded(
            child: NotificationListener<ScrollEndNotification>(
              onNotification: (n) {
                if (n.depth == 0 && n.metrics.axis == Axis.horizontal) {
                  _settle(keys);
                }
                return false;
              },
              child: PageView.custom(
                controller: pc,
                // 当前分类等翻页停稳才换(见 _settle):翻到一半就整页重建会卡一帧
                childrenDelegate: SliverChildBuilderDelegate(
                  (context, i) {
                    final k = keys[i];
                    return switch (k) {
                      TagCategory() => _CategoryPage(
                        key: ValueKey(k.name),
                        cat: k,
                        host: this,
                      ),
                      _kGallerySel => const _KeepAlive(
                        key: ValueKey(_kGallerySel),
                        // 自带来源、搜索、筛选与 API Key,无选择栏
                        child: OnlineGalleryPage(embedded: true),
                      ),
                      _ => const _KeepAlive(
                        key: ValueKey(_kCodexSel),
                        // 只读浏览器,自带选法典、搜索与筛选,无选择栏
                        child: CodexView(),
                      ),
                    };
                  },
                  childCount: keys.length,
                  findChildIndexCallback: (key) {
                    final v = (key as ValueKey<String>).value;
                    final i = keys.indexWhere((k) => _selOfKey(k) == v);
                    return i < 0 ? null : i;
                  },
                ),
              ),
            ),
          ),
        ],
      ),
      bottomNavigationBar: _codex || _gallery
          ? null
          : _selectionBar(scheme, lib),
    );
  }

  /// 上一次页签的排列(变了就把页码对回当前分类)。
  String? _keysSig;

  void _settle(List<Object> keys) {
    final page = _pc?.page;
    if (page == null) return;
    final i = page.round();
    if (i < 0 || i >= keys.length) return;
    final k = keys[i];
    if (k == _current) return;
    ref.read(uiPrefsProvider.notifier).setLastPage(_kLastPage, switch (k) {
      TagCategory() => tagCategoryDef(k).webId,
      _kGallerySel => _kGalleryLast,
      _ => kCodexTabKey,
    });
    setState(() {
      // 停在法典 / 画廊时 _cat 不动,回来还是进去之前那一类
      if (k is TagCategory) _cat = k;
      _codex = k == _kCodexSel;
      _gallery = k == _kGallerySel;
    });
  }

  void _onPageScroll() {
    final page = _pc?.page;
    if (page != null) _pagePos.value = page;
  }

  Widget _topBar(ColorScheme scheme, List<Object> keys, int index) {
    return Padding(
      // 行尾是 IconButton:右边距减去它的内衬,图标视觉边与其他行对齐
      padding: const EdgeInsets.fromLTRB(0, 6, _kIconEdge, 0),
      child: Row(
        children: [
          Expanded(
            child: CategoryTabs(
              labels: [
                for (final k in keys)
                  switch (k) {
                    TagCategory() => tagCategoryDef(k).label,
                    _kGallerySel => '在线画廊',
                    _ => codexTabLabel(),
                  },
              ],
              index: index,
              position: _pagePos,
              onTap: (i) => _pc?.animateToPage(
                i,
                duration: Motion.medium,
                curve: Motion.standard,
              ),
              onManage: () => showCategoryManagerSheet(context),
              leftPad: _kEdge,
              capsule: true,
            ),
          ),
          // 新建:翻向法典 / 在线画廊页时跟着翻页进度收起、淡出,翻回来再展开
          ValueListenableBuilder(
            valueListenable: _pagePos,
            builder: (context, pos, child) {
              var hide = 0.0;
              for (final sel in const [_kCodexSel, _kGallerySel]) {
                final i = keys.indexOf(sel);
                if (i < 0) continue;
                final h = (1 - (pos - i).abs()).clamp(0.0, 1.0).toDouble();
                if (h > hide) hide = h;
              }
              final t = Curves.easeOut.transform(1 - hide);
              return IgnorePointer(
                ignoring: hide > .5,
                child: ClipRect(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    widthFactor: t,
                    child: Opacity(opacity: t, child: child),
                  ),
                ),
              );
            },
            child: IconButton(
              tooltip: context.l10n.newLabel,
              icon: const Icon(Icons.add),
              onPressed: () => _openNew(_cat),
            ),
          ),
        ],
      ),
    );
  }

  /// 新建:标题可点换成页签上的任一类(建错类别时就地改)。
  void _openNew(TagCategory c) {
    final lib = ref.read(tagLibraryProvider).value ?? const TagLibraryState();
    Navigator.of(context).push(
      sharedAxisRoute(
        TagEditorPage(
          cat: c,
          categories: [
            for (final k in lib.visibleTabKeys)
              if (k != kCodexTabKey) ?tagCategoryByWebId(k),
          ],
        ),
      ),
    );
  }

  Future<void> _collect(TagEntry e) async {
    final ok = await ref.read(tagLibraryProvider.notifier).collect(e);
    if (!mounted) return;
    hintSnack(
      context,
      ok ? '已收藏到「我的」' : '已经收藏过了',
      icon: ok ? Icons.favorite : Icons.info_outline,
    );
  }

  // ---- 批量操作(底栏第一层) ----

  Future<void> _runBatch(Future<void> Function() op) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await op();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 批量贴标签:选一个标签(可现场新建)并入所有选中条目。
  Future<void> _batchTag(TagLibraryState lib) async {
    final entries = _resolveSelected(lib);
    if (entries.isEmpty) return;
    final tag = await pickTagSheet(context, ref, _cat);
    if (tag == null || !mounted) return;
    await _runBatch(() async {
      final notifier = ref.read(tagLibraryProvider.notifier);
      await notifier.addPoolTag(_cat, tag);
      var n = 0;
      for (final e in entries) {
        if (e.tags.contains(tag)) continue;
        await notifier.upsert(e.copyWith(tags: [...e.tags, tag]..sort()));
        n++;
      }
      if (mounted) {
        hintSnack(
          context,
          context.l10n.taggedN(n, tag),
          icon: Icons.sell_outlined,
        );
      }
    });
  }

  Future<void> _batchDelete(TagLibraryState lib) =>
      _deleteEntries(_resolveSelected(lib));

  /// 删除条目:已发布的(created + publicId)连同公共库条目一并删。
  Future<void> _deleteEntries(List<TagEntry> entries) async {
    if (entries.isEmpty) return;
    final published = [
      for (final e in entries)
        if (e.origin == TagOrigin.created && e.publicId != null) e,
    ];
    final one = entries.length == 1 ? entries.first : null;
    final ok = await confirmDeleteTagEntries(context, entries);
    if (!ok || !mounted) return;
    await _runBatch(() async {
      final notifier = ref.read(tagLibraryProvider.notifier);
      final client = ref.read(backendClientProvider);
      final session = ref.read(botSessionProvider).value;
      var done = 0, failed = 0;
      for (final e in entries) {
        try {
          if (e.origin == TagOrigin.created &&
              e.publicId != null &&
              session != null) {
            try {
              if (_cat == TagCategory.character) {
                await client.deletePublicOc(session.sessionId, e.publicId!);
              } else {
                await client.deletePublicArtist(session.sessionId, e.publicId!);
              }
            } on BackendException catch (err) {
              // 公共条目早被删了(404):当作已删,接着删本地副本
              if (err.status != 404) rethrow;
            }
          }
          await notifier.remove(e.id);
          done++;
        } catch (_) {
          failed++;
        }
      }
      if (published.isNotEmpty) ref.invalidate(publicTagsProvider(_cat));
      if (!mounted) return;
      setState(() => _sel.clear());
      hintSnack(
        context,
        failed > 0
            ? context.l10n.deletedNFailed(done, failed)
            : (one != null
                  ? context.l10n.deletedLabel
                  : context.l10n.deletedNItems(done)),
        icon: Icons.delete_outline,
      );
    });
  }

  /// 批量收藏(公共库 scope)。
  Future<void> _batchCollect(TagLibraryState lib) async {
    final entries = _resolveSelected(lib);
    if (entries.isEmpty) return;
    await _runBatch(() async {
      final notifier = ref.read(tagLibraryProvider.notifier);
      var added = 0;
      for (final e in entries) {
        if (await notifier.collect(e)) added++;
      }
      if (!mounted) return;
      setState(() => _sel.clear());
      hintSnack(
        context,
        added == entries.length ? '已收藏 $added 项' : '已收藏 $added 项(其余已在库中)',
        icon: Icons.favorite,
      );
    });
  }

  /// 批量收藏到指定标签(公共库 scope):未在「我的」中的先收藏,再统一打上所选标签。
  Future<void> _batchCollectWithTag(TagLibraryState lib) async {
    final entries = _resolveSelected(lib);
    if (entries.isEmpty) return;
    final tag = await pickTagSheet(context, ref, _cat, title: '添加到我的标签');
    if (tag == null || !mounted) return;
    await _runBatch(() async {
      final myUserId = ref.read(botSessionProvider).value?.botUserId;
      final r = await ref
          .read(tagLibraryProvider.notifier)
          .collectWithTag(_cat, entries, tag, myUserId: myUserId);
      if (!mounted) return;
      setState(() => _sel.clear());
      final msg = switch (r.tagged) {
        0 => '所选项已在「$tag」中',
        final n when n == entries.length => '已添加 $n 项到「$tag」',
        final n => '已添加 $n 项到「$tag」(其余已有该标签)',
      };
      hintSnack(context, msg, icon: Icons.sell_outlined);
    });
  }

  // ---- 底部操作条 ----

  /// 角色模块对当前模型是否可见 —— 决定「加入角色」这个去处存不存在。
  /// anima 下 NAI 四件套整组收走(角色卡都不渲染),此时加进去的角色既不进
  /// 载荷也看不见,只会把提示词计数顶大,是个纯幽灵动作,故收起按钮。
  bool get _charModuleOn {
    final model = ref.watch(generateProvider.select((s) => s.params.model));
    final ms = ref.watch(genModulesProvider).value ?? const GenModuleSettings();
    return ms.isVisibleFor(GenModule.character, model);
  }

  /// 多选底栏(一行):
  /// - 我的:✕ 取消 · 标签 · 删除 · 添加
  /// - 公共库:✕ 取消 · 收藏 · 标签 · 添加
  /// 「添加」:角色加成角色卡;角色模块不可见时(anima 等)和其余分类一样
  /// 拼进主提示词。
  Widget _selectionBar(ColorScheme scheme, TagLibraryState lib) {
    final n = _sel.length;
    final publicScope = _def.hasPublic && _scopes[_cat] == 1;
    final asCharacters = _cat == TagCategory.character && _charModuleOn;
    return SelectionBar(
      visible: n > 0,
      compact: true,
      // shell 里的 tab 页,底部安全区由导航栏兜着
      safeArea: false,
      onClear: () => setState(() => _sel.clear()),
      actions: [
        if (publicScope) ...[
          SelectionIconButton(
            icon: Icons.favorite_border,
            tooltip: context.l10n.favoriteAction,
            onTap: _busy ? null : () => _batchCollect(lib),
          ),
          SelectionIconButton(
            icon: Icons.sell_outlined,
            tooltip: context.l10n.kindTag,
            onTap: _busy ? null : () => _batchCollectWithTag(lib),
          ),
        ] else
          SelectionIconButton(
            icon: Icons.sell_outlined,
            tooltip: context.l10n.kindTag,
            onTap: _busy ? null : () => _batchTag(lib),
          ),
      ],
      destructive: publicScope
          ? null
          : SelectionIconButton(
              icon: Icons.delete_outline,
              tooltip: context.l10n.delete,
              color: scheme.error,
              onTap: _busy ? null : () => _batchDelete(lib),
            ),
      primary: FilledButton.icon(
        onPressed: () =>
            asCharacters ? _confirmAsCharacters(lib) : _confirmToPrompt(lib),
        icon: Icon(asCharacters ? Icons.person_add_alt : Icons.add, size: 18),
        label: Text(context.l10n.addN(n)),
        style: selectionPrimaryStyle(),
      ),
    );
  }
}

/// 一个分类的正文:搜索 + 我的/公共库分段 + 标签筛选 + 网格。每页各记各的
/// 搜索、筛选、分段与列数;选择与批量动作在外层 [_InspirationPageState]。
class _CategoryPage extends ConsumerStatefulWidget {
  const _CategoryPage({super.key, required this.cat, required this.host});

  final TagCategory cat;
  final _InspirationPageState host;

  @override
  ConsumerState<_CategoryPage> createState() => _CategoryPageState();
}

class _CategoryPageState extends ConsumerState<_CategoryPage>
    with
        AutomaticKeepAliveClientMixin,
        TickerProviderStateMixin,
        PinchColumnsMixin {
  TagCategory get _cat => widget.cat;

  late final TabController _tab = TabController(length: 2, vsync: this);
  late final _mineScroll = MemoScrollController.keyed(
    () => _scrollKey(_cat, false),
  );
  late final _pubScroll = MemoScrollController.keyed(
    () => _scrollKey(_cat, true),
  );

  /// 公共库里点开过原图的打码条目,本次运行内一直显示原图。
  final _revealed = <String>{};

  /// 各组的瀑布流比例表,挂在这一组的条目列表上。瀑布流几何按比例表对象缓存
  /// (见 [MasonryGridDelegate]),捏合过渡每帧重建网格时要拿到同一个对象才命中;
  /// 列表随页面重建而换,旧的跟着回收。
  final _aspectMemo = Expando<List<double>>();

  String _search = '';

  /// 搜索框停手一小会儿再筛:逐键整表筛选 + 排序,条目一多打字就跟不上。
  Timer? _searchDebounce;

  /// 筛选:null=全部;[_kFavFilter]=收藏;其余为标签名。
  String? _filter;
  static const _kFavFilter = TagFilterChips.favorites;

  /// 画风的「适用模型」筛选:null=全部;[kGenericModelFilter]=只看通用;
  /// 其余是 [ArtistModelGroup] 的 name。与 [_filter] 是两个正交的维度,
  /// 可以同时生效(「收藏的 + 标了 NAI 5 的」)。
  String? _modelFilter;

  /// 作者筛选:null=全部;其余是条目的归属键(QQ 号,存量数据可能是个名字串)。
  /// 角色/画风(有公共库的两类)都吃这一维,与 [_modelFilter] 同样正交。
  String? _authorFilter;

  /// 作者目录(QQ 号 → 昵称)。build 时从 [tagAuthorNamesProvider] 取一份存下来,
  /// 好让 [_matches] 这些深处的过滤函数不必层层传参;取不到就是空表(显示 QQ 号)。
  Map<String, String> _authorNames = const {};

  /// 排序档;null = 该分类原本的排法。
  TagSort? _sortOverride;

  TagSort get _sortMode => _sortOverride ?? defaultTagSort(_cat);

  int _tabIndex = 0;

  @override
  void initState() {
    super.initState();
    // 只在整数位变化时 setState(筛选行随 scope 显隐)。
    _tab.animation!.addListener(() {
      final i = _tab.animation!.value.round();
      if (i != _tabIndex && mounted) {
        setState(() => _tabIndex = i);
        widget.host._onScope(_cat, i);
      }
    });
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _tab.dispose();
    _mineScroll.dispose();
    _pubScroll.dispose();
    super.dispose();
  }

  @override
  bool get wantKeepAlive => true;

  TagCategoryDef get _def => tagCategoryDef(_cat);

  Set<String> get _sel => widget.host._selOf(_cat);

  static String _revealKey(TagEntry e) => '${e.category.name}/${e.id}';

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final lib = ref.watch(tagLibraryProvider).value ?? const TagLibraryState();
    _authorNames = ref.watch(tagAuthorNamesProvider).value ?? const {};
    return _tagBody(context.scheme, lib, _def);
  }

  /// 滚动记忆的账本 key:每个分类的两个 scope 各记各的。
  String _scrollKey(TagCategory c, bool pub) =>
      'inspiration.${c.name}.${pub ? 'public' : 'mine'}';

  // ---- 双指捏合改列数(见 PinchColumnsMixin) ----

  /// 表里记过就按记的来(捏过的地方是显式选择);没记过按可用宽度自适应 ——
  /// 平板横屏默认就该是四到六列,不该停在手机那两列上等用户捏。
  ///
  /// 首次由 PinchColumnsMixin.initState 调用,那时还不能 dependOn MediaQuery;
  /// 列数只在这一刻取一次,不需要跟着窗口变化重建,所以直接找祖先读宽度。
  int _savedCols(TagCategory c) =>
      ref.read(uiPrefsProvider).inspirationColumns[c.name] ??
      _columnCount(
        context.findAncestorWidgetOfExactType<MediaQuery>()?.data.size.width ??
            0,
      );

  @override
  int get initialGridColumns => _savedCols(_cat);

  @override
  int get minGridColumns => 1;

  /// 横幅卡(画风)封顶 3 列:再多一列,卡片矮到名字条和角上的按钮就把图盖满了。
  @override
  int get maxGridColumns => _def.previewAspect > 1 ? 3 : 4;

  @override
  ScrollController get pinchScrollController =>
      _def.hasPublic && _tabIndex == 1 ? _pubScroll : _mineScroll;

  @override
  void onGridColumnsChanged(int cols) {
    final key = _cat.name;
    ref
        .read(uiPrefsProvider.notifier)
        .patch(
          (p) => p.copyWith(
            inspirationColumns: {...p.inspirationColumns, key: cols},
          ),
        );
  }

  // ---- 数据 ----

  /// 条目的小写检索串(名字、正向、别名、标签),按条目对象记。
  static final _hay = Expando<String>();

  bool _matches(TagEntry e, String q) {
    if (q.isEmpty) return true;
    bool has(String s) => s.toLowerCase().contains(q);
    final author = e.createdBy?.trim();
    final hay = _hay[e] ??= [
      e.name,
      e.positive,
      ...e.aliases,
      ...e.tags,
    ].join('\u0000').toLowerCase();
    return hay.contains(q) ||
        // 作者:昵称和 QQ 号都算命中,搜索框里输哪个都能找到他发的东西。
        // ⚠ QQ 号要 5 位起才比 —— 画风名本身就是 A1..Z99 这种编号,再让「5」
        //   去撞每个作者的号码,一搜就是满屏不相干的串。
        (author != null &&
            author.isNotEmpty &&
            ((q.length >= 5 && has(author)) ||
                has(_authorNames[author] ?? '')));
  }

  /// 作者筛选。归属键为空的条目(纯本地 / 公共库里的无主老数据)不属于任何人,
  /// 筛作者时一律不出现。
  List<TagEntry> _byAuthor(List<TagEntry> list) => _authorFilter == null
      ? list
      : [
          for (final e in list)
            if (e.createdBy?.trim() == _authorFilter) e,
        ];

  /// 标签被删(标签池管理里删掉正在筛选的那个)后按「全部」处理,
  /// 不让列表空掉却没有任何选中态。
  String? _validFilter(TagLibraryState lib) {
    final f = _filter;
    if (f == null || f == _kFavFilter) return f;
    return lib.knownTags(_cat).contains(f) ? f : null;
  }

  /// 「我的」的完整来源 = 本地条目 + 公共库里我发布的(本地没副本的补进来,
  /// 标 created;对齐 web mineAll)。归属判定优先 owner_id,与服务端一致。
  List<TagEntry> _mineAll(TagLibraryState lib) {
    if (!_def.hasPublic) return lib.of(_cat);
    final uid = ref.watch(botSessionProvider).value?.botUserId;
    final pub = ref.watch(publicTagsProvider(_cat)).value;
    final key = (lib, uid, pub, _cat);
    final hit = _mineMemo;
    if (hit != null &&
        identical(hit.key.$1, lib) &&
        hit.key.$2 == uid &&
        identical(hit.key.$3, pub) &&
        hit.key.$4 == _cat) {
      return hit.list;
    }
    final list = mergeMineTags(lib.of(_cat), uid, pub);
    _mineMemo = (key: key, list: list);
    return list;
  }

  ({
    (TagLibraryState, String?, List<TagEntry>?, TagCategory) key,
    List<TagEntry> list,
  })?
  _mineMemo;

  List<TagEntry> _mineList(TagLibraryState lib) {
    final q = _search.trim().toLowerCase();
    var list = [
      for (final e in _mineAll(lib))
        if (_matches(e, q)) e,
    ];
    final filter = _validFilter(lib);
    if (filter == _kFavFilter) {
      list = [
        for (final e in list)
          if (e.origin == TagOrigin.favorited) e,
      ];
    } else if (filter != null) {
      list = [
        for (final e in list)
          if (e.tags.contains(filter)) e,
      ];
    }
    list = _byAuthor(_byModel(list));
    _sort(list);
    return list;
  }

  /// 适用模型筛选(只对画风有意义;别的分类 [_modelFilter] 恒 null)。
  List<TagEntry> _byModel(List<TagEntry> list) => _modelFilter == null
      ? list
      : [
          for (final e in list)
            if (matchesArtistModelFilter(e.models, _modelFilter)) e,
        ];

  List<TagEntry> _publicList(List<TagEntry> all) {
    final q = _search.trim().toLowerCase();
    final list = [
      for (final e in all)
        if (_matches(e, q)) e,
    ];
    final out = _byAuthor(_byModel(list));
    _sort(out);
    return out;
  }

  void _sort(List<TagEntry> list) {
    switch (_sortMode) {
      case TagSort.number:
        list.sort((a, b) => naturalCompare(a.name, b.name));
      case TagSort.time:
        list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      // 按作者是**切组**不是排序:组内还是该分类原本的顺序,不然点开一栏
      // 里面又是一团乱序。
      case TagSort.author:
        _sortNatural(list);
    }
  }

  /// 分类原本的排法:画风按编号自然序(A1<A2<A10),其余最新在前。
  void _sortNatural(List<TagEntry> list) => _cat == TagCategory.artist
      ? list.sort((a, b) => naturalCompare(a.name, b.name))
      : list.sort((a, b) => b.createdAt.compareTo(a.createdAt));

  Widget _tagBody(ColorScheme scheme, TagLibraryState lib, TagCategoryDef def) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(_kEdge, 8, _kEdge, 8),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  // 与右边的分段同高
                  height: 40,
                  child: TextField(
                    key: ValueKey('tag-search-${def.webId}'),
                    onChanged: (v) {
                      _searchDebounce?.cancel();
                      _searchDebounce = Timer(
                        const Duration(milliseconds: 150),
                        () {
                          if (mounted) setState(() => _search = v);
                        },
                      );
                    },
                    textAlignVertical: TextAlignVertical.center,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: def.searchHint,
                      prefixIcon: const Icon(Icons.search, size: 20),
                      prefixIconConstraints: const BoxConstraints(
                        minWidth: 40,
                        minHeight: 40,
                      ),
                      filled: true,
                      fillColor: context.pageControlFill,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(99),
                        borderSide: BorderSide.none,
                      ),
                      contentPadding: EdgeInsets.zero,
                      // 「作者 / 适用模型 / 排序」挂在搜索框里:它们和下面的标签筛选是
                      // 正交维度,塞进同一条 chip 行会让人以为是同一组单选。
                      // 只给有公共库的两类(角色/画风)—— 场景/其他的条目全是自己的。
                      suffixIcon: def.hasPublic ? _filterButton(scheme) : null,
                      suffixIconConstraints: const BoxConstraints(
                        minWidth: 0,
                        maxWidth: 130,
                        maxHeight: 40,
                      ),
                    ),
                  ),
                ),
              ),
              if (def.hasPublic) ...[
                const SizedBox(width: 8),
                SizedBox(
                  width: 132,
                  child: ScopeSegTabs(
                    controller: _tab,
                    mineCount: _mineAll(lib).length,
                    compact: true,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (_tabIndex == 0 || !def.hasPublic) _filterChips(lib),
        Expanded(
          // 禁 TabBarView 横滑:横滑手势留给 shell PageView 切底部 tab
          // (与场景/其他分类行为一致),scope 切换走分段控件点按。
          child: pinchLayer(
            child: def.hasPublic
                ? TabBarView(
                    controller: _tab,
                    physics: const NeverScrollableScrollPhysics(),
                    children: [_mineTab(lib), _publicTab(lib)],
                  )
                : _mineTab(lib),
          ),
        ),
      ],
    );
  }

  /// 当前模型筛选的显示名;null = 全部。
  String? get _modelFilterLabel {
    final f = _modelFilter;
    if (f == null) return null;
    if (f == kGenericModelFilter) return kGenericModelLabel;
    for (final g in ArtistModelGroup.values) {
      if (g.name == f) return g.filterLabel;
    }
    return null;
  }

  /// 作者的显示名:查得到昵称就显示昵称,查不到就是那串 QQ 号。
  String _authorLabel(String id) => _authorNames[id] ?? id;

  /// 漏斗里的两维有没有在筛(空列表的说法要跟着变:是"没匹配上"而不是"库是空的")。
  bool get _narrowed => _authorFilter != null || _modelFilter != null;

  /// 药丸上的字;null = 没在筛、也是默认排序。几维都改着就并排写 ——
  /// 「有没有在筛、筛的哪一档」得一眼看见,否则会出现"我的串怎么少了"。
  String? get _filterPillLabel {
    final parts = [
      if (_authorFilter != null) _authorLabel(_authorFilter!),
      ?_modelFilterLabel,
      if (_sortMode != defaultTagSort(_cat)) _sortMode.label,
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  /// 搜索框右侧的筛选入口:没筛时是个漏斗图标,筛着时变成带 × 的药丸。
  Widget _filterButton(ColorScheme scheme) {
    final label = _filterPillLabel;
    if (label == null) {
      return IconButton(
        tooltip: context.l10n.filter,
        visualDensity: VisualDensity.compact,
        icon: Icon(
          Icons.filter_alt_outlined,
          size: 20,
          color: scheme.onSurfaceVariant,
        ),
        onPressed: _pickFilters,
      );
    }
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Material(
        color: scheme.primary,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 昵称可长可短,药丸宽度封顶在 suffixIconConstraints,超了就截断
            Flexible(
              child: InkWell(
                onTap: _pickFilters,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 5, 4, 5),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.texts.labelMedium!.copyWith(
                      color: scheme.onPrimary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ),
            InkWell(
              onTap: () => setState(() {
                _authorFilter = null;
                _modelFilter = null;
                _sortOverride = null;
              }),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(2, 5, 8, 5),
                child: Icon(Icons.close, size: 15, color: scheme.onPrimary),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _pickFilters() async {
    // 候选作者只从**当前 scope 里真有的条目**上点:公共 tab 数公共库、我的 tab
    // 数我的那些,免得补全里列出一串在这个列表里根本搜不到的人。
    final lib = ref.read(tagLibraryProvider).value ?? const TagLibraryState();
    final pub = ref.read(publicTagsProvider(_cat)).value;
    final scope = _tabIndex == 1 && _def.hasPublic
        ? (pub ?? const <TagEntry>[])
        : mergeMineTags(
            lib.of(_cat),
            ref.read(botSessionProvider).value?.botUserId,
            pub,
          );
    final picked = await showTagFilterSheet(
      context,
      authors: collectTagAuthors(scope, _authorNames),
      current: (author: _authorFilter, model: _modelFilter, sort: _sortMode),
      // 适用模型只有画风有;角色那张表就少这一节。
      hasModels: _cat == TagCategory.artist,
      sorts: tagSortOptions(_cat),
      defaultSort: defaultTagSort(_cat),
    );
    if (!mounted || picked == null) return; // null = 点外面关掉,不改
    setState(() {
      _authorFilter = picked.author;
      _modelFilter = picked.model;
      _sortOverride = picked.sort;
    });
  }

  Widget _filterChips(TagLibraryState lib) => TagFilterChips(
    tags: lib.knownTags(_cat),
    filter: _validFilter(lib),
    onChanged: (filter) => setState(() => _filter = filter),
    onManageTags: () => showTagPoolSheet(context, ref, _cat),
    edge: _kEdge,
  );

  // ---- 我的 / 公共库 ----

  Widget _mineTab(TagLibraryState lib) {
    final list = _mineList(lib);
    if (list.isEmpty) {
      final narrowed = _search.isNotEmpty || _filter != null || _narrowed;
      return _empty(
        narrowed
            ? context.l10n.noMatchingInCat(_def.label)
            : context.l10n.noneYetInCat(_def.label),
        action: narrowed
            ? null
            : (
                context.l10n.newInCat(_def.label),
                () => widget.host._openNew(_cat),
              ),
      );
    }
    // 按作者排序:整个 scope 改成一个作者一栏(我的这边同理 —— 自建的归自己
    // 那栏,收藏来的归原作者,「我收藏了谁的东西」一眼能看出来)
    if (_sortMode == TagSort.author) {
      final groups = _authorGroups(list);
      return _railWrap(groups, _mineScroll, _grid(groups, _mineScroll, false));
    }
    // 自建/我发布的在上,公共库收藏来的单独一组在下(对齐 web)
    final mine = [
      for (final e in list)
        if (e.origin != TagOrigin.favorited) e,
    ];
    final fav = [
      for (final e in list)
        if (e.origin == TagOrigin.favorited) e,
    ];
    // 只有一组、条数又已经写在分段上时不出区头
    final headed = (mine.isNotEmpty && fav.isNotEmpty) || !_def.hasPublic;
    final groups = <_Group>[
      if (mine.isNotEmpty)
        (
          header: headed
              ? _sectionHeader(
                  Icons.favorite,
                  context.l10n.myInCat(_def.label),
                  mine.length,
                )
              : null,
          items: mine,
        ),
      if (fav.isNotEmpty)
        (
          header: headed
              ? _sectionHeader(
                  Icons.star_rounded,
                  context.l10n.savedInCat(_def.label),
                  fav.length,
                  muted: true,
                )
              : null,
          items: fav,
        ),
    ];
    return _railWrap(groups, _mineScroll, _grid(groups, _mineScroll, false));
  }

  Widget _publicTab(TagLibraryState lib) {
    final async = ref.watch(publicTagsProvider(_cat));
    // 骨架 → 内容之间淡入淡出,不硬切
    return AnimatedSwitcher(
      duration: Motion.medium,
      child: KeyedSubtree(
        key: ValueKey(
          async.isLoading
              ? 'sk'
              : async.hasError
              ? 'err'
              : 'data',
        ),
        child: _publicContent(async),
      ),
    );
  }

  Widget _publicContent(AsyncValue<List<TagEntry>> async) {
    return async.when(
      loading: () => pinchBuilder(
        (_) => _SkeletonGrid(aspect: _cardAspect, cols: gridColumns),
      ),
      error: (e, _) {
        // 会话过期后端回 401/403,与无会话同样按暂未开放显示,
        // 别让人困在「重试永远失败」里。
        final needBot =
            (e is StateError && e.message == 'need-bot') ||
            (e is BackendException && (e.status == 401 || e.status == 403));
        if (needBot) return _empty(context.l10n.publicLibUnavailable);
        return _empty('公共库加载失败', action: ('重试', _reloadPublic));
      },
      data: (all) {
        final list = _publicList(all);
        if (list.isEmpty) {
          return RefreshIndicator(
            onRefresh: () async => _reloadPublic(),
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              children: [
                SizedBox(
                  height: 320,
                  child: _empty(
                    _search.isNotEmpty || _narrowed
                        ? '没有匹配的${_def.label}'
                        : '公共库暂无内容',
                  ),
                ),
              ],
            ),
          );
        }
        final groups = _sortMode == TagSort.author
            ? _authorGroups(list)
            : <_Group>[(header: null, items: list)];
        return RefreshIndicator(
          onRefresh: () async => _reloadPublic(),
          child: _railWrap(groups, _pubScroll, _grid(groups, _pubScroll, true)),
        );
      },
    );
  }

  /// 下拉刷新 / 重试:公共库和作者目录一起重来 —— 只刷条目的话,新作者的
  /// 昵称要等下次冷启动才补得上,列表里会先冒出一串光秃秃的 QQ 号。
  void _reloadPublic() {
    ref.invalidate(publicTagsProvider(_cat));
    ref.invalidate(tagAuthorNamesProvider);
  }

  /// 按作者切组:一个作者一栏,条目多的在前;没署名的老数据兜底成「未认领」
  /// 收在最后(对齐 web 的分组画廊)。标题写成 `昵称(QQ 号)`。
  List<_Group> _authorGroups(List<TagEntry> list) {
    final byAuthor = <String, List<TagEntry>>{};
    final unclaimed = <TagEntry>[];
    for (final e in list) {
      final id = e.createdBy?.trim();
      if (id == null || id.isEmpty) {
        unclaimed.add(e);
      } else {
        (byAuthor[id] ??= []).add(e);
      }
    }
    final ids = byAuthor.keys.toList()
      ..sort((a, b) {
        final c = byAuthor[b]!.length.compareTo(byAuthor[a]!.length);
        return c != 0 ? c : _authorLabel(a).compareTo(_authorLabel(b));
      });
    return [
      for (final id in ids)
        (
          header: _sectionHeader(
            Icons.account_circle_outlined,
            authorDisplay(id, _authorNames),
            byAuthor[id]!.length,
          ),
          items: byAuthor[id]!,
        ),
      if (unclaimed.isNotEmpty)
        (
          header: _sectionHeader(
            Icons.no_accounts_outlined,
            '未认领',
            unclaimed.length,
            muted: true,
          ),
          items: unclaimed,
        ),
    ];
  }

  Widget _sectionHeader(
    IconData icon,
    String label,
    int count, {
    bool muted = false,
  }) {
    final scheme = context.scheme;
    final color = muted ? scheme.onSurfaceVariant : scheme.primary;
    return SizedBox(
      height: 32,
      child: LayoutBuilder(
        builder: (context, c) => Row(
          children: [
            Icon(icon, size: 15, color: color),
            const SizedBox(width: 6),
            // 作者栏的标题是 `昵称(QQ 号)`,可以很长:最多占七成,截断。
            // 不用 Flexible:它和后面 Expanded 的分隔线按 1:1 分余量,
            // 标题用不完的那一半就空着,线只画到一半
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: c.maxWidth * .7),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.texts.labelLarge!.copyWith(
                  fontWeight: FontWeight.w700,
                  color: color,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '$count',
              style: context.texts.labelMedium!.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(child: Divider(color: scheme.outlineVariant, height: 1)),
          ],
        ),
      ),
    );
  }

  Widget _empty(String text, {(String, VoidCallback)? action}) {
    final scheme = context.scheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          EmptyArt(_def.icon, size: 88),
          const SizedBox(height: 16),
          Text(
            text,
            style: context.texts.bodyMedium!.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          if (action != null) ...[
            const SizedBox(height: 10),
            FilledButton.tonal(
              onPressed: action.$2,
              style: context.pageTonalStyle,
              child: Text(action.$1),
            ),
          ],
        ],
      ),
    );
  }

  // ---- 网格 + 字母导航 ----

  static const _headerH = 32.0;

  /// 没区头的那组离上面一行的距离。
  static const _headlessTop = 6.0;

  /// 一组网格之前占的高度(区头 + 间距)。
  static double _groupLead(_Group g) =>
      g.header == null ? _headlessTop : 2 + _headerH + 8;

  /// 卡片 = 预览图比例:cover 下整图完整铺满、不裁切。
  double get _cardAspect => _def.previewAspect;

  /// 灵感卡片按可用宽度扩列。手机仍是两列;横屏平板约 200–230dp 一列,
  /// 大屏最多六列,避免原先两张预览各占半屏。
  int _columnCount(double width) => responsiveImageColumns(width);

  /// web 备份/后端将来若带预览尺寸,瀑布流按真实比例排;旧数据没有尺寸时
  /// 回退到分类推荐比例。这里宽松兼容几种常见字段,不改变备份协议。
  double _entryAspect(TagEntry e) {
    num? number(Object? value) => value is num ? value : num.tryParse('$value');

    final w = number(
      e.extra['previewWidth'] ?? e.extra['imageWidth'] ?? e.extra['width'],
    );
    final h = number(
      e.extra['previewHeight'] ?? e.extra['imageHeight'] ?? e.extra['height'],
    );
    if (w != null && h != null && w > 0 && h > 0) {
      return (w / h).clamp(.5, 2.0).toDouble();
    }
    final aspect = number(e.extra['previewAspect'] ?? e.extra['aspectRatio']);
    return aspect != null && aspect > 0
        ? aspect.clamp(.5, 2.0).toDouble()
        : _cardAspect;
  }

  List<double> _aspectsOf(List<TagEntry> items) =>
      _aspectMemo[items] ??= [for (final e in items) _entryAspect(e)];

  Widget _grid(List<_Group> groups, ScrollController ctrl, bool isPublic) {
    final pubPreview = publicPreviewsOf(
      ref.read(publicTagsProvider(_cat)).value,
    );
    // 分组、预览表在外面算好;捏合与过渡只重建下面这一块(见 pinchBuilder)
    return pinchBuilder((_) {
      // 远端预览按**落定**列数下的格宽解码(gridColumns 在换档过渡中是起点那一档)。
      // 不给的话 RemoteImage 按实时格宽解码,过渡那几百毫秒里每一帧都是一路新解码。
      final cols = gridColumns;
      final decodeW =
          (MediaQuery.sizeOf(context).width - _kEdge * 2 - _gap * (cols - 1)) /
          cols;
      // 瀑布流落格直接按 zoomGridDelegate 给的列数走:换档过渡中列数每帧在
      // 两档之间插值,回头再用 SliverLayoutBuilder 量实宽会慢一档,落位就抖。
      return CustomScrollView(
        // 换分类 / 分段即换一份列表,从各自的滚动账上落位
        key: ValueKey(_scrollKey(_cat, isPublic)),
        controller: ctrl,
        physics: pinchPhysics(const AlwaysScrollableScrollPhysics()),
        slivers: [
          for (final g in groups) ...[
            if (g.header case final header?)
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(_kEdge, 2, _kEdge, 0),
                sliver: SliverToBoxAdapter(child: header),
              ),
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                _kEdge,
                g.header == null ? _headlessTop : 8,
                _kEdge,
                16,
              ),
              sliver: SliverGrid(
                gridDelegate: zoomGridDelegate(
                  (n) => MasonryGridDelegate(
                    crossAxisCount: n,
                    mainAxisSpacing: _gap,
                    crossAxisSpacing: _gap,
                    aspects: _aspectsOf(g.items),
                  ),
                ),
                delegate: SliverChildBuilderDelegate((context, i) {
                  final e = g.items[i];
                  // 打码的公共条目:第一下点开原图,之后才是选择
                  final masked =
                      isPublic &&
                      e.mosaic &&
                      !_revealed.contains(_revealKey(e));
                  final preview = tagPreviewOf(e, pubPreview);
                  return TagCard(
                    key: ValueKey(e.id),
                    entry: e,
                    previewUrl: preview,
                    decodeWidth: decodeW,
                    selected: _sel.contains(e.id),
                    showCheck: _sel.isNotEmpty,
                    mosaic: masked,
                    onTap: masked
                        ? () => setState(() => _revealed.add(_revealKey(e)))
                        : () => widget.host._toggle(_cat, e),
                    onLift: (r) => _lift(e, r, preview, isPublic, masked),
                  );
                }, childCount: g.items.length),
              ),
            ),
          ],
        ],
      );
    });
  }

  /// 画风分类包一层右缘字母导航。**只在按编号排时**有:换成时间/作者以后
  /// 列表不再是字母序,字母条跳过去就是错位。没有字母条的列表挂快速滚动把手
  /// (公共画风除外)。
  Widget _railWrap(List<_Group> groups, ScrollController ctrl, Widget child) {
    final total = groups.fold(0, (n, g) => n + g.items.length);
    if (!_def.alphabetRail || _sortMode != TagSort.number || total < 12) {
      final publicArtist =
          _cat == TagCategory.artist && identical(ctrl, _pubScroll);
      return publicArtist ? child : FastScrollHandle(child: child);
    }
    // 用 Set 去重:'#' 桶(数字开头排最前、CJK 排最后)可能不相邻,
    // 只留首次出现,跳转恒到首个。
    final seen = <String>{};
    final letters = <String>[
      for (final g in groups)
        for (final e in g.items)
          if (seen.add(letterOfName(e.name))) letterOfName(e.name),
    ];
    return Stack(
      children: [
        child,
        Positioned(
          right: 4,
          top: 0,
          bottom: 0,
          child: _LetterRail(
            letters: letters,
            onSelect: (l) => _jumpToLetter(groups, ctrl, l),
          ),
        ),
      ],
    );
  }

  void _jumpToLetter(List<_Group> groups, ScrollController ctrl, String l) {
    if (!ctrl.hasClients) return;
    final w = context.size?.width ?? 400;
    final gridWidth = (w - _kEdge * 2).clamp(1.0, double.infinity);
    // 列数走捏合那档,不按宽度现推:捏到六列时按宽度算的是两列,
    // 瀑布流的高度账对不上,跳过去就是错的。
    final columns = gridColumns;
    // 逐组累加(组头 + 该组瀑布流高度),命中组内直接取布局算出的纵坐标。
    // 不能再用旧版固定两列的 `i ~/ 2`:平板扩列后会跳到完全错误的位置。
    var offset = 0.0;
    for (final g in groups) {
      final i = g.items.indexWhere((e) => letterOfName(e.name) == l);
      final layout = MasonryGridDelegate(
        crossAxisCount: columns,
        aspects: _aspectsOf(g.items),
        mainAxisSpacing: _gap,
        crossAxisSpacing: _gap,
      ).layoutFor(gridWidth);
      if (i >= 0) {
        offset +=
            _groupLead(g) + layout.getGeometryForChildIndex(i).scrollOffset;
        ctrl.jumpTo(offset.clamp(0.0, ctrl.position.maxScrollExtent));
        return;
      }
      offset +=
          _groupLead(g) + layout.computeMaxScrollOffset(g.items.length) + 16;
    }
  }

  /// 长按卡片:抬起 + 菜单。我的:编辑 / 复制 / 查看提示词 / 删除;
  /// 公共:查看提示词 / 复制 / 收藏。
  Future<void> _lift(
    TagEntry e,
    Rect from,
    String? preview,
    bool isPublic,
    bool masked,
  ) async {
    final action = await showLiftMenu<String>(
      context,
      from: from,
      // 瀑布流里每张卡比例各异,抬起的预览按这张卡自己的来
      aspect: _entryAspect(e),
      preview: TagCardPreview(url: preview, name: e.name, mosaic: masked),
      actions: [
        if (!isPublic)
          (icon: Icons.edit_outlined, label: context.l10n.edit, value: 'edit'),
        (icon: Icons.notes, label: context.l10n.viewPrompt, value: 'detail'),
        (icon: Icons.copy, label: context.l10n.copyPrompt, value: 'copy'),
        if (isPublic)
          (icon: Icons.favorite_border, label: '收藏', value: 'collect'),
      ],
      danger: isPublic
          ? null
          : (
              icon: Icons.delete_outline,
              label: context.l10n.delete,
              value: 'delete',
            ),
    );
    if (!mounted) return;
    switch (action) {
      case 'edit':
        unawaited(
          Navigator.of(
            context,
          ).push(sharedAxisRoute(TagEditorPage(cat: _cat, edit: e))),
        );
      case 'detail':
        unawaited(showTagDetailSheet(context, e));
      case 'copy':
        await Clipboard.setData(ClipboardData(text: e.positive));
        if (mounted) {
          hintSnack(context, context.l10n.promptCopied, icon: Icons.copy);
        }
      case 'collect':
        await widget.host._collect(e);
      case 'delete':
        await widget.host._deleteEntries([e]);
    }
  }
}

/// 让 PageView 里的页离屏后也留着。
class _KeepAlive extends StatefulWidget {
  const _KeepAlive({super.key, required this.child});

  final Widget child;

  @override
  State<_KeepAlive> createState() => _KeepAliveState();
}

class _KeepAliveState extends State<_KeepAlive>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

// ---- 卡片 ----

/// 公共库加载态:骨架网格(卡片形状 + 呼吸微光),比干等一个转圈更有"内容在来"。
class _SkeletonGrid extends StatefulWidget {
  const _SkeletonGrid({required this.aspect, required this.cols});

  final double aspect;

  /// 当前列数。跟着捏合那档走,骨架与随后的内容列数一致、不跳位。
  final int cols;

  @override
  State<_SkeletonGrid> createState() => _SkeletonGridState();
}

class _SkeletonGridState extends State<_SkeletonGrid>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 减弱动态效果时停在半亮,不呼吸
    _c.loopUnlessReduced(context, reverse: true);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    // 列数不在这儿按宽度现推:骨架与随后的内容必须同列,否则淡入淡出那一下
    // 整片格子会跳一次位。捏合换档时外面用 pinchBuilder 把 cols 一起送进来。
    final count = widget.cols * 3;
    return GridView.custom(
      gridDelegate: MasonryGridDelegate(
        crossAxisCount: widget.cols,
        mainAxisSpacing: _gap,
        crossAxisSpacing: _gap,
        aspects: [for (var i = 0; i < count; i++) widget.aspect],
      ),
      padding: const EdgeInsets.fromLTRB(_kEdge, 6, _kEdge, 16),
      physics: const NeverScrollableScrollPhysics(),
      childrenDelegate: SliverChildBuilderDelegate(
        (context, i) => FadeTransition(
          opacity: Tween(
            begin: .35,
            end: .7,
          ).animate(CurvedAnimation(parent: _c, curve: Curves.easeInOut)),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: context.raisedFill(scheme.surfaceContainerHighest),
              borderRadius: BorderRadius.circular(16),
            ),
          ),
        ),
        childCount: count,
      ),
    );
  }
}

/// 右缘字母导航条(画风):按住/竖向拖动跳转到该字母首个条目,
/// 交互时左侧弹出当前字母气泡。触区即胶囊本身,不越界抢网格滚动。
class _LetterRail extends StatefulWidget {
  const _LetterRail({required this.letters, required this.onSelect});

  final List<String> letters;
  final ValueChanged<String> onSelect;

  @override
  State<_LetterRail> createState() => _LetterRailState();
}

class _LetterRailState extends State<_LetterRail>
    with SingleTickerProviderStateMixin {
  /// 胶囊 = 触摸宽度;气泡半径(高 46 的一半)。
  static const _railW = 24.0;
  static const _bubbleR = 23.0;

  final _key = GlobalKey();
  int _active = -1; // 当前命中字母下标;-1=未按住

  /// 交互显隐:按住 forward、松手 reverse。驱动胶囊加深、字母放大波、
  /// 气泡淡入淡出——让整条随手指"活"起来,而非硬切。
  late final AnimationController _reveal =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 130),
        reverseDuration: const Duration(milliseconds: 170),
      )..addStatusListener((s) {
        // 收完动画再清 _active,气泡/放大得以在原位平滑退场。
        if (s == AnimationStatus.dismissed && _active != -1) {
          setState(() => _active = -1);
        }
      });

  @override
  void dispose() {
    _reveal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final n = widget.letters.length;
    return SizedBox(
      width: _railW,
      child: LayoutBuilder(
        builder: (context, c) {
          final h = c.maxHeight;
          const vPad = 10.0;
          // 字母多/屏矮时等比压缩槽高,band 竖向居中;命中与气泡都按同一几何算。
          final slot = n == 0 ? 0.0 : ((h - vPad * 2) / n).clamp(0.0, 22.0);
          final bandTop = (h - slot * n) / 2;

          void update(Offset global) {
            final box = _key.currentContext?.findRenderObject() as RenderBox?;
            if (box == null || n == 0 || slot <= 0) return;
            final dy = box.globalToLocal(global).dy;
            final i = ((dy - bandTop) / slot).floor().clamp(0, n - 1);
            if (i != _active) {
              Haptics.selection();
              widget.onSelect(widget.letters[i]);
              setState(() => _active = i);
            }
            _reveal.forward();
          }

          void stop() => _reveal.reverse();

          return GestureDetector(
            key: _key,
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => update(d.globalPosition),
            onTapUp: (_) => stop(),
            onTapCancel: stop,
            onVerticalDragStart: (d) => update(d.globalPosition),
            onVerticalDragUpdate: (d) => update(d.globalPosition),
            onVerticalDragEnd: (_) => stop(),
            onVerticalDragCancel: stop,
            child: AnimatedBuilder(
              animation: _reveal,
              builder: (context, _) {
                final r = _reveal.value; // 0=静默 1=按住
                final active = _active;
                return Stack(
                  clipBehavior: Clip.none,
                  children: [
                    // 字母条胶囊:常态半透明可见(可发现),按住渐深。
                    Positioned.fill(
                      child: Center(
                        child: Container(
                          width: _railW,
                          height: slot * n + vPad,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: context.pageControlFill.withValues(
                              alpha: .55 + .41 * r,
                            ),
                            borderRadius: BorderRadius.circular(_railW / 2),
                            border: Border.all(
                              color: scheme.outlineVariant.withValues(
                                alpha: .5 * (1 - r),
                              ),
                              width: .5,
                            ),
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              for (var i = 0; i < n; i++)
                                SizedBox(
                                  height: slot,
                                  child: Center(
                                    child: _letter(i, active, r, scheme),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    // 气泡:向左弹出当前字母,尾巴指向字母条;
                    // 竖向随命中槽滑动(AnimatedPositioned),按住/松手淡入淡出。
                    if (active >= 0 && active < n)
                      AnimatedPositioned(
                        duration: const Duration(milliseconds: 65),
                        curve: Curves.easeOut,
                        right: _railW + 6,
                        top: bandTop + (active + 0.5) * slot - _bubbleR,
                        child: Opacity(
                          opacity: r.clamp(0.0, 1.0),
                          child: Transform.scale(
                            scale:
                                .6 +
                                .4 *
                                    Motion.snappy.transform(
                                      r.clamp(0.0, 1.0),
                                    ),
                            alignment: Alignment.centerRight,
                            child: _LetterBubble(
                              widget.letters[active],
                              color: scheme.primary,
                              fg: scheme.onPrimary,
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          );
        },
      ),
    );
  }

  /// 单个字母:离命中点越近越大越亮(放大波),幅度乘 [r] 让它随按住淡入淡出。
  Widget _letter(int i, int active, double r, ColorScheme scheme) {
    final dist = active < 0 ? 999.0 : (i - active).abs().toDouble();
    final prox = (1 - dist / 2.6).clamp(0.0, 1.0) * r; // 命中点 ±2~3 个字母的邻域
    return Transform.scale(
      scale: 1 + .5 * prox,
      child: Text(
        widget.letters[i],
        style: TextStyle(
          fontSize: 10.5,
          height: 1,
          fontWeight: FontWeight.w800,
          color: Color.lerp(scheme.onSurfaceVariant, scheme.primary, prox),
        ),
      ),
    );
  }
}

/// 字母气泡:圆形 + 右向小尾巴(指向字母条),软阴影浮起。
class _LetterBubble extends StatelessWidget {
  const _LetterBubble(this.letter, {required this.color, required this.fg});

  final String letter;
  final Color color;
  final Color fg;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _BubblePainter(color),
      child: SizedBox(
        width: 54,
        height: 46,
        // 尾巴占右 8px,文字回退到圆心。
        child: Padding(
          padding: const EdgeInsets.only(right: 8),
          child: Center(
            child: Text(
              letter,
              style: TextStyle(
                fontSize: 22,
                height: 1,
                fontWeight: FontWeight.w800,
                color: fg,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _BubblePainter extends CustomPainter {
  const _BubblePainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final r = size.height / 2;
    final center = Offset(r, r);
    final body = Path()..addOval(Rect.fromCircle(center: center, radius: r));
    final tail = Path()
      ..moveTo(center.dx + r - 7, center.dy - 9)
      ..lineTo(size.width, center.dy)
      ..lineTo(center.dx + r - 7, center.dy + 9)
      ..close();
    final shape = Path.combine(PathOperation.union, body, tail);
    canvas.drawShadow(shape, Colors.black.withValues(alpha: .4), 4, false);
    canvas.drawPath(
      shape,
      Paint()
        ..color = color
        ..isAntiAlias = true,
    );
  }

  @override
  bool shouldRepaint(covariant _BubblePainter old) => old.color != color;
}
