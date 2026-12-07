import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ui/share_sheet.dart';

import '../../core/store/app_stores.dart';
import '../../core/theme/app_skin.dart';
import '../../core/theme/app_theme.dart';
import '../../core/ui/fade_rise.dart';
import '../cloud_gallery/cloud_gallery_state.dart';
import '../generate/generation_controller.dart';
import '../generate/widgets/common.dart' show hintSnack;
import '../inpaint/inpaint_overlay.dart';
import '../shell/shell_state.dart';
import 'albums/album_state.dart';
import 'albums/album_ui.dart';
import 'gallery_state.dart';
import 'models.dart';
import 'save_settings.dart';
import 'share_pipeline.dart';
import 'widgets/film_strip.dart';
import 'widgets/gallery_grid_sheet.dart';
import 'widgets/result_canvas.dart';
import 'widgets/result_thumb.dart';
import '../../l10n/l10n.dart';
import '../../core/ui/expressive/empty_art.dart';
import 'widgets/canvas_flight.dart';

/// 图库页:上方结果画布(大图 + 操作轨 + seed)、下方历史胶片条。
/// 生成链路产出的结果落在这里查看与二次操作。
/// keep-alive:切去其他 tab 再回来,胶片条滚动位置、重绘编辑面板(遮罩等)原样保留。
///
/// 画布是一条真正的 PageView(一页一张,与胶片条同序:0=最新在左,左滑看更旧),
/// 图跟手走、松手吸附 —— 以前那套「raw pointer 认快滑 + 自己放一段推移动画」的
/// 假翻页已删。shell 的 tab 横滑同时关掉了,横向手势这一层现在归画布独占。
class GalleryPage extends ConsumerStatefulWidget {
  const GalleryPage({super.key, this.tabletMode = false, this.onShowWall});

  /// 横屏平板工作台:历史记录放到右侧可收起栏,把竖向空间完整留给画布。
  final bool tabletMode;

  /// 横屏平板的图库页(见 TabletGalleryTab):大图之上还有一层整页瀑布流,
  /// 给了它画布左上角就多一颗「回瀑布流」。工作台里那份画布不给。
  final VoidCallback? onShowWall;

  @override
  ConsumerState<GalleryPage> createState() => _GalleryPageState();
}

/// 图库的一次性引导。提示过就记在 `settings.json`,不再打扰。
///
/// **一次只提一条**:hintSnack 是全局单例,后一条会把前一条顶掉;而且一进
/// 图库连弹两条本身就很吵。按下面的顺序挑第一条没提过的,剩下的等下次进
/// 图库(下次冷启动)再说 —— 这两个手势都藏得深,不说没人发现,但也不急在
/// 同一秒说完。
const _kGalleryHints = <({String key, IconData icon})>[
  (key: 'hint_save_longpress', icon: Icons.download_outlined),
  (key: 'hint_strip_swipe', icon: Icons.swipe_up_outlined),
];

String _hintText(AppLocalizations l, String key) => switch (key) {
  'hint_save_longpress' => l.hintSaveLongPress,
  _ => l.hintStripSwipe,
};

