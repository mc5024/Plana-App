import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/ui/app_modals.dart';
import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/store/ui_prefs.dart';
import '../../../core/ui/fast_scroll_handle.dart';
import '../../../core/ui/pinch_columns.dart';
import '../../../core/ui/scroll_memory.dart';
import '../../generate/widgets/common.dart' show hintSnack;
import 'codex_block.dart';
import 'codex_card.dart';
import 'codex_community.dart';
import 'codex_community_home.dart';
import 'codex_community_view.dart';
import 'codex_favorites.dart';
import 'codex_masonry.dart';
import 'codex_models.dart';
import 'codex_providers.dart';
import 'codex_sheets.dart';
import '../../../l10n/l10n.dart';
import '../../../core/ui/expressive/loading_indicator.dart';
import '../../../core/ui/expressive/empty_art.dart';

/// 法典浏览器:灵感页选中「法典」分类时的正文。
/// 顶部选法典 + 来源;下面搜索 + 顶级分类筛选 + 双列瀑布流。只读,点词条看详情。
class CodexView extends ConsumerStatefulWidget {
  const CodexView({super.key});

  @override
  ConsumerState<CodexView> createState() => _CodexViewState();
}

const _edge = 14.0;
const _gap = 10.0;

/// 瀑布流默认列数;捏合可在 1 ~ 4 列之间换。偏好里与标签库四类同表,键 `codex`。
const _kCols = 2;
const _kColsKey = 'codex';

/// 社区绘集的列数另记一份:卡片带图下文字、长图裁 3:4,和法典例图不是一个密度。
/// 没捏过时按窗口宽给(手机 2 列,iPad 竖屏 4 列,横屏 5 ~ 6 列),最多 6 列。
const _kCommunityColsKey = 'codex_community';
const _kCommunityMaxCols = 6;

