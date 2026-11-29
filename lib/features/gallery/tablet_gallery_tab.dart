import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/store/ui_prefs.dart';
import '../../core/theme/app_theme.dart';
import '../../core/ui/fast_scroll_handle.dart';
import '../../core/ui/press_scale.dart';
import '../../core/util/haptics.dart';
import '../../l10n/l10n.dart';
import '../generate/generation_controller.dart';
import '../inpaint/inpaint_overlay.dart';
import '../shell/shell_state.dart';
import 'albums/album_state.dart';
import 'albums/album_ui.dart';
import 'gallery_dates.dart';
import 'gallery_groups.dart';
import 'gallery_page.dart';
import 'gallery_state.dart';
import 'models.dart';
import 'widgets/gallery_grid_sheet.dart';
import 'widgets/masonry_result_grid.dart';
import 'widgets/result_badge_chip.dart';
import 'widgets/result_thumb.dart';

/// 横屏平板的「图库」页:默认一整页瀑布流,点一张进大图;大图就是工作台右边
/// 那份画布 + 历史栏,左上角那颗回瀑布流。
///
/// 两层常驻、叠在一起交叉过渡:瀑布流停在哪、大图翻到哪一页,来回切都不丢。
///
/// 什么时候自己切到大图:
///  - 点了瀑布流里的一张,或在相册面板里挑了一张;
///  - 别处「带着要看的东西跳图库」([galleryRevealProvider]):AI 助手里点图、
///    存图提示的「查看」、img2img 去涂遮罩、超分跟随任务;
///  - 重绘面板开着 —— 它长在画布里,瀑布流这层没有它;
///  - 图库是空的 —— 空态(选相册 / 看回收站 / 跟随中的任务)由画布那页负责。
class TabletGalleryTab extends ConsumerStatefulWidget {
  const TabletGalleryTab({super.key});

  @override
  ConsumerState<TabletGalleryTab> createState() => _TabletGalleryTabState();
}