class _GalleryPageState extends ConsumerState<GalleryPage>
    with AutomaticKeepAliveClientMixin {
  bool _hintChecked = false;
  bool _historyCollapsed = false;

  /// 最近一次成功显示的原图字节。切到尚未读盘的老图时先继续画它,
  /// 避免空窗期露占位;新图解码完由 gaplessPlayback 无缝换掉。
  Uint8List? _lastShown;
  String? _viewKey;

  /// 冷启动直接停在上次选中的那一页(索引查不到就落到最新一张)。
  late final int _initialPage = () {
    final s = ref.read(galleryViewProvider);
    final i = s.results.indexWhere((r) => r.id == s.selectedId);
    return i < 0 ? 0 : i;
  }();
  late final PageController _pv = PageController(
    initialPage: _initialPage,
    keepPage: false,
  );

  /// PageView **实际**停的页码,只由 [_onPageChanged] 写。build 里拿它和选中项
  /// 索引比对:不等 = 有人从外面改了选中(点胶片条/网格跳选、新图前插、删图后
  /// 索引平移),得把页跳过去。拖动切页来的两者天生一致,不会进这条路。
  int _pageAt = 0;

  /// 已排队等 post-frame 生效的跳页目标(去重,免得每帧都排一发)。
  int? _jumpTo;

  /// 同步页码只反映已有选中项，不能被当成用户改选来打断新图入库。
  bool _syncingPage = false;

  /// 当前这次滚动是不是手拖出来的(程序 jumpToPage 不算)。
  /// 只服务顶图层的抑制:手拖期间不许盖图,见 build 里 bridge 的注释。
  bool _userDrag = false;

  /// 上次预解码过的左右邻页字节。整页因别的缘故重建时邻页没变就不再
  /// precacheImage 一遍;弱引用,不替被 RAM 减负放掉的原图续命。
  List<WeakReference<Uint8List>> _precached = const [];

  @override
  void initState() {
    super.initState();
    _pageAt = _initialPage;
  }

  @override
  void dispose() {
    _pv.dispose();
    super.dispose();
  }

  @override
  bool get wantKeepAlive => true;

  /// 跳页只能在帧后做(build 里动 controller 会打断本帧布局)。空窗这一两帧
  /// 由 build 里的「顶图层」盖着,看不出断层。
  void _requestPage(int i) {
    if (_jumpTo == i) return;
    _jumpTo = i;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final t = _jumpTo;
      _jumpTo = null;
      if (!mounted || t == null) return;
      // jumpToPage 会同步派 ScrollUpdate → onPageChanged 把 _pageAt 校正过来
      if (_pv.hasClients && (_pv.page?.round() ?? -1) != t) {
        _syncingPage = true;
        try {
          _pv.jumpToPage(t);
        } finally {
          _syncingPage = false;
        }
      }
      // 兜底:目标页恰好已经是当前页(列表裁剪把页码挤过去了),或控制器还没
      // 挂上 —— 这两种都不会有 onPageChanged,得自己把 _pageAt 收平,
      // 否则 desynced 永远为真,顶图层就一直盖着撤不掉。
      if (_pageAt != t) setState(() => _pageAt = t);
    });
  }

  void _onPageChanged(int i) {
    // 程序 jumpToPage 也会走这里；只校正实际页码，不回写用户选择。
    // 否则新图前插导致的页码平移会增加 selectionRevision，阻止入库后选中新图。
    if (_pageAt != i) setState(() => _pageAt = i);
    if (_syncingPage || ref.read(galleryResultPreviewProvider) != null) return;
    final results = ref.read(galleryViewProvider).results;
    if (i < 0 || i >= results.length) return;
    ref.read(galleryProvider.notifier).select(results[i].id);
  }

  bool _onScroll(ScrollNotification n) {
    // 拖动全程(含松手后的吸附)标志位都是真:ScrollStart 只在拖动起手时发一次,
    // 惯性吸附不会再发,所以 ScrollEnd 之前一直有效。
    if (n is ScrollStartNotification) {
      _userDrag = n.dragDetails != null;
    } else if (n is ScrollEndNotification) {
      _userDrag = false;
    }
    return false;
  }

  /// 图库里有图了 → 提一条还没提过的引导(见 [_kGalleryHints])。
  /// 每进程只判一次(_hintChecked),真正的"提过没"以落盘的标记为准。
  void _maybeHint(bool hasImage) {
    if (_hintChecked || !hasImage) return;
    _hintChecked = true;
    final prefs = ref.read(prefsStoreProvider);
    for (final h in _kGalleryHints) {
      if (prefs.get(h.key) != null) continue;
      prefs.write(key: h.key, value: '1');
      // build 里不能直接弹 overlay,推到帧后
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          hintSnack(context, _hintText(context.l10n, h.key), icon: h.icon);
        }
      });
      return; // 一次一条
    }
  }

  void _shareResult(String id) {
    unawaited(_shareResultAsync(id));
  }

  Future<void> _shareResultAsync(String id) async {
    final result = ref
        .read(galleryProvider)
        .results
        .where((r) => r.id == id)
        .firstOrNull;
    if (result == null) return;
    final settings = await ref.read(saveSettingsProvider.future);
    final prepared = await prepareShareFiles(
      [result],
      store: ref.read(appStoresProvider).gallery,
      settings: settings,
    );
    if (!mounted || prepared.files.isEmpty) return;
    await shareFiles(context, prepared.files);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final history = ref.watch(galleryViewProvider);
    final scope = ref.watch(galleryBrowseAlbumProvider);
    final preview = ref.watch(galleryResultPreviewProvider);
    final previewImage = preview == null
        ? null
        : ref
              .watch(galleryProvider)
              .results
              .where((r) => r.id == preview.imageId)
              .firstOrNull;
    final state = previewImage == null
        ? history
        : GalleryState(results: [previewImage], selectedId: previewImage.id);
    final viewKey = '${scope ?? ''}/${previewImage?.id ?? ''}';
    final changedScope = _viewKey != viewKey;
    if (changedScope) {
      _viewKey = viewKey;
      _lastShown = null;
    }
    // 整页只关心「跟随那条在不在跑」「池子空不空」。逐帧的预览、进度与任务卡
    // 下沉到 _GenPreview / _FollowedPill / 胶片条外面那层 Consumer 各自订阅:
    // 每来一个流帧只重建那几块,分页画布、操作轨与邻页预取不跟着跑。
    final genBusy = ref.watch(genStatusProvider.select((g) => g.busy));
    final hasJobs = ref.watch(
      generationProvider.select((p) => p.jobs.isNotEmpty),
    );
    final inpaint = ref.watch(inpaintSessionProvider);
    final selected = state.selected;

    // 页面常驻,停在别的 tab 时也会重建:只在图库在前台时提引导
    final front = ref.watch(shellIndexProvider.select((i) => i == kTabGallery));
    _maybeHint(front && !state.isEmpty);

    // 空库:平板上仍要摆出三栏骨架(右侧历史栏是空的但可收起),
    // 手机就直接一张空态页。队列里有任务时不算空 —— 胶片条得留着看进度。
    if (!genBusy && state.isEmpty && inpaint == null && !hasJobs) {
      if (!widget.tabletMode) return const _EmptyGallery();
      return Row(
        children: [
          const Expanded(child: _EmptyGallery()),
          _TabletHistoryRail(
            collapsed: _historyCollapsed,
            results: const <ResultImage>[],
            selectedId: null,
            onToggle: () =>
                setState(() => _historyCollapsed = !_historyCollapsed),
            onSelect: (_) {},
            onDelete: (_) {},
          ),
        ],
      );
    }

    // 画布跟随哪条任务由任务池说了算(GenPool.selectedId):
    // 点历史缩略图 = 解除跟随(任务继续后台跑,进度在胶片条的卡上),
    // 点任务卡 = 跟随那一条。gen 就是被跟随那条的扁平视图,没跟随时它 idle。
    final showGen = genBusy;

    // 选中图字节不在内存(重启水合/RAM 减负)时按需从盘读。
    var selBytes = selected?.bytes;
    if (selBytes == null && selected != null) {
      selBytes = ref.watch(galleryImageProvider(selected.id)).value;
      // 原图只在云端:下载那几秒先垫缩略图(等比的,不是方形裁切),
      // 别让上一张图一直顶在画布上
      if (selBytes == null && ref.watch(cloudRemoteOnlyProvider(selected.id))) {
        selBytes = ref.watch(galleryThumbProvider(selected.id)).value;
      }
    }
    // 老图重启后 bytes 不在内存,要异步读原图;这段空窗以前掉回斜纹网格,
    // 就是「老图切换闪一下」的来源。**不能垫缩略图** —— 缩略图是 cover 方形
    // 裁切(256²),拉到全画布会变形又变回去,比斜纹更晃眼(实测反馈)。
    // 改为留住上一张已显示的原图,直到新图解码完成,视觉上完全无缝。
    if (selBytes != null) _lastShown = selBytes;
    final showChrome = !showGen && selected != null;

    final results = state.results;
    final selIdx = selected == null
        ? -1
        : results.indexWhere((r) => r.id == selected.id);

    // 左右邻页预取(不在内存的起读盘)+ 预解码(同引用字节命中 ImageCache)。
    // 拖到一半才起读盘的话,滑进来的是个空画框 —— 邻页必须提前备好。
    final neighbors = <WeakReference<Uint8List>>[];
    for (final k in [selIdx - 1, selIdx + 1]) {
      if (k < 0 || k >= results.length) continue;
      final nb =
          results[k].bytes ??
          ref.watch(galleryImageProvider(results[k].id)).value;
      if (nb == null) continue;
      neighbors.add(WeakReference(nb));
      if (!_precached.any((w) => identical(w.target, nb))) {
        precacheImage(MemoryImage(nb), context);
      }
    }
    _precached = neighbors;

    // 选中项被外面改了(点胶片条/网格跳选、新图前插、删图平移)→ 排一次跳页。
    final desynced = selIdx >= 0 && selIdx != _pageAt;
    if (desynced || changedScope) _requestPage(selIdx < 0 ? 0 : selIdx);

    // 顶图层:页码还没跟上的那一两帧、或老图字节还没读上来时,拿一张盖在
    // 分页画布上顶住 —— 优先当前选中的真身,退而求其次是上一张已显示的。
    //
    // **手拖期间一律不盖**:拖到过半就发 onPageChanged,此刻若入场页的字节碰巧
    // 还在读盘,盖上去的是上一张,等于把跟手的半页画面糊死,比露一格空画框糟得多。
    // 拖动时露空画框也几乎见不着 —— 邻页在上面预取过了。
    final bridge = !showGen && !_userDrag && (desynced || selBytes == null)
        ? (selBytes ?? _lastShown)
        : null;

    // 缩放态把翻页物理整个撤掉,横向拖动让回 InteractiveViewer 做平移。
    final zoomed = ref.watch(galleryZoomedProvider);

    final canvas = Stack(
      fit: StackFit.expand,
      children: [
        // 分页画布:一页一张结果,图跟手走、松手吸附。
        // 未缩放时横向拖动归 PageView(触摸 slop 18 先于
        // InteractiveViewer 的 pan slop 36 判定成立,竞技场稳赢);
        // 缩放后 physics 撤成 NeverScrollable,Scrollable 干脆不装
        // 拖动识别器,横向拖动整个让回去做平移。
        NotificationListener<ScrollNotification>(
          onNotification: _onScroll,
          child: PageView.builder(
            // 换相册 / 切进临时预览 = 整条列表换了,让 PageView 连控制器状态
            // 一起重建,免得旧页码被带到新列表上。
            key: ValueKey(viewKey),
            controller: _pv,
            physics: zoomed ? const NeverScrollableScrollPhysics() : null,
            itemCount: results.length,
            onPageChanged: _onPageChanged,
            itemBuilder: (_, i) => _ResultPage(result: results[i]),
          ),
        ),
        // 顶图层:跳页空窗 / 老图还没读上来时顶住,不露空画框
        if (bridge != null)
          IgnorePointer(
            child: GalleryImageLayer(
              bytes: bridge,
              width: selected?.width ?? 0,
              height: selected?.height ?? 0,
            ),
          ),
        // 生成视角:预览层盖住分页画布。预览没有邻居语义,不参与翻页;
        // 它自带 opaque 命中行为,底下的 PageView 拿不到指针,不会误翻。
        // 撤层那一帧,page 0 画的是同一份终帧字节(入库与预览同引用,
        // ImageCache 直接命中),所以「生成中 → 出图」照旧不闪。
        if (showGen)
          // 局部重绘流帧只是一块裁切区：以整张原图为底并贴回原位，
          // 保持预览与最终入库结果一致。
          _GenPreview(fallback: selBytes ?? _lastShown),
        // 手机操作轨叠在画布上;横屏平板改在画布下方独占一行,不遮图。
        if (!widget.tabletMode)
          AnimatedOpacity(
            duration: Motion.medium,
            curve: Motion.standard,
            opacity: showChrome ? 1 : 0,
            child: IgnorePointer(
              ignoring: !showChrome,
              child: selected != null
                  ? ResultChrome(result: selected)
                  : const SizedBox.shrink(),
            ),
          ),
        // 回整页瀑布流(只有横屏平板的图库页有这一层)。放在画布左上角:
        // 右侧是历史栏、下方是操作轨,左上角不压任何对当前图的操作。
        if (widget.onShowWall case final onShowWall?)
          Positioned(
            top: 10,
            left: 12,
            child: _CanvasRoundButton(
              key: const ValueKey('gallery-show-wall'),
              tooltip: '瀑布流',
              icon: Icons.dashboard_outlined,
              onPressed: onShowWall,
            ),
          ),
        // 进度胶囊:渐显+上滑进 / 渐隐+下滑出
        Positioned(
          left: 0,
          right: 0,
          bottom: 22,
          child: Center(
            child: RepaintBoundary(
              child: AnimatedSwitcher(
                duration: Motion.medium,
                switchInCurve: Motion.emphasized,
                switchOutCurve: Motion.standard,
                transitionBuilder: FadeRise.transition(dy: .5),
                // 切看历史图时胶囊让位(进度看占位卡),不挡图
                child: showGen
                    ? const _FollowedPill(key: ValueKey('pill'))
                    : const SizedBox.shrink(key: ValueKey('nopill')),
              ),
            ),
          ),
        ),
      ],
    );

    void selectResult(String id) {
      // 生成中点历史图 = 解除跟随(任务继续);平时就是普通选图
      ref.read(generationProvider.notifier).select(null);
      ref.read(galleryProvider.notifier).select(id);
    }

    // 删除是移进回收站,提示条上可撤销;撤销时删的正是选中那张就选回它
    void deleteResult(String id) {
      final gallery = ref.read(galleryProvider.notifier);
      final wasSelected = ref.read(galleryProvider).selectedId == id;
      gallery.deleteResults([id]);
      hintSnack(
        context,
        context.l10n.movedToTrash,
        icon: Icons.delete_outline,
        actionLabel: context.l10n.undo,
        onAction: () {
          if (gallery.restoreTrash([id]) > 0 && wasSelected) {
            gallery.select(id);
          }
        },
      );
    }

    // 存到**当前浏览范围之外**的图库后不走选图,而是进临时预览:顶上挂一条
    // 说明「已保存到哪本」的横条。手机和平板都摆在这(平板挂在画布与操作轨
    // 之间,手机挂在画布与胶片条之间),所以先把它抽出来。
    final savedBanner = previewImage == null || showGen
        ? null
        : Material(
            color: context.raisedFill(context.scheme.surfaceContainer),
            child: Row(
              children: [
                IconButton(
                  tooltip: context.l10n.backToHistory,
                  onPressed: () =>
                      ref.read(galleryResultPreviewProvider.notifier).clear(),
                  icon: const Icon(Icons.close),
                ),
                Expanded(
                  child: Text(
                    context.l10n.savedToNamed(
                      ref.watch(albumsProvider).name(preview!.target.albumId),
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton(
                  onPressed: () {
                    final target =
                        ref.read(albumsProvider).exists(preview.target.albumId)
                        ? preview.target.albumId
                        : null;
                    ref.read(albumsProvider.notifier).browse(target);
                    // browse 会回到那本相册上次看的那张;这里是为新图
                    // 切过去的,停在新图上。
                    ref.read(galleryProvider.notifier).select(preview.imageId);
                  },
                  child: Text(context.l10n.browseAlbums),
                ),
              ],
            ),
          );

    // 胶片条只列**真实历史**(临时预览不进条),预览期间不显示选中环。
    // 任务卡逐帧在变,池子只在这一层订阅。
    final strip = Consumer(
      builder: (context, ref, _) {
        final pool = ref.watch(generationProvider);
        return FilmStrip(
          results: history.results,
          selectedId: previewImage == null ? history.selectedId : null,
          onSelect: selectResult,
          onShare: _shareResult,
          onFavorite: (id) => toggleFavorite(context, id),
          isFavorite: (id) => ref.read(albumsProvider).isFavorite(id),
          onDelete: deleteResult,
          jobs: pool.newestFirst,
          selectedJobId: pool.selectedId,
          onSelectJob: (id) {
            ref.read(galleryResultPreviewProvider.notifier).clear();
            ref.read(generationProvider.notifier).select(id);
          },
        );
      },
    );

    // 平板:左侧画布(下面接操作轨)+ 右侧历史栏;手机:画布 + 胶片条。
    // 两条分支共用同一个 canvas 与同一条保存横条,只有"历史放哪"不同。
    final galleryLayout = widget.tabletMode
        ? Row(
            children: [
              Expanded(
                child: Column(
                  children: [
                    Expanded(child: CanvasFlightAnchor(child: canvas)),
                    ?savedBanner,
                    if (showChrome) TabletResultToolbar(result: selected),
                  ],
                ),
              ),
              _TabletHistoryRail(
                collapsed: _historyCollapsed,
                results: history.results,
                selectedId: previewImage == null ? history.selectedId : null,
                onToggle: () =>
                    setState(() => _historyCollapsed = !_historyCollapsed),
                onSelect: selectResult,
                onDelete: deleteResult,
              ),
            ],
          )
        : Column(
            children: [
              // 网格里点图回画布时,飞行动画按这块算落点(见 flyToCanvas)
              Expanded(child: CanvasFlightAnchor(child: canvas)),
              ?savedBanner,
              strip,
            ],
          );

    return Stack(
      fit: StackFit.expand,
      children: [
        galleryLayout,
        // 重绘编辑面板:原地切入覆盖(出入场动画由 overlay 自己编排,
        // 收起动画结束后 session 置空、此层卸载)
        if (inpaint != null)
          InpaintOverlay(key: ObjectKey(inpaint), session: inpaint),
      ],
    );
  }
}

/// 生成视角的预览层:被跟随那条的逐帧预览(局部重绘时以整张原图为底贴回)。
/// 单独订阅预览相关的几项,每来一帧只重建这一层。
class _GenPreview extends ConsumerWidget {
  const _GenPreview({required this.fallback});

  /// 第一帧到之前垫的底:选中图,或上一张已显示的。
  final Uint8List? fallback;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final g = ref.watch(
      genStatusProvider.select(
        (g) => (
          preview: g.preview,
          pasteUnder: g.pasteUnder,
          pasteAt: g.pasteAt,
          pasteSize: g.pasteSize,
          width: g.width,
          height: g.height,
        ),
      ),
    );
    return _ZoomableImage(
      bytes: g.pasteUnder ?? g.preview ?? fallback,
      width: g.pasteSize?.w ?? g.width,
      height: g.pasteSize?.h ?? g.height,
      overlay: g.pasteUnder == null ? null : g.preview,
      overlayAt: g.pasteAt,
    );
  }
}

/// 画布上的进度胶囊,单独订阅被跟随那条的进度。
///
/// 跟随那条一收尾(busy 变 false)就定格在最后一帧的读数:外层 AnimatedSwitcher
/// 还要拿它淡出一会儿,不定格的话淡出途中字会跳回「准备中」。
class _FollowedPill extends ConsumerStatefulWidget {
  const _FollowedPill({super.key});

  @override
  ConsumerState<_FollowedPill> createState() => _FollowedPillState();
}

class _FollowedPillState extends ConsumerState<_FollowedPill> {
  GenStatus? _last;
  bool _ended = false;

  @override
  Widget build(BuildContext context) {
    final status = ref.watch(genStatusProvider);
    if (!_ended) {
      if (status.busy) {
        _last = status;
      } else {
        _ended = _last != null;
      }
    }
    return ProgressPill(
      status: _last ?? status,
      // 取消**跟随的这一条**,不动循环/队列 —— 那是「停这一条」,不是
      // 「别再续了」(后者在创作页那颗生成按钮内部的停止区)。
      onCancel: () {
        final id = ref.read(generationProvider).selectedId;
        if (id != null) ref.read(generationProvider.notifier).cancelJob(id);
      },
    );
  }
}

/// 分页画布的一页:一张结果大图。字节不在内存(重启水合/RAM 减负)时按需读盘,
/// 读到之前画空画框 —— 外层还有顶图层兜着,正常翻页看不到这一格。
class _ResultPage extends ConsumerWidget {
  const _ResultPage({required this.result});

  final ResultImage result;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final full =
        result.bytes ?? ref.watch(galleryImageProvider(result.id)).value;
    // 原图只在云端、还没下下来:先画缩略图,顶上挂一枚「从云端加载」
    final cloud = full == null && ref.watch(cloudRemoteOnlyProvider(result.id));
    final bytes =
        full ??
        (cloud ? ref.watch(galleryThumbProvider(result.id)).value : null);
    // 按住对比只作用在**当前这张**上:PageView 会把左右邻页也建出来,
    // 不判一下的话邻页也跟着换图(看不见,但白解码)。
    final selected =
        ref.watch(galleryViewProvider).selectedId == result.id ||
        ref.watch(galleryResultPreviewProvider)?.imageId == result.id;
    return Stack(
      fit: StackFit.expand,
      children: [
        _ZoomableImage(
          bytes: bytes,
          width: result.width,
          height: result.height,
          compare: selected && full != null
              ? ref.watch(compareBytesProvider)
              : null,
        ),
        Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: const EdgeInsets.only(top: 14),
            child: AnimatedSwitcher(
              duration: Motion.medium,
              switchInCurve: Motion.emphasized,
              switchOutCurve: Motion.standard,
              transitionBuilder: FadeRise.transition(dy: -.4),
              child: cloud
                  ? _CloudOriginalPill(key: ValueKey(result.id), id: result.id)
                  : const SizedBox.shrink(key: ValueKey('local')),
            ),
          ),
        ),
      ],
    );
  }
}