class _CodexViewState extends ConsumerState<CodexView>
    with SingleTickerProviderStateMixin, PinchColumnsMixin {
  String _search = '';
  List<String> _catPath = const []; // 分类树选中路径(空=全部;前缀匹配词条 path)
  Timer? _debounce;
  bool _introScheduled = false; // 首次说明弹窗本会话是否已排期(防重复弹)
  final _masonry = CodexMasonry(gap: _gap);

  /// 正在显示的是哪一部(build 时定下)。换法典时按它把当前状态存回原主。
  String? _viewId;

  /// 每部法典各记各的搜索词与分类筛选,换走再换回来原样还原。
  /// 滚动位置记在 [ScrollMemory] 里,键带法典 id。
  final _views = <String, ({String search, List<String> cat})>{};

  late final _scroll = MemoScrollController.keyed(
    () => 'inspiration.codex.${_viewId ?? ''}',
  );

  // ---- 社区绘集(只在选中它时用得上;换走再回来原样保留) ----
  CommunitySort _sort = CommunitySort.latest;
  CommunityFilter _facets = const CommunityFilter();

  /// 随机刷图的种子:每次选「随机刷图」、下拉刷新时换一个。
  int _seed = 0;

  /// 社区绘集不落盘,隔这么久再进来就重拉一遍(原站 30 秒)。
  static const _communityStale = Duration(seconds: 30);

  @override
  void initState() {
    super.initState();
    // 画廊来源切走再切回来 = 这层重建:当时选的若是社区绘集,看看是否该重拉
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ref.read(selectedCodexProvider) == communityCodexId) {
        _maybeRefreshCommunity();
      }
    });
  }

  void _maybeRefreshCommunity() {
    final at = ref.read(codexDataProvider(communityCodexId)).value?.fetchedAt;
    if (at != null && DateTime.now().difference(at) > _communityStale) {
      ref.invalidate(codexDataProvider(communityCodexId));
    }
  }

  /// 下拉刷新:重拉接口(随机刷图顺带换一批)。拉不到就留着刚才那份,
  /// 提示一句 —— provider 出错时界面照旧显示旧数据(skipError)。
  Future<void> _refreshCommunity() async {
    if (_sort == CommunitySort.random) setState(_reseed);
    ref.invalidate(codexDataProvider(communityCodexId));
    try {
      await ref.read(codexDataProvider(communityCodexId).future);
    } catch (_) {
      if (mounted) {
        hintSnack(
          context,
          context.l10n.communityRefreshFailed,
          icon: Icons.wifi_off_outlined,
        );
      }
    }
  }

  void _reseed() => _seed = math.Random().nextInt(1 << 32);

  /// 换排序 / 筛选:列表整批换了,回到顶上从头看(停在半截看到的是新顺序的中段)。
  void _toTop() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _setSort(CommunitySort s) {
    setState(() {
      _sort = s;
      if (s == CommunitySort.random) _reseed();
    });
    _toTop();
  }

  void _setFacets(CommunityFilter f) {
    if (!mounted) return;
    setState(() => _facets = f);
    _toTop();
  }

  /// 搜索框要能被程序清空(换法典时),所以不能是裸 TextField。
  final _searchCtrl = TextEditingController();

  @override
  void dispose() {
    _debounce?.cancel();
    _searchCtrl.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // ---- 双指捏合改列数(见 PinchColumnsMixin) ----

  /// 眼下的网格按社区绘集的版式排(列数另记、上限更高)。换法典时先改它再
  /// [jumpGridColumns],夹取才按目标那边的上限。
  late bool _communityGrid =
      ref.read(selectedCodexProvider) == communityCodexId;

  int _savedColumns(bool community) {
    final prefs = ref.read(uiPrefsProvider).inspirationColumns;
    if (!community) return prefs[_kColsKey] ?? _kCols;
    final saved = prefs[_kCommunityColsKey];
    if (saved != null) return saved;
    // initState 里还拿不到 MediaQuery,直接问窗口
    final view = WidgetsBinding.instance.platformDispatcher.views.firstOrNull;
    final w = view == null
        ? 0.0
        : view.physicalSize.width / view.devicePixelRatio;
    return (w / 200).floor().clamp(2, _kCommunityMaxCols);
  }

  @override
  int get initialGridColumns => _savedColumns(_communityGrid);

  @override
  int get minGridColumns => 1;

  @override
  int get maxGridColumns => _communityGrid ? _kCommunityMaxCols : 4;

  @override
  ScrollController get pinchScrollController => _scroll;

  @override
  void onGridColumnsChanged(int cols) {
    final key = _communityGrid ? _kCommunityColsKey : _kColsKey;
    ref
        .read(uiPrefsProvider.notifier)
        .patch(
          (p) => p.copyWith(
            inspirationColumns: {...p.inspirationColumns, key: cols},
          ),
        );
  }

  void _onSearch(String v) {
    _debounce?.cancel();
    // 上万词条,逐键过滤会卡;250ms 防抖
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (mounted) setState(() => _search = v);
    });
  }

  String _resolveSelectedId(List<CodexMeta> index) =>
      resolveSelectedCodex(index, ref.watch(selectedCodexProvider)).id;

  CodexData? _filtData;
  CodexBlock? _filtBlock;
  String? _filtSearch;
  List<String>? _filtCat;
  List<CodexEntry> _filtResult = const [];

  List<CodexEntry> _filtered(CodexData d, CodexBlock block) {
    // 社区绘集另有筛选维度(_facets / _sort / _seed),不进下面那份缓存
    if (isCommunityCodex(d.meta.id)) {
      return communityArrange(
        [
          for (final e in d.entries)
            if (_underCat(e) &&
                !block.hides(e.path) &&
                _facets.accepts(e) &&
                communityMatches(e, _search))
              e,
        ],
        _sort,
        seed: _seed,
      );
    }
    if (identical(d, _filtData) &&
        identical(block, _filtBlock) &&
        _search == _filtSearch &&
        listEquals(_catPath, _filtCat)) {
      return _filtResult;
    }
    final q = _search.trim().toLowerCase();
    _filtData = d;
    _filtBlock = block;
    _filtSearch = _search;
    _filtCat = List.of(_catPath);
    return _filtResult = d.onePerArtist([
      for (final e in d.entries)
        if (_underCat(e) &&
            !block.hides(e.path) &&
            (q.isEmpty ||
                e.title.toLowerCase().contains(q) ||
                e.tags.toLowerCase().contains(q) ||
                e.characters.any((c) => c.prompt.toLowerCase().contains(q))))
          e,
    ]);
  }

  /// 分类弹层数条数用的整部词条(一位画师算一条);按法典数据缓存。
  CodexData? _browseFor;
  List<CodexEntry> _browse = const [];
  List<CodexEntry> _browseEntries(CodexData d) {
    if (!identical(d, _browseFor)) {
      _browseFor = d;
      _browse = d.onePerArtist(d.entries);
    }
    return _browse;
  }

  bool _underCat(CodexEntry e) => codexPathUnder(e.path, _catPath);

  @override
  Widget build(BuildContext context) {
    // 换法典:当前这部的搜索与分类存回它名下,换上目标那部上次的(没去过就是空)。
    // 选择器在外层顶栏,靠 provider 联动。
    //
    // 搜索不能跨法典带过去:新法典多半一条都匹配不上,切过去只看到「没有匹配的
    // 词条」,没人会想到是上面那个旧关键词在过滤。输入框文本、过滤用的 _search、
    // 以及**防抖里压着的那次**三样一起换(不取消的话它会在切换后才落地,把旧
    // 关键词写进新法典)。滚动位置不用管:网格按法典 id 换 key 重建,从那部的
    // 账上落位。
    ref.listen(selectedCodexProvider, (_, next) {
      if (!mounted || next == null || next == _viewId) return;
      _debounce?.cancel();
      final from = _viewId;
      if (from != null) {
        _views[from] = (search: _searchCtrl.text, cat: _catPath);
      }
      final to = _views[next];
      _searchCtrl.text = to?.search ?? '';
      setState(() {
        _catPath = to?.cat ?? const [];
        _search = to?.search ?? '';
      });
      final community = next == communityCodexId;
      if (community != _communityGrid) {
        _communityGrid = community;
        jumpGridColumns(_savedColumns(community));
      }
      if (community) _maybeRefreshCommunity();
    });
    final indexAsync = ref.watch(codexIndexProvider);
    return indexAsync.when(
      loading: () => const CenteredLoading(),
      error: (e, _) => _error(
        context.l10n.codexIndexFailed,
        () => ref.invalidate(codexIndexProvider),
      ),
      data: (index) {
        if (index.isEmpty) return _msg(context.l10n.noCodex);
        final books = codexBooksOf(index);
        final selId = _viewId = _resolveSelectedId(books);
        final meta = books.firstWhere((m) => m.id == selId);
        // 首次进入法典功能:读盘确认为「没读过」时弹一次说明。
        if (ref.watch(codexIntroProvider) == false) _maybeShowIntro();
        return _body(index, meta);
      },
    );
  }

  /// 首次进入弹一次说明(post-frame 起弹,防重入)。
  void _maybeShowIntro() {
    if (_introScheduled) return;
    _introScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _showIntroDialog();
    });
  }

  void _showIntroDialog() {
    showAppDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        icon: Icon(Icons.menu_book_outlined, color: context.scheme.primary),
        title: Text(context.l10n.codexSource),
        content: SelectableText(
          context.l10n.codexAbout,
          style: context.texts.bodyMedium,
        ),
        actions: [
          TextButton(
            onPressed: () {
              ref.read(codexIntroProvider.notifier).ack();
              Navigator.pop(ctx);
              launchUrl(
                Uri.parse('https://novelai.quicktagcloud.com/'),
                mode: LaunchMode.externalApplication,
              );
            },
            child: Text(context.l10n.sourcesThanks),
          ),
          FilledButton(
            onPressed: () {
              ref.read(codexIntroProvider.notifier).ack();
              Navigator.pop(ctx);
            },
            child: Text(context.l10n.gotIt),
          ),
        ],
      ),
    );
  }

  Widget _body(List<CodexMeta> index, CodexMeta meta) {
    final dataAsync = ref.watch(codexDataProvider(meta.id));
    // 索引后台刷新出新版本时,新数据到手前继续显示旧的
    return dataAsync.when(
      skipLoadingOnReload: true,
      skipError: true,
      loading: () => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const LoadingIndicator(),
            const SizedBox(height: 12),
            Text(
              isCommunityCodex(meta.id)
                  ? context.l10n.communityLoading
                  : context.l10n.loadingEntries(meta.entryCount),
              style: context.texts.bodySmall!.copyWith(
                color: context.scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
      error: (e, _) => _error(
        context.l10n.codexLoadFailed,
        () => ref.invalidate(codexDataProvider(meta.id)),
      ),
      data: (d) {
        // 词条到手就把这部的中文对照也拉上:点开详情时表多半已就绪,芯片不用
        // 先出离线词库的译名、再被对照表换一遍字。listen 不 watch —— 表到了
        // 这层不用重建。
        ref.listen(codexTagZhProvider(meta.id), (_, _) {});
        // 正选着的分类被屏蔽了:退回全部
        ref.listen(codexBlockProvider(meta.id), (_, b) {
          if (b.hides(_catPath)) setState(() => _catPath = const []);
        });
        final block = ref.watch(codexBlockProvider(meta.id));
        final media =
            ref.watch(codexMediaProvider).value ?? CodexMedia.fallback;
        final entries = _filtered(d, block);
        final community = isCommunityCodex(meta.id);
        // 首页(最新公开、没分类没筛选没搜索):瀑布流开头挂今日精选和活跃创作者
        final home =
            community &&
                _sort == CommunitySort.latest &&
                !_facets.active &&
                _search.trim().isEmpty &&
                _catPath.isEmpty
            ? _communityHome(d)
            : null;
        // 宽屏把排序和分类 / 筛选 / 收藏并成一行,省出一整行给卡片
        final oneRow = community && MediaQuery.sizeOf(context).width >= 720;
        return Column(
          children: [
            _searchRow(community: community),
            if (community && !oneRow)
              Padding(
                padding: const EdgeInsets.fromLTRB(_edge, 8, _edge, 0),
                child: CommunitySortTabs(value: _sort, onChanged: _setSort),
              ),
            _filterBar(d, meta, media, entries, block, sortTabs: oneRow),
            Expanded(
              child: entries.isEmpty
                  ? (community
                        ? _communityEmpty()
                        : _msg(
                            _search.isNotEmpty
                                ? context.l10n.noMatchingEntries
                                : context.l10n.noEntries,
                          ))
                  : _grid(
                      meta,
                      media,
                      entries,
                      community: community,
                      home: home,
                      allEntries: d.entries,
                      onRefresh: community ? _refreshCommunity : null,
                    ),
            ),
          ],
        );
      },
    );
  }

  Widget _searchRow({bool community = false}) {
    // 选法典单独一行当标题,搜索框占满整行
    return Padding(
      padding: const EdgeInsets.fromLTRB(_edge, 4, _edge, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const CodexPickerButton(),
          const SizedBox(height: 4),
          SizedBox(
            height: 40,
            child: TextField(
              controller: _searchCtrl,
              onChanged: _onSearch,
              textAlignVertical: TextAlignVertical.center,
              decoration: InputDecoration(
                isDense: true,
                hintText: community
                    ? context.l10n.communitySearchHint
                    : context.l10n.searchTitlePromptHint,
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
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 筛选行:分类树入口(全部分类栏)+ 右侧收藏 / 随机。上下外边距相等。
  /// 分类按钮用 Expanded 占左、右侧两枚自然宽靠右——单个 Expanded 吸掉所有
  /// 余量,右侧才会真正贴右(Flexible + Spacer 双 flex 会把余量甩到行尾)。
  Widget _filterBar(
    CodexData d,
    CodexMeta meta,
    CodexMedia media,
    List<CodexEntry> entries,
    CodexBlock block, {
    bool sortTabs = false,
  }) {
    final tree = d.effectiveTree;
    final community = isCommunityCodex(meta.id);
    return Padding(
      padding: const EdgeInsets.fromLTRB(_edge, 8, _edge, 8),
      child: Row(
        children: [
          if (sortTabs) ...[
            Flexible(
              flex: 3,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: CommunitySortTabs(value: _sort, onChanged: _setSort),
              ),
            ),
            const SizedBox(width: 12),
          ],
          Expanded(
            flex: 2,
            child: tree.isNotEmpty
                ? Align(
                    alignment: Alignment.centerLeft,
                    child: _catButton(d, meta, block),
                  )
                : const SizedBox.shrink(),
          ),
          if (community) ...[
            CommunityFilterButton(
              count: _facets.count,
              onTap: () => showCommunityFilterSheet(
                context,
                entries: d.entries,
                value: _facets,
                onChanged: _setFacets,
              ),
            ),
            const SizedBox(width: 8),
          ],
          _favButton(),
          // 社区绘集有「随机刷图」那一段,不再另放抽一条的按钮
          if (!community) ...[
            const SizedBox(width: 8),
            _randomButton(meta, media, entries),
          ],
        ],
      ),
    );
  }

  /// 收藏入口:进去是收藏夹(跨法典,不受当前筛选影响)。独立 Consumer 隔离重建。
  Widget _favButton() => const _CodexFavButton();

  /// 分类胶囊:点开层级树选;已选时显示末级名 + 清除叉,主色实底标记。
  /// 有屏蔽生效时名字后带闭眼 + 屏蔽数。
  Widget _catButton(CodexData d, CodexMeta meta, CodexBlock block) {
    final scheme = context.scheme;
    final on = _catPath.isNotEmpty;
    final label = on ? _catPath.last : context.l10n.allCategories;
    return Material(
      color: on ? scheme.primary : context.pageControlFill,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () async {
          final picked = await showCodexCategorySheet(
            context,
            meta.id,
            d.effectiveTree,
            _catPath,
            _browseEntries(d),
          );
          if (picked != null && mounted) setState(() => _catPath = picked);
        },
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.account_tree_outlined,
                size: 15,
                color: on ? scheme.onPrimary : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.texts.labelMedium!.copyWith(
                    fontWeight: FontWeight.w600,
                    color: on ? scheme.onPrimary : scheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (block.active) ...[
                const SizedBox(width: 6),
                Icon(
                  Icons.visibility_off_outlined,
                  size: 14,
                  color: on ? scheme.onPrimary : scheme.primary,
                ),
                const SizedBox(width: 3),
                Text(
                  '${block.paths.length}',
                  style: mono(
                    context,
                    size: 11,
                    color: on ? scheme.onPrimary : scheme.primary,
                  ),
                ),
              ],
              const SizedBox(width: 4),
              if (on)
                InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => setState(() => _catPath = const []),
                  child: Icon(Icons.close, size: 16, color: scheme.onPrimary),
                )
              else
                Icon(
                  Icons.keyboard_arrow_down,
                  size: 18,
                  color: scheme.onSurfaceVariant,
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// 随机按钮:从当前筛选出的词条里随机抽一条,弹详情并可「继续抽」。
  Widget _randomButton(
    CodexMeta meta,
    CodexMedia media,
    List<CodexEntry> entries,
  ) {
    final scheme = context.scheme;
    return Material(
      color: context.pageControlFill,
      borderRadius: BorderRadius.circular(20),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () {
          if (entries.isEmpty) {
            hintSnack(
              context,
              context.l10n.nothingToDraw,
              icon: Icons.casino_outlined,
            );
            return;
          }
          showCodexRandomSheet(context, meta, media, entries);
        },
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.casino_outlined,
                size: 15,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                context.l10n.random,
                style: context.texts.labelMedium!.copyWith(
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 社区绘集首页顶上那两块的料:今日精选一张、投稿最多的几位创作者。
  /// 创作者按这份数据缓存(数一遍全部投稿)。
  ({CodexEntry? hero, List<CommunityCreator> creators}) _communityHome(
    CodexData d,
  ) {
    if (!identical(d, _creatorsFor)) {
      _creatorsFor = d;
      _creators = communityCreators(d.entries);
    }
    return (
      hero: communitySpotlight(d.entries, DateTime.now()),
      creators: _creators,
    );
  }

  CodexData? _creatorsFor;
  List<CommunityCreator> _creators = const [];

  /// 瀑布流。几何见 [CodexMasonryLayout];捏合与过渡只重建 pinchBuilder 里那一块,
  /// 上面的筛选(上万条逐条比对)不跟着每帧重跑。
  ///
  /// 社区绘集换一套版式(见 codex_community_home):卡片图下带字、长图裁 3:4,
  /// 首页时瀑布流开头先排精选大图和创作者两块,占下标 0、1,词条接在后面。
  Widget _grid(
    CodexMeta meta,
    CodexMedia media,
    List<CodexEntry> entries, {
    bool community = false,
    ({CodexEntry? hero, List<CommunityCreator> creators})? home,
    List<CodexEntry> allEntries = const [],
    Future<void> Function()? onRefresh,
  }) => pinchLayer(
    child: FastScrollHandle(
      child: pinchBuilder((_) {
        // 例图按落定列数下的列宽解码(gridColumns 在换档过渡中是起点那一档)
        final cols = gridColumns;
        final size = MediaQuery.sizeOf(context);
        final decodeW = (size.width - _edge * 2 - _gap * (cols - 1)) / cols;
        final hero = home?.hero;
        final creators = home?.creators ?? const <CommunityCreator>[];
        final scale = community ? communityTextScale(context) : 1.0;
        // 精选大图不高过大半屏,底下总得露出一排卡片
        final maxHero = math.max(320.0, size.height * .62);
        final style = community
            ? MasonryStyle(
                key: (hero?.id, creators.length, scale, maxHero),
                minAspect: communityMinAspect,
                footer: (w) => communityFooterHeight(w, scale),
                leads: (n) => communityLeads(
                  n,
                  hero: hero,
                  creators: creators.length,
                  textScale: scale,
                  maxHeroHeight: maxHero,
                ),
              )
            : const MasonryStyle();
        final leads = <Widget>[
          if (hero != null)
            CommunityHero(
              codex: meta,
              entry: hero,
              media: media,
              onOpen: () {
                final i = entries.indexOf(hero);
                showCodexDetailSheet(
                  context,
                  meta,
                  media,
                  entries: i < 0 ? [hero] : entries,
                  index: i < 0 ? 0 : i,
                );
              },
            ),
          if (creators.isNotEmpty)
            CommunityCreators(
              creators: creators,
              onPick: (c) => _setFacets(
                _facets.copyWith(author: c.key, authorName: c.name),
              ),
              onSeeAll: () => showCommunityFilterSheet(
                context,
                entries: allEntries,
                value: _facets,
                onChanged: _setFacets,
              ),
            ),
        ];
        final view = CustomScrollView(
          key: ValueKey(meta.id), // 换法典即换一份列表,从那部的滚动账上落位
          controller: _scroll,
          physics: pinchPhysics(const AlwaysScrollableScrollPhysics()),
          slivers: [
            // 顶部不留边:筛选行自带下外边距,再留一道就叠出双倍空隙
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(_edge, 0, _edge, _gap),
              sliver: SliverGrid(
                gridDelegate: zoomGridDelegate(
                  (n) => _masonry.delegate(entries, n, style: style),
                ),
                delegate: SliverChildBuilderDelegate((_, i) {
                  if (i < leads.length) return leads[i];
                  final k = i - leads.length;
                  // 详情页左右滑动就在当前筛选出的这一整批里翻
                  void open() => showCodexDetailSheet(
                    context,
                    meta,
                    media,
                    entries: entries,
                    index: k,
                  );
                  return community
                      ? CommunityCard(
                          codex: meta,
                          entry: entries[k],
                          media: media,
                          decodeWidth: decodeW,
                          onTap: open,
                        )
                      : CodexCard(
                          codex: meta,
                          entry: entries[k],
                          media: media,
                          decodeWidth: decodeW,
                          onTap: open,
                        );
                }, childCount: leads.length + entries.length),
              ),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 20)),
          ],
        );
        return onRefresh == null
            ? view
            : RefreshIndicator(onRefresh: onRefresh, child: view);
      }),
    ),
  );

  /// 社区绘集一条都没有:本周精选空着时说「这周还没有」;有筛选时给个一键清除。
  Widget _communityEmpty() {
    final scheme = context.scheme;
    final filtered =
        _facets.active || _catPath.isNotEmpty || _search.trim().isNotEmpty;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          EmptyArt(
            _sort == CommunitySort.featured && !filtered
                ? Icons.auto_awesome_outlined
                : Icons.filter_alt_off_outlined,
            size: 80,
          ),
          const SizedBox(height: 16),
          Text(
            _sort == CommunitySort.featured && !filtered
                ? context.l10n.communityNoWeekly
                : context.l10n.communityNoMatch,
            style: context.texts.bodyMedium!.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          if (_facets.active || _catPath.isNotEmpty) ...[
            const SizedBox(height: 10),
            FilledButton.tonal(
              onPressed: () => setState(() {
                _facets = const CommunityFilter();
                _catPath = const [];
              }),
              style: context.pageTonalStyle,
              child: Text(context.l10n.communityClearFilters),
            ),
          ],
        ],
      ),
    );
  }

  Widget _error(String text, VoidCallback onRetry) {
    final scheme = context.scheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          EmptyArt(Icons.cloud_off_outlined, size: 80),
          const SizedBox(height: 16),
          Text(
            text,
            style: context.texts.bodyMedium!.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 10),
          FilledButton.tonal(
            onPressed: onRetry,
            style: context.pageTonalStyle,
            child: Text(context.l10n.retry),
          ),
        ],
      ),
    );
  }

  Widget _msg(String text) {
    final scheme = context.scheme;
    return Center(
      child: Text(
        text,
        style: context.texts.bodyMedium!.copyWith(
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

/// 收藏夹入口胶囊:单独订阅收藏计数,切换收藏不触发整页瀑布流重建。
class _CodexFavButton extends ConsumerWidget {
  const _CodexFavButton();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final n = ref.watch(codexFavKeysProvider.select((s) => s.length));
    return Material(
      color: context.pageControlFill,
      borderRadius: BorderRadius.circular(20),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => showCodexFavoritesSheet(context),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                n > 0 ? Icons.star_rounded : Icons.star_outline_rounded,
                size: 16,
                color: n > 0 ? scheme.primary : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Text(
                context.l10n.favorites,
                style: context.texts.labelMedium!.copyWith(
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              if (n > 0) ...[
                const SizedBox(width: 5),
                Text(
                  '$n',
                  style: mono(context, size: 11, color: scheme.primary),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

Widget _miniTag(BuildContext context, String label, Color color) => Container(
  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
  decoration: BoxDecoration(
    color: color.withValues(alpha: .16),
    borderRadius: BorderRadius.circular(6),
  ),
  child: Text(
    label,
    style: context.texts.labelSmall!.copyWith(
      color: color,
      fontWeight: FontWeight.w700,
    ),
  ),
);

/// 解析当前应显示的法典:选过就用选中项,否则取索引首个非 R18(退而取首个)。
CodexMeta resolveSelectedCodex(List<CodexMeta> index, String? sel) {
  if (sel != null) {
    for (final m in index) {
      if (m.id == sel) return m;
    }
  }
  // 默认不落在社区绘集上:它要现拉,也不是「一部法典」
  final sfw = index.where((m) => !m.nsfw && !isCommunityCodex(m.id));
  return sfw.isNotEmpty ? sfw.first : index.first;
}

/// 「选择主法典」:法典页搜索框上面那行标题,写当前法典名与条数,点开换法典。
/// 换法典只改 [selectedCodexProvider],正文的分类筛选由 CodexView 监听联动重置。
class CodexPickerButton extends ConsumerWidget {
  const CodexPickerButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final index = ref.watch(codexIndexProvider).value;
    if (index == null || index.isEmpty) return const SizedBox(height: 40);
    final books = codexBooksOf(index);
    final meta = resolveSelectedCodex(books, ref.watch(selectedCodexProvider));
    final community = isCommunityCodex(meta.id);
    // 社区绘集的条数不在索引里,等数据回来再写;回来之前这里空着
    final communityCount = community
        ? ref.watch(codexDataProvider(communityCodexId)).value?.entries.length
        : null;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () async {
        final id = await showCodexPickerSheet(context, books, meta.id);
        if (id != null) {
          ref.read(selectedCodexProvider.notifier).select(id);
        }
      },
      child: SizedBox(
        height: 40,
        child: Row(
          children: [
            Icon(Icons.menu_book_outlined, size: 19, color: scheme.primary),
            const SizedBox(width: 8),
            // 整行都给了标题:写全名(选择器里那个是缩短的)。标题与箭头一组
            // 吃掉条数以外的全部宽度 —— Flexible 配 Spacer 会把余量对半分,
            // 标题只拿得到一半
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      meta.title.isNotEmpty ? meta.title : meta.displayTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.texts.titleMedium!.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  if (meta.nsfw) ...[
                    const SizedBox(width: 6),
                    _miniTag(context, 'R18', scheme.error),
                  ],
                  if (community) ...[
                    const SizedBox(width: 6),
                    _miniTag(
                      context,
                      context.l10n.communityLive,
                      scheme.primary,
                    ),
                  ],
                  const SizedBox(width: 2),
                  Icon(
                    Icons.keyboard_arrow_down,
                    size: 20,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Text(
              community
                  ? (communityCount == null
                        ? ''
                        : context.l10n.communityWorksN(communityCount))
                  : context.l10n.itemsN(meta.entryCount),
              style: context.texts.labelMedium!.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