class _TabletGalleryTabState extends ConsumerState<TabletGalleryTab>
    with TickerProviderStateMixin {
  /// 0 = 瀑布流,1 = 大图。
  late final AnimationController _view = AnimationController(
    vsync: this,
    duration: Motion.medium,
  );
  late final CurvedAnimation _viewCurve = CurvedAnimation(
    parent: _view,
    curve: Motion.emphasized,
    reverseCurve: Motion.emphasized.flipped,
  );

  /// 该停在哪一层。动画中途改主意直接换方向,从当前位置接着走。
  bool _toViewer = false;

  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    // 这一页可能正是被「跳过来看某张」第一次建出来的(还没监听到那一跳),
    // 或者重绘面板已经开着:都直接落在大图上
    if (ref.read(galleryRevealProvider) ||
        ref.read(inpaintSessionProvider) != null) {
      _toViewer = true;
      _view.value = 1;
      _consumeReveal();
    }
  }

  /// 接走那一跳。放到帧后:监听回调里同步改同一个 provider 不稳妥。
  void _consumeReveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(galleryRevealProvider.notifier).consume();
    });
  }

  @override
  void dispose() {
    _viewCurve.dispose();
    _view.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// [animate] 为假时一步到位:tab 还没露出来(别处跳过来)时就不演了,
  /// tab 自己的淡入已经把这一下盖住。
  void _go(bool viewer, {required bool animate}) {
    _toViewer = viewer;
    final reduced = Motion.reduced(context);
    _view.duration = reduced ? Motion.fast : Motion.medium;
    if (!animate) {
      _view.value = viewer ? 1 : 0;
      setState(() {});
      return;
    }
    viewer ? _view.forward() : _view.reverse();
    setState(() {});
  }

  bool get _front => ref.read(shellIndexProvider) == kTabGallery;

  void _openImage(String id) {
    // 和历史栏点图同一套:点历史图 = 不再跟随在跑的任务(任务照跑)
    ref.read(generationProvider.notifier).select(null);
    ref.read(galleryProvider.notifier).select(id);
    _go(true, animate: true);
  }

  void _showWall() {
    // 临时预览(存进了别的相册的新图)是从大图看的;回瀑布流就是看完了
    ref.read(galleryResultPreviewProvider.notifier).clear();
    _go(false, animate: true);
  }

  Future<void> _openPanel() async {
    final before = ref.read(galleryProvider).selectedId;
    await showGalleryGrid(context);
    if (!mounted) return;
    // 面板里点一张 = 选中并关面板:那就是想看这张
    if (ref.read(galleryProvider).selectedId != before) {
      _go(true, animate: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<bool>(galleryRevealProvider, (_, pending) {
      if (!pending) return;
      _go(true, animate: _front);
      _consumeReveal();
    });
    ref.listen(inpaintSessionProvider, (prev, next) {
      if (prev == null && next != null) _go(true, animate: _front);
    });
    // 换相册 = 换了一份列表,从头看
    ref.listen<String?>(galleryBrowseAlbumProvider, (_, _) {
      if (_scroll.hasClients) _scroll.jumpTo(0);
    });

    final view = ref.watch(galleryViewProvider);
    final inpaint = ref.watch(inpaintSessionProvider);
    final empty = view.results.isEmpty;
    final forced = empty || inpaint != null;

    // 树形始终一样(两层叠着),强制看大图时只是把瀑布流那层收起 ——
    // 换成直接返回大图的话,重绘面板一关,画布整页会被拆掉重挂。
    final viewer = GalleryPage(
      tabletMode: true,
      onShowWall: forced ? null : _showWall,
    );
    final wall = _GalleryWall(
      view: view,
      controller: _scroll,
      onOpen: _openImage,
      onOpenPanel: _openPanel,
      onResume: view.selectedId == null ? null : () => _go(true, animate: true),
    );
    final reduced = Motion.reduced(context);
    return AnimatedBuilder(
      animation: _viewCurve,
      builder: (context, _) {
        final v = forced ? 1.0 : _viewCurve.value.clamp(0.0, 1.0);
        final toViewer = forced || _toViewer;
        return Stack(
          fit: StackFit.expand,
          children: [
            _layer(
              shown: v > 0,
              interactive: toViewer,
              opacity: v,
              // 大图从略小处浮上来;瀑布流同时往前推一点再淡掉,像是「走进」这张图
              scale: reduced ? 1 : .965 + .035 * v,
              child: viewer,
            ),
            _layer(
              shown: v < 1,
              interactive: !toViewer,
              opacity: 1 - v,
              scale: reduced ? 1 : 1 + .035 * v,
              child: wall,
            ),
          ],
        );
      },
    );
  }

  /// 一层:完全看不见时 Offstage(状态留着,不画、不收指针、动画停);
  /// 过渡中两层都画,只有要去的那层收指针。
  Widget _layer({
    required bool shown,
    required bool interactive,
    required double opacity,
    required double scale,
    required Widget child,
  }) => Offstage(
    offstage: !shown,
    child: TickerMode(
      enabled: shown,
      child: IgnorePointer(
        ignoring: !interactive,
        child: Opacity(
          opacity: opacity,
          child: Transform.scale(scale: scale, child: child),
        ),
      ),
    ),
  );
}

/// 整页瀑布流:顶栏(相册 · 张数 · 相册面板 · 回大图)+ 按天分段的瀑布流。
/// 双指捏合换列数,和相册面板一样是「过阈值换一档,几何插值走完」。
class _GalleryWall extends ConsumerStatefulWidget {
  const _GalleryWall({
    required this.view,
    required this.controller,
    required this.onOpen,
    required this.onOpenPanel,
    required this.onResume,
  });

  final GalleryState view;
  final ScrollController controller;
  final ValueChanged<String> onOpen;
  final VoidCallback onOpenPanel;
  final VoidCallback? onResume;

  @override
  ConsumerState<_GalleryWall> createState() => _GalleryWallState();
}

class _GalleryWallState extends ConsumerState<_GalleryWall>
    with SingleTickerProviderStateMixin {
  static const _gap = 6.0;

  /// 缩略图四周的描边 + 让位(各 2.5),和相册面板的格子同一套。
  static const _inset = 10.0;
  static const _pad = 14.0;

  /// 捏合换一档的指间距倍率(与相册面板一致)。
  static const _kZoomIn = 1.25;
  static const _kZoomOut = .8;

  // ---- 按天分段:只在列表对象或日期变了时重分,好让几何缓存(挂在每段的
  // 条目列表上)在捏合过渡的每一帧都命中 ----
  List<ResultImage>? _groupedFrom;
  int _groupedDay = -1;
  List<GalleryGroup> _groups = const [];

  List<GalleryGroup> _groupsOf(List<ResultImage> results) {
    final now = DateTime.now();
    final day = galleryDayKey(now.millisecondsSinceEpoch);
    if (!identical(results, _groupedFrom) || day != _groupedDay) {
      _groupedFrom = results;
      _groupedDay = day;
      _groups = groupByDay(results, now);
    }
    return _groups;
  }

  // ---- 列数 ----
  late int _saved = ref.read(uiPrefsProvider).galleryWallColumns;
  double _width = 0;

  /// 没捏过就按页宽定:一列约 240pt,13 寸横屏六列、11 寸五列。
  int get _cols =>
      _saved > 0 ? _saved : ((_width - _pad * 2) / 240).round().clamp(3, 7);

  int? _toCols;
  late final AnimationController _morph =
      AnimationController(vsync: this, duration: Motion.medium)
        ..addListener(() {
          setState(() {});
          _reanchorAfterLayout();
        })
        ..addStatusListener((s) {
          if (s == AnimationStatus.completed) _endMorph();
        });

  final _pointers = <int, Offset>{};
  double? _span0;
  final _bodyKey = GlobalKey();
  bool get _pinching => _pointers.length >= 2;

  double _focalY = 0, _anchorOff = 0, _anchorContent = 0;
  bool _reanchorQueued = false;

  @override
  void dispose() {
    _morph.dispose();
    super.dispose();
  }

  void _endMorph() {
    final to = _toCols;
    if (to == null) return;
    setState(() {
      _saved = to;
      _toCols = null;
    });
    _morph.value = 0;
    if (ref.read(uiPrefsProvider).galleryWallColumns != to) {
      ref
          .read(uiPrefsProvider.notifier)
          .patch((p) => p.copyWith(galleryWallColumns: to));
    }
  }

  void _startMorph(int to) {
    if (_morph.isAnimating) _endMorph();
    _takeAnchor();
    setState(() => _toCols = to);
    Haptics.selection();
    if (Motion.reduced(context)) {
      _morph.value = 1; // 直接落到新列数,不演几何插值
      _endMorph();
      _reanchorAfterLayout();
      return;
    }
    _morph.forward(from: 0);
  }

  void _takeAnchor() {
    final box = _bodyKey.currentContext?.findRenderObject() as RenderBox?;
    _focalY = box == null || _pointers.length < 2
        ? 0
        : box.globalToLocal(_mid).dy;
    final c = widget.controller;
    if (!c.hasClients || c.positions.length != 1) {
      _anchorOff = _anchorContent = 0;
      return;
    }
    final pos = c.position;
    _anchorOff = pos.pixels;
    _anchorContent = pos.maxScrollExtent + pos.viewportDimension;
  }

  /// 列数一变内容总高就变,ScrollPosition 只认像素:按「焦点在内容里的比例」
  /// 回正,画面才不会整片漂走。必须在布局之后算(理由见相册面板的同名方法)。
  void _reanchorAfterLayout() {
    if (_reanchorQueued) return;
    _reanchorQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reanchorQueued = false;
      final c = widget.controller;
      if (!mounted ||
          _anchorContent <= 0 ||
          !c.hasClients ||
          c.positions.length != 1) {
        return;
      }
      final pos = c.position;
      final content = pos.maxScrollExtent + pos.viewportDimension;
      if (content <= 0) return;
      final want = ((_anchorOff + _focalY) * content / _anchorContent - _focalY)
          .clamp(0.0, pos.maxScrollExtent);
      if ((want - pos.pixels).abs() > 1.5) c.jumpTo(want);
    });
  }

  Offset get _mid {
    final p = _pointers.values.toList();
    return (p[0] + p[1]) / 2;
  }

  double get _span {
    final p = _pointers.values.toList();
    return (p[0] - p[1]).distance;
  }

  void _pinchDown(PointerDownEvent e) {
    _pointers[e.pointer] = e.position;
    if (_pointers.length != 2) return;
    _span0 = _span;
    setState(() {}); // 进入捏合:冻住滚动
  }

  void _pinchMove(PointerMoveEvent e) {
    if (!_pointers.containsKey(e.pointer)) return;
    _pointers[e.pointer] = e.position;
    final s0 = _span0;
    if (_pointers.length != 2 || s0 == null || s0 < 1) return;
    final r = _span / s0;
    if (r < _kZoomIn && r > _kZoomOut) return;
    _span0 = _span; // 重取基准:再捏同样的幅度就是下一档
    final from = _toCols ?? _cols;
    // 撑开 = 图变大 = 列变少
    final want = (r >= 1 ? from - 1 : from + 1).clamp(
      kGalleryWallMinColumns,
      kGalleryWallMaxColumns,
    );
    if (want == from) return;
    _startMorph(want);
  }

  void _pinchUp(PointerEvent e) {
    final was = _pinching;
    _pointers.remove(e.pointer);
    if (!was) return;
    if (_pinching) {
      _span0 = _span;
      return;
    }
    _span0 = null;
    setState(() {}); // 退出捏合:放开滚动
  }

  SliverGridDelegate _delegate(List<ResultImage> items) {
    SliverGridDelegate of(int cols) =>
        MasonryResultDelegate(items, cols: cols, gap: _gap, inset: _inset);
    final to = _toCols;
    final t = _morph.value;
    if (to == null || t <= 0) return of(_cols);
    return GridMorphDelegate(of(_cols), of(to), Motion.emphasized.transform(t));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final view = widget.view;
    final groups = _groupsOf(view.results);
    final scope = ref.watch(galleryBrowseAlbumProvider);
    final albumName = ref.watch(albumsProvider).name(scope);
    final bottom = MediaQuery.paddingOf(context).bottom;

    return ColoredBox(
      color: scheme.surface,
      child: Column(
        children: [
          SizedBox(
            height: 56,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 10, 0),
              child: Row(
                children: [
                  // 当前浏览的相册:点一下换一本(和空相册页的「选择相册」同一个)。
                  // 相册名 + 张数一起包进 Expanded 吃掉余量:写成「Flexible … Spacer」
                  // 的话余量对半分,用不满的那一半滞留在中间,尾部按钮就被往左顶。
                  Expanded(
                    child: Row(
                      children: [
                        Flexible(
                          child: TextButton(
                            key: const ValueKey('gallery-wall-album'),
                            onPressed: () => showAlbumBrowsePicker(context),
                            style: TextButton.styleFrom(
                              foregroundColor: scheme.onSurface,
                              padding: const EdgeInsets.fromLTRB(10, 0, 4, 0),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    albumName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: context.texts.titleMedium!.copyWith(
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                Icon(
                                  Icons.arrow_drop_down,
                                  size: 20,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Text(
                          context.l10n.imagesN(view.results.length),
                          style: context.texts.bodySmall!.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('gallery-wall-panel'),
                    tooltip: context.l10n.albums,
                    onPressed: widget.onOpenPanel,
                    icon: const Icon(Icons.photo_library_outlined, size: 22),
                  ),
                  if (widget.onResume case final onResume?)
                    IconButton(
                      key: const ValueKey('gallery-wall-resume'),
                      tooltip: '大图',
                      onPressed: onResume,
                      icon: const Icon(Icons.crop_original, size: 22),
                    ),
                ],
              ),
            ),
          ),
          Divider(height: 1, color: scheme.outlineVariant),
          Expanded(
            child: LayoutBuilder(
              builder: (context, box) {
                _width = box.maxWidth;
                return Listener(
                  key: _bodyKey,
                  onPointerDown: _pinchDown,
                  onPointerMove: _pinchMove,
                  onPointerUp: _pinchUp,
                  onPointerCancel: _pinchUp,
                  child: FastScrollHandle(
                    padding: EdgeInsets.only(top: 8, bottom: 8 + bottom),
                    child: CustomScrollView(
                      controller: widget.controller,
                      physics: _pinching || _morph.isAnimating
                          ? const _FrozenScrollPhysics()
                          : null,
                      slivers: [
                        for (final g in groups) ...[
                          SliverToBoxAdapter(
                            child: _DayHeader(
                              label: g.label,
                              n: g.items.length,
                            ),
                          ),
                          SliverPadding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: _pad,
                            ),
                            sliver: SliverGrid(
                              gridDelegate: _delegate(g.items),
                              delegate: SliverChildBuilderDelegate(
                                (_, i) => _WallThumb(
                                  result: g.items[i],
                                  selected: g.items[i].id == view.selectedId,
                                  onTap: widget.onOpen,
                                ),
                                childCount: g.items.length,
                              ),
                            ),
                          ),
                        ],
                        SliverToBoxAdapter(
                          child: SizedBox(height: 16 + bottom),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _DayHeader extends StatelessWidget {
  const _DayHeader({required this.label, required this.n});

  final String label;
  final int n;

  @override
  Widget build(BuildContext context) => Padding(
    // 比网格多收 4:段头文字和其下第一张图的左边缘(格子还有 5 的让位)对齐
    padding: const EdgeInsets.fromLTRB(19, 14, 16, 6),
    child: Row(
      children: [
        Text(
          label,
          style: context.texts.titleSmall!.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(width: 7),
        Text(
          context.l10n.imagesN(n),
          style: context.texts.bodySmall!.copyWith(
            color: context.scheme.onSurfaceVariant,
          ),
        ),
      ],
    ),
  );
}

/// 瀑布流里的一张:和相册面板的格子同一套样子(描边 2.5 + 让位 2.5、角标、
/// 右下角生成时刻),选中的是大图那边正停着的那张。
class _WallThumb extends StatelessWidget {
  const _WallThumb({
    required this.result,
    required this.selected,
    required this.onTap,
  });

  final ResultImage result;
  final bool selected;
  final ValueChanged<String> onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final time = galleryTimeBadge(result.createdAt);
    return PressScale(
      child: GestureDetector(
        onTap: () => onTap(result.id),
        child: AnimatedContainer(
          duration: Motion.fast,
          curve: Motion.standard,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: selected ? scheme.primary : Colors.transparent,
              width: 2.5,
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.all(2.5),
            child: LayoutBuilder(
              builder: (_, c) => Stack(
                children: [
                  ResultThumb(
                    result: result,
                    width: c.maxWidth,
                    height: c.maxHeight,
                    radius: 10,
                  ),
                  if (result.badge != ResultBadge.none)
                    Positioned(
                      left: 5,
                      top: 5,
                      child: ResultBadgeChip(badge: result.badge),
                    ),
                  if (result.saved)
                    const Positioned(right: 5, top: 5, child: SavedMark()),
                  if (time.isNotEmpty)
                    Positioned(
                      right: 5,
                      bottom: 5,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: .45),
                          borderRadius: BorderRadius.circular(7),
                        ),
                        child: Text(
                          time,
                          style: mono(context, size: 9, weight: FontWeight.w600)
                              .copyWith(
                                color: Colors.white.withValues(alpha: .92),
                                height: 1,
                              ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 捏合期间的滚动物理:照常占着手势,但不产生位移、松手不甩惯性
/// (同相册面板的 `_FrozenScrollPhysics`)。
class _FrozenScrollPhysics extends ScrollPhysics {
  const _FrozenScrollPhysics({super.parent});

  @override
  _FrozenScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      _FrozenScrollPhysics(parent: buildParent(ancestor));

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) => true;

  @override
  double applyPhysicsToUserOffset(ScrollMetrics position, double offset) => 0;

  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) => null;
}