/// 原图只在云端时盖在大图上的小胶囊:下载中 / 拉不下来(点一下重试)/ 没连云端。
class _CloudOriginalPill extends ConsumerWidget {
  const _CloudOriginalPill({super.key, required this.id});

  final String id;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final connected = ref.watch(
      cloudGalleryProvider.select((s) => s.connected),
    );
    final image = ref.watch(galleryImageProvider(id));
    final loading = connected && image.isLoading;
    final String text;
    final IconData icon;
    VoidCallback? onTap;
    if (!connected) {
      text = '原图在云端，连上云端图库才能打开';
      icon = Icons.cloud_off_outlined;
    } else if (loading) {
      text = '正在从云端加载原图';
      icon = Icons.cloud_download_outlined;
    } else {
      text = '原图暂时拉不下来，点一下重试';
      icon = Icons.refresh;
      onTap = () => ref.invalidate(galleryImageProvider(id));
    }
    return Material(
      color: scheme.surfaceContainerHigh.withValues(alpha: .92),
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      elevation: 2,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 7, 14, 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (loading)
                SizedBox.square(
                  dimension: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: scheme.primary,
                  ),
                )
              else
                Icon(icon, size: 16, color: scheme.onSurfaceVariant),
              const SizedBox(width: 8),
              Text(
                text,
                style: context.texts.labelMedium!.copyWith(
                  color: scheme.onSurface,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 可缩放大图:双指缩放/拖动 + 双击放大(以双击点为焦点)/还原。
///
/// 缩放状态经 [galleryZoomedProvider] 报给画布,由它撤掉 PageView 的翻页物理。
/// 这里**不再碰横滑** —— 翻页是 PageView 的事,未缩放时它凭更小的触摸 slop
/// 稳赢竞技场;从前那套「手指一碰就锁 + 自己认快滑」的 raw pointer 补丁是给
/// shell 级横滑擦屁股用的,shell 横滑关掉后连同快滑识别一起删了。
///
/// 每页各自持有变换控制器,滑走即销毁 —— 「换图回到 fit」不用再写重置逻辑。
class _ZoomableImage extends ConsumerStatefulWidget {
  const _ZoomableImage({
    required this.bytes,
    required this.width,
    required this.height,
    this.overlay,
    this.overlayAt,
    this.compare,
  });

  final Uint8List? bytes;
  final int width;
  final int height;

  /// 盖在底图上的一小张(局部重绘的流帧),[overlayAt] 是它在**原图坐标**里的位置。
  /// 两个都为空 = 普通生成,只画底图。
  final Uint8List? overlay;
  final ({int x, int y, int w, int h})? overlayAt;

  /// 「按住对比」要盖的重绘前原图;满幅,和底图同一个盒子。
  ///
  /// **必须画在这里面**,不能在外层 Stack 上另起一层:缩放/平移是
  /// InteractiveViewer 做的,外层那层不吃这个变换 —— 图放大之后一按对比,
  /// 屏幕上就是一张放大的和一张原大的在比。
  final Uint8List? compare;

  @override
  ConsumerState<_ZoomableImage> createState() => _ZoomableImageState();
}

class _ZoomableImageState extends ConsumerState<_ZoomableImage>
    with SingleTickerProviderStateMixin {
  final _tc = TransformationController();
  late final AnimationController _ac = AnimationController(
    vsync: this,
    duration: Motion.medium,
  );
  late final CurvedAnimation _zoomCurve = CurvedAnimation(
    parent: _ac,
    curve: Motion.emphasized,
  );
  Animation<Matrix4>? _zoomAnim;
  Offset? _doubleTapPos;
  late final GalleryZoomedNotifier _zoomed;

  double get _scale => _tc.value.getMaxScaleOnAxis();

  @override
  void initState() {
    super.initState();
    _zoomed = ref.read(galleryZoomedProvider.notifier);
    // 缩放态如实上报(双向):捏大即锁翻页,捏回 1 即放开。
    // 1.02 的余量是给浮点残差留的,别改成 == 1。
    _tc.addListener(() => _zoomed.set(_scale > 1.02));
    _ac.addListener(() {
      final a = _zoomAnim;
      if (a != null) _tc.value = a.value;
    });
  }

  @override
  void dispose() {
    // 离屏销毁时放开翻页锁;dispose 内不能同步改 provider → microtask
    Future.microtask(() => _zoomed.set(false));
    _zoomCurve.dispose();
    _ac.dispose();
    _tc.dispose();
    super.dispose();
  }

  /// 双击:已放大 → 动画还原 fit;否则以双击点为焦点放大 2.5×。
  void _onDoubleTap() {
    final Matrix4 target;
    if (_scale > 1.3) {
      target = Matrix4.identity();
    } else {
      final f = _doubleTapPos;
      if (f == null) return;
      const k = 2.5;
      target = Matrix4.identity()
        ..translateByDouble(f.dx, f.dy, 0, 1)
        ..scaleByDouble(k, k, 1, 1)
        ..translateByDouble(-f.dx, -f.dy, 0, 1);
    }
    _zoomAnim = Matrix4Tween(begin: _tc.value, end: target).animate(_zoomCurve);
    _ac.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onDoubleTapDown: (d) => _doubleTapPos = d.localPosition,
      onDoubleTap: _onDoubleTap,
      child: InteractiveViewer(
        transformationController: _tc,
        maxScale: 10,
        child: _layer(),
      ),
    );
  }
}

/// 底图 + 可选的贴回覆盖层。覆盖层按**原图坐标**定位,所以要跟底图共用同一个
/// 等比盒子 —— 用 AspectRatio + FractionallySizedBox 换算,不必自己量像素。
extension on _ZoomableImageState {
  Widget _layer() {
    final over = widget.overlay;
    final at = widget.overlayAt;
    final cmp = widget.compare;
    // 对比图和底图共用同一套布局参数(同一个盒子、同样 contain),
    // 所以叠上去必然严丝合缝,不用自己算位置。
    final base = cmp != null
        ? GalleryImageLayer(
            bytes: cmp,
            width: widget.width,
            height: widget.height,
          )
        : GalleryImageLayer(
            bytes: widget.bytes,
            width: widget.width,
            height: widget.height,
          );
    if (over == null || at == null || widget.width <= 0 || widget.height <= 0) {
      return base;
    }
    final w = widget.width.toDouble(), h = widget.height.toDouble();
    return Stack(
      fit: StackFit.passthrough,
      children: [
        base,
        Positioned.fill(
          child: LayoutBuilder(
            builder: (_, c) {
              // 图在盒子里是 contain 的,先算出它实际占的矩形
              final scale = (c.maxWidth / w) < (c.maxHeight / h)
                  ? c.maxWidth / w
                  : c.maxHeight / h;
              final dw = w * scale, dh = h * scale;
              final dx = (c.maxWidth - dw) / 2, dy = (c.maxHeight - dh) / 2;
              return Stack(
                children: [
                  Positioned(
                    left: dx + at.x * scale,
                    top: dy + at.y * scale,
                    width: at.w * scale,
                    height: at.h * scale,
                    child: Image.memory(
                      over,
                      fit: BoxFit.fill,
                      gaplessPlayback: true,
                      filterQuality: FilterQuality.medium,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

class _EmptyGallery extends ConsumerWidget {
  const _EmptyGallery();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final inAlbum = ref.watch(galleryBrowseAlbumProvider) != null;
    final hasTrash = ref.watch(
      galleryProvider.select((s) => s.trash.isNotEmpty),
    );
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          EmptyArt(Icons.photo_library_outlined, size: 96),
          const SizedBox(height: 16),
          Text(
            inAlbum ? context.l10n.albumEmpty : context.l10n.noWorksYet,
            style: context.texts.titleMedium!.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          // 空页面没有胶片条,也就没有进网格的「›」;浏览的是空相册时
          // 得留个出口:点一本就切过去。
          if (inAlbum)
            TextButton(
              onPressed: () => showAlbumBrowsePicker(context),
              child: Text(context.l10n.chooseAlbum),
            )
          else if (hasTrash)
            TextButton(
              onPressed: () => showGalleryGrid(context, trash: true),
              child: Text(context.l10n.viewTrash),
            ),
          Text(
            context.l10n.goCreateFirst,
            style: context.texts.bodySmall!.copyWith(color: scheme.outline),
          ),
        ],
      ),
    );
  }
}

/// 横屏平板的右侧历史栏。展开时是竖向缩略图时间线;收起后只留一条 52dp
/// 的把手,画布会通过 Row/Expanded 自动吃回腾出的宽度。
class _TabletHistoryRail extends StatelessWidget {
  const _TabletHistoryRail({
    required this.collapsed,
    required this.results,
    required this.selectedId,
    required this.onToggle,
    required this.onSelect,
    required this.onDelete,
  });

  final bool collapsed;
  final List<ResultImage> results;
  final String? selectedId;
  final VoidCallback onToggle;
  final ValueChanged<String> onSelect;
  final ValueChanged<String> onDelete;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return AnimatedContainer(
      key: const ValueKey('tablet-history-rail'),
      duration: Motion.medium,
      curve: Motion.emphasized,
      width: collapsed ? 52 : 184,
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(left: BorderSide(color: scheme.outlineVariant)),
      ),
      clipBehavior: Clip.hardEdge,
      child: collapsed
          ? Column(
              children: [
                const SizedBox(height: 4),
                IconButton(
                  tooltip: '展开历史记录',
                  onPressed: onToggle,
                  icon: const Icon(Icons.chevron_left),
                ),
                const _AllWorksButton(),
                const SizedBox(height: 8),
                RotatedBox(
                  quarterTurns: 1,
                  child: Text(
                    '历史记录  ${results.length}',
                    maxLines: 1,
                    style: context.texts.labelLarge!.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            )
          : Column(
              children: [
                SizedBox(
                  height: 52,
                  child: Row(
                    children: [
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          '历史记录  ${results.length}',
                          maxLines: 1,
                          style: context.texts.titleSmall!.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      const _AllWorksButton(),
                      IconButton(
                        tooltip: '收起历史记录',
                        onPressed: onToggle,
                        icon: const Icon(Icons.chevron_right),
                      ),
                      const SizedBox(width: 2),
                    ],
                  ),
                ),
                Divider(height: 1, color: scheme.outlineVariant),
                Expanded(
                  child: ListView.separated(
                    padding: const EdgeInsets.fromLTRB(10, 10, 10, 16),
                    itemCount: results.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (context, i) {
                      final result = results[i];
                      return _TabletHistoryItem(
                        result: result,
                        selected: result.id == selectedId,
                        onTap: () => onSelect(result.id),
                        onDelete: () => onDelete(result.id),
                      );
                    },
                  ),
                ),
              ],
            ),
    );
  }
}

/// 画布上的圆形浮钮:半透明底 + 轻投影,压在图上也看得清。
class _CanvasRoundButton extends StatelessWidget {
  const _CanvasRoundButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Material(
    color: context.scheme.surface.withValues(alpha: .9),
    shape: const CircleBorder(),
    elevation: 1.5,
    shadowColor: Colors.black.withValues(alpha: .35),
    child: IconButton(
      tooltip: tooltip,
      icon: Icon(icon, size: 21),
      onPressed: onPressed,
    ),
  );
}

/// 历史栏上打开「相册」面板(胶片条那颗「›」打开的同一个:相册、搜索、筛选、
/// 多选都在那里,iPad 上默认瀑布流)。横屏平板没有胶片条,入口放在这里。
class _AllWorksButton extends StatelessWidget {
  const _AllWorksButton();

  @override
  Widget build(BuildContext context) => IconButton(
    key: const ValueKey('tablet-history-all-works'),
    tooltip: context.l10n.albums,
    onPressed: () => showGalleryGrid(context),
    icon: const Icon(Icons.grid_view_rounded, size: 21),
  );
}

class _TabletHistoryItem extends StatelessWidget {
  const _TabletHistoryItem({
    required this.result,
    required this.selected,
    required this.onTap,
    required this.onDelete,
  });

  final ResultImage result;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    const width = 158.0;
    final height = (width / result.aspect).clamp(88.0, 218.0);
    return AnimatedContainer(
      duration: Motion.fast,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: selected
            ? scheme.primaryContainer.withValues(alpha: .45)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: selected ? scheme.primary : Colors.transparent,
          width: 1.5,
        ),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(11),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Stack(
            children: [
              ResultThumb(
                result: result,
                width: width,
                height: height,
                radius: 10,
                fit: BoxFit.contain,
              ),
              Positioned(
                left: 7,
                bottom: 7,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: .58),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '${result.seed}',
                    maxLines: 1,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 2,
                right: 2,
                child: PopupMenuButton<String>(
                  tooltip: '历史记录操作',
                  padding: EdgeInsets.zero,
                  icon: Container(
                    width: 30,
                    height: 30,
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: .48),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.more_horiz,
                      size: 18,
                      color: Colors.white,
                    ),
                  ),
                  onSelected: (v) {
                    if (v == 'delete') onDelete();
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      value: 'delete',
                      child: Row(
                        children: [
                          Icon(Icons.delete_outline, size: 19),
                          SizedBox(width: 10),
                          Text('删除'),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
