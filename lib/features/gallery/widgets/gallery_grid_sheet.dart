import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show DragStartBehavior, HitTestResult;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show
        RenderMetaData,
        SliverConstraints,
        SliverGridGeometry,
        SliverGridLayout;
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:share_plus/share_plus.dart';

import '../../../core/store/app_stores.dart';
import '../../../core/store/ui_prefs.dart';
import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/ui/fast_scroll_handle.dart';
import '../../../core/util/document_save.dart';
import '../../../core/util/friendly_error.dart';
import '../../generate/generation_controller.dart' show generationProvider;
import '../../generate/models.dart' show modelName;
import '../../generate/widgets/common.dart'
    show ExpandBody, hintSnack, sharedAxisRoute;
import '../../import/import_panel.dart';
import '../albums/album_models.dart';
import '../albums/album_state.dart';
import '../albums/album_ui.dart';
import '../gallery_date_filter.dart';
import '../gallery_dates.dart';
import '../gallery_groups.dart';
import '../gallery_search.dart';
import '../gallery_stacks.dart';
import '../gallery_state.dart';
import '../models.dart';
import '../phone_gallery_save.dart';
import '../save_pipeline.dart';
import '../save_settings.dart';
import '../share_pipeline.dart';
import 'album_editorial_widgets.dart';
import 'album_name_sheet.dart';
import 'gallery_cull_page.dart';
import 'gallery_date_sheet.dart';
import 'justified_grid.dart';
import 'result_badge_chip.dart';
import 'result_thumb.dart';
import 'stack_card.dart';
import 'zip_pack_sheet.dart';
import '../../../core/util/haptics.dart';
import '../../../l10n/l10n.dart';

/// 「›」展开:全屏相册页,先显示相册封面墙(有大分组时按分组分段展示)。
/// 首个固定相册「全部相册」收纳所有作品；点开后按时间分段浏览，仍可切成
/// 按角色 / 按画风堆叠(归属见 gallery_groups)。
/// 可按模型/时间筛选、按提示词标签搜索(数据源 gallery_search 检索索引,
/// 筛选条件全 AND 组合)。
/// 点选一张即回填画布并关闭;长按弹出该张的导入 / 保存 / 删除菜单。
/// 多选只从右上角「多选」进,段头可整段全选,底部批量保存相册 / 分享 /
/// 打包 ZIP / 批量删除 —— 批量操作只作用于当前可见集合。
/// [trash]:直接打开回收站(图库空了、只剩回收站时的入口)。
Future<void> showGalleryGrid(BuildContext context, {bool trash = false}) =>
    Navigator.of(
      context,
    ).push<void>(sharedAxisRoute(_GalleryGridSheet(trash: trash)));

/// 别处要用图库里的图(AI 助手带图、灵感库封面):同一个全屏页,进来是相册封面墙,
/// 点一本进去挑。[max] 为 1 是点一张即回;大于 1 直接是多选,最多勾 [max] 张,
/// 换相册接着勾不丢,底部「添加」交回。长按菜单、新建 / 排序相册、批量操作都不在
/// 这里,也不动图库自己的浏览相册和记住的位置。返回按勾选顺序的条目 id,关掉是空的。
Future<List<String>> showGalleryPicker(
  BuildContext context, {
  int max = 1,
}) async {
  final picked = await Navigator.of(context).push<List<String>>(
    MaterialPageRoute<List<String>>(
      builder: (_) => _GalleryGridSheet(pickMax: max),
    ),
  );
  return picked ?? const [];
}

/// 「全部图库」首次打开时提一次长按 —— 网格里点一下是选中回填画布,
/// 长按才是放大预览 + 导入/保存/删除那套,不说没人会去按。
const _kGridHintKey = 'hint_grid_longpress';

/// 记住上次关闭时所在的相册页面和「全部相册」按时间列表里的位置。
/// 再次打开时直接画出对应页面和位置，避免先画顶部再跳到旧位置。
bool _resumeAllAlbum = false;
String? _resumeAlbumId;
double _allAlbumOffset = 0;
final Map<String, double> _albumOffsets = {};

class _GalleryGridSheet extends ConsumerStatefulWidget {
  const _GalleryGridSheet({this.trash = false, this.pickMax});

  final bool trash;

  /// 挑图模式最多挑几张(见 [showGalleryPicker]);null = 图库本身。
  final int? pickMax;

  @override
  ConsumerState<_GalleryGridSheet> createState() => _GalleryGridSheetState();
}

class _GalleryGridSheetState extends ConsumerState<_GalleryGridSheet>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  bool _albumHome = !_resumeAllAlbum;
  String? _activeAlbumId = _resumeAlbumId;
  String? _pendingAlbumId;
  bool? _pendingAlbumHome;
  bool _selecting = false;
  final Set<String> _picked = {};

  /// 相册首页的多选勾的是整本相册(「全部相册」不在其列)。
  final Set<String> _pickedAlbums = {};

  /// 挑图模式(见 [showGalleryPicker])。
  bool get _picking => widget.pickMax != null;

  /// 挑图且不止一张:进来就是多选。
  bool get _multiPick => (widget.pickMax ?? 0) > 1;

  /// 相册首页的排序态:用户相册的眼下顺序,拖动时跟着变,松手存盘;
  /// null = 没在排序。
  List<String>? _sortOrder;

  /// 排序态下的「相册 → 分组」临时映射(支持跨组拖放);null = 没在排序。
  Map<String, String?>? _sortAlbumGroups;

  /// 排序态下的分组顺序;null = 没在排序。
  List<String>? _sortGroupOrder;

  /// 每次排序态变动递增,供 `_deriveView` 缓存判等。
  int _sortRev = 0;
  bool _saving = false;
  bool _sharing = false;
  bool _zipping = false;
  bool _organizing = false;
  bool _openingMenu = false;
  bool get _busy => _saving || _sharing || _zipping || _organizing;
  // 保存 / 分享 / 打包共用这对计数(三件事不会同时跑,canAct 互斥)
  /// 存相册 / 分享的进度。走单独的通知,逐张更新时不重建整页网格。
  final _saveDone = ValueNotifier<int>(0);
  int _saveTotal = 0;

  // ---- 检索/筛选(弹层内临时态,关弹层即重置) ----
  final _searchCtrl = TextEditingController();
  // 焦点显式管理:搜索框在 ExpandBody 里是**常驻构建**的(只是高度收成 0),
  // 用 autofocus 会在弹层一打开就抢焦点弹键盘 —— 用户还没想搜。
  final _searchFocus = FocusNode();
  Timer? _searchDebounce;
  bool _searchOpen = false;
  String _query = '';
  String? _modelFilter; // null=全部;''=未知(无参数快照的老图)
  // 保存日历日期；相对日期跨日与恢复前台时重新计算。
  late GalleryDateFilter _dateFilter = ref.read(uiPrefsProvider).dateFilter;
  late final Timer _dateTick;

  // 分组维度:每进一本相册都从按时间起,只在这次浏览里换。
  GalleryGroupBy _groupBy = GalleryGroupBy.day;

  // ---- 双指捏合改列数 ----
  //
  // 走 Listener 而不是 GestureDetector(onScale*):后者会把**单指**拖动也拉进
  // 手势竞技场,和列表自己的竖向滚动抢,滚动就废了。Listener 只旁听原始指针事件、
  // 完全不参与竞技场;列表则在捏合期间换上 [_FrozenScrollPhysics] —— 不滚,
  // 但仍占着手势,免得弹层的下拉关闭捡漏。
  //
  // **手势只负责触发,不负责驱动**:指间距过阈值就换一档,过渡由 [_morph] 自己
  // 跑完。曾经做过全程跟手的版本(进度实时跟指间距走),那样手指的微抖会一分不差
  // 地变成网格几何,整片图跟着颤;死区、增益、低通三道一起上也压不干净 ——
  // 换一档本来就是个离散决定,拿连续量去驱动它是自找的麻烦。
  //
  // 过渡本身仍是 [_ZoomGridDelegate] 的几何插值:每一格从旧位置连续走到新位置,
  // 而不是整片画面缩放再交叉淡化。
  late int _cols = ref.read(uiPrefsProvider).galleryColumns;

  /// 触发一档所需的指间距倍率。取对数看两个方向基本对称(±0.22)。
  static const _kZoomIn = 1.25; // 撑开到 1.25 倍 → 少一列
  static const _kZoomOut = .8; // 收拢到 0.8 倍 → 多一列

  final _pointers = <int, Offset>{};
  double? _span0; // 基准指间距;每换一档就重取,于是可以一路捏下去
  final _bodyKey = GlobalKey();

  /// 过渡中的目标列数;null = 没在过渡。
  int? _toCols;

  /// 当前列数 → 目标列数的进度 0..1,网格几何按它插值。只由 [_morph] 驱动。
  double _t = 0;

  late final AnimationController _morph = AnimationController(
    vsync: this,
    duration: Motion.medium,
  );

  final ScrollController _albumCtrl = ScrollController();
  final Map<String, ScrollController> _photoCtrls = {};

  /// 眼下挂在列表上的那一个:相册首页是 [_albumCtrl],进了相册是 [_ctrl]。
  /// 捏合回正、回顶这类「对着眼前这张列表」的操作都认它。
  ScrollController get _listCtrl => _albumHome ? _albumCtrl : _ctrl;

  ScrollController get _ctrl {
    final key = _activeAlbumId ?? '';
    return _photoCtrls.putIfAbsent(key, () {
      final ctrl = ScrollController(
        initialScrollOffset: key.isEmpty
            ? _allAlbumOffset
            : (_albumOffsets[key] ?? 0),
      );
      ctrl.addListener(_remember);
      return ctrl;
    });
  }

  // 锚定:把「触发那一刻焦点落在内容里的相对位置」钉住,否则列数一变内容总高
  // 跟着变,画面会整体上下漂。
  double _anchorOff = 0, _anchorContent = 0, _focalY = 0;

  // ---- 进出堆的过场 ----
  //
  // 走 Material 的 fade-through:先把旧内容淡出,**在中间换掉**,再淡入并从 94%
  // 长回原样。两头不重叠正是这个范式的用意 —— 封面墙与堆内网格没有任何共同元素,
  // 强行交叉淡化只会糊成一团。
  //
  // 相册首页和图片列表各有自己的 ScrollController，切换时不用在绘制后 jumpTo，
  // 也不会把旧页的滚动位置短暂画在新页上。
  late final AnimationController _open = AnimationController(
    vsync: this,
    duration: _kOpenDuration,
  );

  /// 淡出 60 + 淡入 120。
  static const _kOpenDuration = Duration(milliseconds: 180);

  /// 淡出占整段的比例;之后是淡入。
  static const _kFadeOut = 1 / 3;

  String? _pendingOpen;
  bool _openApplied = true;

  /// 封面墙的滚动位置。进堆时记下,回来时还原 —— 逛到一半点进去,回来还在原处。
  double _wallOffset = 0;

  /// 堆叠视图里**已经点开**的那一堆(键);null = 正看封面墙。
  ///
  /// 换分组维度时清掉(那一堆在新维度下不存在)。**筛选变化不清** —— 堆是从
  /// 筛选后的集合算出来的,所以在堆里搜索是在这一堆内收窄;收窄到空时这一堆
  /// 自己就没了,build 里那句 firstOrNull 取不到,自动退回封面墙。
  String? _openKey;

  /// 顶栏尾部那几颗文字按钮(多选 / 全选 / 完成)的样式。
  ///
  /// M3 的 TextButton 默认 `minimumSize: Size(64, 40)`,而「多选」两个字才二十
  /// 来像素宽 —— 撑到 64 之后,多出来的宽度平摊到两侧成了额外内边距,文字被推得
  /// 离右缘比左边标题离左缘远出十来像素,一眼就是右边没贴边。这里把最小宽度放开、
  /// 内边距写死成 12,配合容器的 8,文字落点与左边的 20 对齐。
  ///
  /// 高度仍留 40,且 tapTargetSize 保持默认(padded)—— 触摸区照样撑到 48,
  /// 只是不再把视觉往里推。
  static final _headerBtn = TextButton.styleFrom(
    minimumSize: const Size(0, 40),
    padding: const EdgeInsets.symmetric(horizontal: 12),
  );

  // ---- 多选操作栏的几何 ----
  static const _actH = 46.0;
  static const _actGap = 10.0;

  /// 跟着 [_saveDone] 刷新的进度文案。
  Widget _progressLabel(String Function(int done) text) =>
      ValueListenableBuilder<int>(
        valueListenable: _saveDone,
        builder: (_, done, _) => Text(
          text(done),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: context.texts.bodyMedium!.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
      );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _dateTick = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted && _dateFilter.active) setState(() {});
    });
    _morph.addStatusListener(_onMorphDone);
    _morph.addListener(_onMorphTick);
    _open.addListener(_onOpenTick);
    if (_picking) {
      // 挑图从封面墙进;图库自己的落点、提示都不碰
      _albumHome = true;
      _activeAlbumId = null;
      _selecting = _multiPick;
      _ctrl;
      return;
    }
    if (widget.trash) {
      _albumHome = false;
      _activeAlbumId = trashId;
    }
    _ctrl;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final gallery = ref.read(galleryProvider.notifier);
      gallery.purgeExpiredTrash();
      gallery.purgeExpiredStaged();
    });
    // 相册数据是从备份恢复的 / 读不出来:打开时说一次(读不出来时「新建」是灰
    // 的,不说看不出为什么)。和下面的首次提示撞上时先说这个,那条留到下次。
    final albums = ref.read(appStoresProvider).albums;
    final warning = albums.warning;
    if (warning != null) {
      albums.warning = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) hintSnack(context, warning);
      });
      return;
    }
    _maybeGridHint();
  }

  /// 首次进入非空图片网格时提一次长按预览。
  void _maybeGridHint() {
    if (_picking || _albumHome || _inTrash) return;
    if (ref.read(galleryProvider).results.isEmpty) return;
    final prefs = ref.read(prefsStoreProvider);
    if (prefs.get(_kGridHintKey) != null) return;
    prefs.write(key: _kGridHintKey, value: '1');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        hintSnack(
          context,
          context.l10n.hintLongPressPreview,
          icon: Icons.touch_app_outlined,
        );
      }
    });
  }

  /// 过渡每一帧:推进插值进度并回正滚动位置。
  void _onMorphTick() {
    setState(() => _t = Motion.emphasized.transform(_morph.value));
    _reanchorAfterLayout();
  }

  void _onMorphDone(AnimationStatus st) {
    if (st != AnimationStatus.completed) return;
    _endMorph();
    _persistCols();
  }

  /// 进出堆:淡出跑到一半时把内容换掉,后半段淡入。
  /// 每帧的透明度 / 缩放由 [_openLayer] 自己跟,这里只管换内容那一下 ——
  /// 不整页 setState,否则过场每一帧都要把筛选、分组、相册归属重算一遍。
  void _onOpenTick() {
    if (_openApplied || _open.value < _kFadeOut) return;
    _openApplied = true;
    _applyOpen();
  }

  /// 开一次过场,内容不当场换,交给 [_onOpenTick] 在过场中点换。
  void _startOpen() {
    _openApplied = false;
    _open.forward(from: 0);
  }

  /// 点开某一堆 / 回封面墙。
  void _setOpen(String? key) {
    if (key == _openKey) return;
    _pendingOpen = key;
    _startOpen();
  }

  void _setAlbumHome(bool home) {
    if (home == _albumHome) return;
    if (home) _searchFocus.unfocus();
    _pendingAlbumHome = home;
    _startOpen();
  }

  /// 正看着回收站。
  bool get _inTrash => !_albumHome && _activeAlbumId == trashId;

  /// 正看着暂存。
  bool get _inStaged => !_albumHome && _activeAlbumId == stagingId;

  /// 正看着已保存相册。
  bool get _inSaved => !_albumHome && _activeAlbumId == savedId;

  void _openAlbum(String? id) {
    _pendingAlbumId = id;
    _setAlbumHome(false);
  }

  /// 选定单张回填画布并关掉相册页;不在当前浏览相册时直接切换到当前查看的这本相册。
  void _selectAndClose(String imageId) {
    ref.read(generationProvider.notifier).select(null);
    final scope = ref.read(galleryBrowseAlbumProvider);
    final targetScope = _activeAlbumId;
    if (targetScope != trashId && targetScope != scope) {
      try {
        ref
            .read(albumsProvider.notifier)
            .browse(targetScope, keepGeneration: false);
      } catch (_) {}
    }
    ref.read(galleryProvider.notifier).select(imageId);
    Navigator.of(context).pop();
  }

  Future<void> _createAlbum({String? groupId}) async {
    final id = await showAlbumName(context, initialGroupId: groupId);
    if (id != null && mounted) {
      final created = ref.read(albumsProvider).album(id);
      if (created?.groupId case final gid?) _expandGroupIfCollapsed(gid);
    }
  }

  Future<void> _createAlbumGroup() async {
    await showAlbumGroupName(context);
  }

  Future<void> _renameAlbumGroup(AlbumGroup group) async {
    await showAlbumGroupName(context, group: group);
  }

  Future<void> _deleteAlbumGroup(AlbumGroup group) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.ungroupQ(group.name)),
        content: Text(context.l10n.ungroupBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.ungroupAction),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(albumsProvider.notifier).deleteGroup(group.id);
      if (mounted) {
        hintSnack(
          context,
          context.l10n.groupUngrouped(group.name),
          icon: Icons.folder_off_outlined,
        );
      }
    } catch (e) {
      if (mounted) albumError(context, e);
    }
  }

  void _toggleGroupCollapsed(String key) {
    final current = ref.read(uiPrefsProvider).collapsedAlbumGroups;
    final next = {...current};
    if (!next.remove(key)) next.add(key);
    ref
        .read(uiPrefsProvider.notifier)
        .patch((p) => p.copyWith(collapsedAlbumGroups: next));
  }

  void _toggleGroupExpanded(String groupId) {
    final current = ref.read(uiPrefsProvider).expandedAlbumGroups;
    final next = {...current};
    if (!next.remove(groupId)) next.add(groupId);
    ref
        .read(uiPrefsProvider.notifier)
        .patch((p) => p.copyWith(expandedAlbumGroups: next));
  }

  void _expandGroupIfCollapsed(String key) {
    final current = ref.read(uiPrefsProvider).collapsedAlbumGroups;
    if (!current.contains(key)) return;
    ref
        .read(uiPrefsProvider.notifier)
        .patch(
          (p) => p.copyWith(
            collapsedAlbumGroups: {...p.collapsedAlbumGroups}..remove(key),
          ),
        );
  }

  void _enterSortMode() {
    final data = ref.read(albumsProvider);
    _sortOrder = [...data.order];
    _sortAlbumGroups = {for (final a in data.albums) a.id: a.groupId};
    _sortGroupOrder = [for (final g in data.groups) g.id];
    _sortRev++;
  }

  void _exitSortMode() {
    _sortOrder = null;
    _sortAlbumGroups = null;
    _sortGroupOrder = null;
    _sortRev++;
  }

  Future<void> _moveAlbumsToGroup(
    Set<String> albumIds, {
    String? currentGroupId,
    bool single = false,
  }) async {
    if (_organizing || albumIds.isEmpty) return;
    final data = ref.read(albumsProvider);
    final hasGrouped = albumIds.any((id) => data.album(id)?.groupId != null);
    setState(() => _organizing = true);
    try {
      final pick = await showAlbumGroupPicker(
        context,
        currentGroupId: currentGroupId,
        showCurrentMark: single,
        showUngrouped: single ? currentGroupId != null : hasGrouped,
      );
      if (!mounted || pick == null) return;
      final changed = await ref
          .read(albumsProvider.notifier)
          .setAlbumsGroup(albumIds, pick.groupId);
      if (!mounted) return;
      if (pick.groupId != null) {
        _expandGroupIfCollapsed(pick.groupId!);
      } else {
        _expandGroupIfCollapsed('');
      }
      if (_selecting) _exitSelect();
      final l = context.l10n;
      final groupName = ref.read(albumsProvider).groupName(pick.groupId);
      hintSnack(
        context,
        changed == 0
            ? (pick.groupId == null
                  ? l.albumsAlreadyUngrouped
                  : l.albumsAlreadyInGroup(groupName))
            : (pick.groupId == null
                  ? l.removedAlbumsFromGroup(changed)
                  : l.movedAlbumsToGroup(changed, groupName)),
        icon: pick.groupId == null
            ? Icons.folder_off_outlined
            : Icons.drive_file_move_outline,
      );
    } catch (e) {
      if (mounted) albumError(context, e);
    } finally {
      if (mounted) setState(() => _organizing = false);
    }
  }

  /// 长按相册卡:只弹出锚定在卡片旁的操作菜单,不再放大封面预览。
  Future<void> _albumLongPress(
    String? id,
    Rect from, {
    required bool isSave,
  }) async {
    Haptics.medium();
    final own =
        id != null &&
        id != stagingId &&
        id != savedId &&
        id != favoritesId &&
        id != trashId;
    final trashed = ref.read(galleryProvider).trash.isNotEmpty;
    final nav = Navigator.of(context);
    final box = nav.overlay?.context.findRenderObject() as RenderBox?;
    final at = box == null ? from : box.globalToLocal(from.topLeft) & from.size;
    final picked = await nav.push(
      _AlbumMenuRoute(
        from: at,
        actions: [
          if (id == trashId && trashed)
            (icon: Icons.restore, label: '全部恢复', value: 'restore'),
          if ((own || id == null || id == stagingId) && !isSave)
            (
              icon: Icons.move_to_inbox_outlined,
              label: '设为保存相册',
              value: 'save',
            ),
          if (own)
            (
              icon: Icons.drive_file_move_outline,
              label: '移至分组',
              value: 'group',
            ),
          if (own)
            (
              icon: Icons.drive_file_rename_outline,
              label: '重命名',
              value: 'rename',
            ),
          if (own) (icon: Icons.open_with, label: '排序', value: 'reorder'),
        ],
        danger: own
            ? (icon: Icons.delete_outline, label: '删除相册', value: 'delete')
            : id == trashId && trashed
            ? (
                icon: Icons.delete_forever_outlined,
                label: '清空回收站',
                value: 'empty',
              )
            : null,
      ),
    );
    if (picked != null && mounted) await _albumMenu(id, picked);
  }

  Future<void> _albumMenu(String? id, String action) async {
    final notifier = ref.read(albumsProvider.notifier);
    final gallery = ref.read(galleryProvider.notifier);
    final trash = [for (final t in ref.read(galleryProvider).trash) t.image.id];
    try {
      if (action == 'restore') {
        final n = gallery.restoreTrash(trash);
        hintSnack(context, context.l10n.restoredN(n), icon: Icons.restore);
      } else if (action == 'empty') {
        if (!await _confirmPurge(
              context.l10n.emptyTrashQ,
              context.l10n.clear,
            ) ||
            !mounted) {
          return;
        }
        gallery.purgeTrash(trash);
        hintSnack(
          context,
          context.l10n.deletedForeverN(trash.length),
          icon: Icons.delete_forever_outlined,
        );
      } else if (action == 'save') {
        _setSaveAlbum(id);
      } else if (action == 'group' && id != null) {
        await _moveAlbumsToGroup(
          {id},
          currentGroupId: ref.read(albumsProvider).album(id)?.groupId,
          single: true,
        );
      } else if (action == 'reorder') {
        setState(_enterSortMode);
      } else if (action == 'rename' && id != null) {
        await showAlbumName(context, album: ref.read(albumsProvider).album(id));
      } else if (action == 'delete' && id != null) {
        final name = ref.read(albumsProvider).name(id);
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(context.l10n.deleteAlbumQ(name)),
            content: Text(context.l10n.deleteAlbumBody),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text(context.l10n.cancel),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(context.l10n.deleteAlbum),
              ),
            ],
          ),
        );
        if (confirmed == true && mounted) await notifier.delete(id);
      }
    } catch (e) {
      if (mounted) albumError(context, e);
    }
  }

  /// 拖着 [from] 进了 [to] 那张卡:换到 [to] 的位置,其间的往后 / 往前让一格;
  /// 跨分组拖放时同步切到目标卡片所在分组。
  void _sortMove(String from, String to) {
    final order = _sortOrder;
    if (order == null || from == to) return;
    final next = [...order];
    final i = next.indexOf(to);
    if (i < 0 || !next.remove(from)) return;
    next.insert(i, from);
    final groups = _sortAlbumGroups;
    setState(() {
      _sortOrder = next;
      if (groups != null &&
          groups.containsKey(from) &&
          groups.containsKey(to)) {
        _sortAlbumGroups = {...groups, from: groups[to]};
      }
      _sortRev++;
    });
  }

  Future<void> _saveSort() async {
    final order = _sortOrder;
    if (order == null) return;
    try {
      await ref
          .read(albumsProvider.notifier)
          .reorderWithGroups([...order], {...?_sortAlbumGroups});
    } catch (e) {
      if (!mounted) return;
      albumError(context, e);
      if (_sortOrder != null) {
        setState(_enterSortMode);
      }
    }
  }

  void _moveGroupOrder(String groupId, int delta) {
    final order = _sortGroupOrder;
    if (order == null) return;
    final i = order.indexOf(groupId);
    final j = i + delta;
    if (i < 0 || j < 0 || j >= order.length) return;
    final next = [...order];
    final moved = next.removeAt(i);
    next.insert(j, moved);
    Haptics.selection();
    setState(() {
      _sortGroupOrder = next;
      _sortRev++;
    });
    unawaited(_saveGroupSort());
  }

  Future<void> _saveGroupSort() async {
    final order = _sortGroupOrder;
    if (order == null) return;
    try {
      await ref.read(albumsProvider.notifier).reorderGroups([...order]);
    } catch (e) {
      if (!mounted) return;
      albumError(context, e);
      if (_sortOrder != null) setState(_enterSortMode);
    }
  }

  void _setSaveAlbum(String? id) {
    try {
      ref.read(albumsProvider.notifier).setSave(id);
      if (mounted) {
        hintSnack(
          context,
          context.l10n.newImagesSaveTo(ref.read(albumsProvider).name(id)),
        );
      }
    } catch (e) {
      if (mounted) albumError(context, e);
    }
  }

  void _applyOpen() {
    final albumHome = _pendingAlbumHome;
    if (albumHome != null) {
      _pendingAlbumHome = null;
      _remember();
      setState(() {
        _albumHome = albumHome;
        _activeAlbumId = albumHome ? null : _pendingAlbumId;
        _pendingAlbumId = null;
        _openKey = null;
        if (!albumHome) _groupBy = GalleryGroupBy.day;
      });
      _maybeGridHint();
      return;
    }
    final key = _pendingOpen;
    // 从封面墙进堆:记下墙滚到哪了,回来时还原
    if (_openKey == null && _ctrlReady(_ctrl)) _wallOffset = _ctrl.offset;
    final want = key == null ? _wallOffset : 0.0;
    setState(() => _openKey = key);
    // 新内容的高度要等布局跑完才知道,位置只能帧后再落。这一刻画面正淡着,看不见。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_ctrlReady(_ctrl)) return;
      _ctrl.jumpTo(want.clamp(0.0, _ctrl.position.maxScrollExtent));
    });
  }

  /// 落定:目标列数坐实成当前列数。中途被新的一档打断时也走这里。
  void _endMorph() {
    final to = _toCols;
    if (to == null) return;
    setState(() {
      _cols = to;
      _toCols = null;
      _t = 0;
    });
  }

  // ---- 「全部相册」滚动位置与回顶 ----

  bool _ctrlReady(ScrollController c) =>
      c.hasClients &&
      c.positions.length == 1 &&
      c.position.hasContentDimensions &&
      c.position.hasViewportDimension;

  /// 记下眼下停的位置。
  ///
  /// 有搜索词或模型筛选时不记:那是筛过的列表,而这两样关弹层就清,下次打开对着的
  /// 是没筛的列表,拿筛过的位置去落只会错位 —— 停在筛之前记的那一次上。进出堆的
  /// 过场中也不记。
  void _remember() {
    if (_picking ||
        _albumHome ||
        _groupBy != GalleryGroupBy.day ||
        _openKey != null ||
        _query.isNotEmpty ||
        _modelFilter != null ||
        _open.isAnimating) {
      return;
    }
    if (!_ctrl.hasClients || _ctrl.positions.length != 1) return;
    final p = _ctrl.position;
    if (!p.hasContentDimensions) return;
    if (_activeAlbumId == null) {
      _allAlbumOffset = p.pixels;
    } else {
      _albumOffsets[_activeAlbumId!] = p.pixels;
    }
  }

  /// 回顶。离得远时先跳到离顶一屏半的地方再滑:一路滑过几十屏会把沿途每一行
  /// 缩略图都建出来、读一遍盘,滑的那一两秒全是卡的。
  void _scrollToTop() {
    final c = _listCtrl;
    if (!_ctrlReady(c)) return;
    final p = c.position;
    final near = p.viewportDimension * 1.5;
    if (p.pixels > near) c.jumpTo(near);
    c.animateTo(0, duration: Motion.slow, curve: Motion.emphasized);
  }

  /// 顶栏的回顶按钮:滚过一屏才出现,回到一屏以内收起。只跟着滚动重建它自己。
  Widget _topButton(ColorScheme scheme, {required bool hasList}) =>
      ListenableBuilder(
        listenable: _listCtrl,
        builder: (context, _) {
          final c = _listCtrl;
          final far =
              hasList &&
              c.hasClients &&
              c.positions.length == 1 &&
              c.position.hasViewportDimension &&
              c.offset > c.position.viewportDimension;
          return AnimatedSwitcher(
            duration: Motion.fast,
            transitionBuilder: (child, a) => FadeTransition(
              opacity: a,
              child: SizeTransition(
                sizeFactor: a,
                axis: Axis.horizontal,
                child: child,
              ),
            ),
            child: far
                ? IconButton(
                    key: const ValueKey(true),
                    onPressed: _scrollToTop,
                    visualDensity: VisualDensity.compact,
                    tooltip: context.l10n.backToTop,
                    icon: Icon(
                      Icons.vertical_align_top,
                      size: 21,
                      color: scheme.onSurfaceVariant,
                    ),
                  )
                : const SizedBox.shrink(key: ValueKey(false)),
          );
        },
      );

  @override
  void deactivate() {
    // 关弹层前最后记一次:开着期间出了新图、删了图,内容高变了却没滚过,
    // 滚动监听是收不到的
    _remember();
    super.deactivate();
  }

  @override
  void dispose() {
    // 回收站不记:下次打开回到相册首页。挑图不记
    if (!_picking) {
      _resumeAllAlbum = !_albumHome && !_inTrash;
      _resumeAlbumId = _albumHome || _inTrash ? null : _activeAlbumId;
    }
    _remember();
    _saveDone.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _dateTick.cancel();
    _edgeTicker?.dispose();
    _morph.dispose();
    _open.dispose();
    _albumCtrl.dispose();
    for (final ctrl in _photoCtrls.values) {
      ctrl.dispose();
    }
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _toggleSearch() {
    setState(() {
      _searchOpen = !_searchOpen;
      if (!_searchOpen) {
        _searchCtrl.clear();
        _query = '';
      }
    });
    // 只有明确点开搜索才弹键盘
    _searchOpen ? _searchFocus.requestFocus() : _searchFocus.unfocus();
  }

  void _onSearchChanged(String v) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 250), () {
      if (mounted) setState(() => _query = v);
    });
  }

  // ---- 筛选谓词(模型 × 时间 × 搜索,全 AND) ----

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted && _dateFilter.active) {
      setState(() {});
    }
  }

  // build 的派生数据按输入缓存:勾选、拖选、捏合这些只改界面状态的重建不再整库重算
  List<Object?>? _viewKey;
  _GridView? _view;

  _GridView _deriveView(
    GalleryState state,
    AlbumsData albumData,
    Map<String, GallerySearchMeta> byId,
    Map<String, List<GroupTag>> tags,
    DateTime now, {
    required bool foldStacks,
  }) {
    final key = <Object?>[
      state.results,
      state.trash,
      albumData,
      byId,
      tags,
      _inTrash,
      _inStaged,
      _inSaved,
      _albumHome,
      _activeAlbumId,
      _picking,
      _sortRev,
      _groupBy,
      _openKey,
      _query,
      _modelFilter,
      _dateFilter,
      foldStacks,
      allPhotosName,
      l10nNow.ungroupedAlbums,
      // 相对日期筛选按分钟走,「今天 / 昨天」段头按天走
      _dateFilter.active ? now.millisecondsSinceEpoch ~/ 60000 : 0,
      now.year * 10000 + now.month * 100 + now.day,
    ];
    final last = _viewKey;
    final cached = _view;
    if (cached != null && last != null && _sameKey(last, key)) return cached;

    final inTrash = _inTrash;
    final inStaged = _inStaged;
    final inSaved = _inSaved;
    final results = state.results;
    final trashed = [for (final t in state.trash) t.image];
    final stagedItems = [
      for (final r in results)
        if (r.staged) r,
    ];
    final savedItems = [
      for (final r in results)
        if (r.saved) r,
    ];
    final keptItems = [
      for (final r in results)
        if (!r.staged) r,
    ];
    final albumResults = _albumHome
        ? const <ResultImage>[]
        : inTrash
        ? trashed
        : inStaged
        ? stagedItems
        : inSaved
        ? savedItems
        : _activeAlbumId == null
        ? keptItems
        : keptItems
              .where((r) => albumData.contains(_activeAlbumId, r.id))
              .toList();
    // 筛选管线(先廉价的时间,再查表;相册首页不展示照片网格,直接跳过)
    final terms = _albumHome ? const <String>[] : searchTerms(_query);
    final inDate = _dateFilter.matcher(now);
    // 回收站不筛选(筛选条在那一页不显示)
    final filtered = _albumHome
        ? const <ResultImage>[]
        : inTrash
        ? albumResults
        : <ResultImage>[
            for (final r in albumResults)
              if (inDate(r.createdAt) &&
                  _passModel(r, byId) &&
                  _passQuery(r, byId, terms))
                r,
          ];
    // 回收站按删除那天分段,段头报还剩几天
    final deletedAt = inTrash
        ? {for (final t in state.trash) t.image.id: t.deletedAt}
        : const <String, int>{};
    final useStacks =
        !_albumHome && !inTrash && !_groupBy.stacked && !_picking && foldStacks;
    final groups = _albumHome
        ? const <GalleryGroup>[]
        : _groupBy.stacked
        ? groupByTags(filtered, tags)
        : useStacks
        ? const <GalleryGroup>[]
        : inTrash
        ? groupByDay(filtered, now, at: (r) => deletedAt[r.id] ?? 0)
        : groupByDay(filtered, now);
    final open = _albumHome || _openKey == null
        ? null
        : groups.where((g) => g.key == _openKey).firstOrNull;
    // 查表而不是逐个在列表里找:单堆展开时严格限定在当前堆内，杜绝误选堆外隐藏图
    final activeItems = open != null ? open.items : filtered;
    final visible = {for (final r in _picking ? results : activeItems) r.id};
    final stackDayGroups = !useStacks
        ? const <GalleryStackDayGroup>[]
        : groupStacksByDay(
            collapseGalleryStacks(
              filtered,
              byId,
              allById: {
                for (final r in results) r.id: r,
                for (final t in state.trash) t.image.id: t.image,
              },
            ),
            now,
          );
    final stackIdsByLead = !useStacks
        ? const <String, List<String>>{}
        : <String, List<String>>{
            for (final g in stackDayGroups)
              for (final s in g.stacks)
                if (s.isStacked) s.lead.id: [for (final r in s.items) r.id],
          };
    // 相册墙只在相册首页用得上
    final effOrder = _sortOrder == null
        ? albumData.order
        : albumData.reorder(_sortOrder!).order;
    final hasGroups = albumData.groups.isNotEmpty;
    final byAlbum = _albumHome
        ? albumData.bucketByAlbum(keptItems, (r) => r.id)
        : const <String, List<ResultImage>>{};
    GalleryGroup albumCardOf(String id) => id == trashId
        ? (key: trashId, label: trashName, items: trashed)
        : (
            key: id,
            label: albumData.name(id),
            items: byAlbum[id] ?? const <ResultImage>[],
          );

    final allPhotosCovers = !_albumHome
        ? const <ResultImage>[]
        : () {
            final out = <ResultImage>[];
            final pinned = albumCoverOf(albumData, null, keptItems);
            if (pinned != null) out.add(pinned);
            for (final r in keptItems) {
              if (out.length >= 3) break;
              if (out.any((e) => e.id == r.id)) continue;
              out.add(r);
            }
            return out;
          }();
    final favoritesCount = _albumHome
        ? (byAlbum[favoritesId] ?? const <ResultImage>[]).length
        : 0;
    final trashCount = trashed.length;

    final userAlbums = !_albumHome || hasGroups
        ? const <GalleryGroup>[]
        : <GalleryGroup>[
            for (final id in effOrder)
              if (id != favoritesId && id != trashId) albumCardOf(id),
          ];

    final albumSections = !_albumHome || !hasGroups
        ? const <_AlbumSection>[]
        : () {
            final effGroups = _sortGroupOrder == null
                ? albumData.groups
                : albumData.reorderGroups(_sortGroupOrder!).groups;
            final byId = <String, ({GalleryAlbum album, GalleryGroup card})>{
              for (final a in albumData.albums)
                a.id: (album: a, card: albumCardOf(a.id)),
            };
            String? groupOf(GalleryAlbum a) =>
                _sortAlbumGroups != null && _sortAlbumGroups!.containsKey(a.id)
                ? _sortAlbumGroups![a.id]
                : a.groupId;
            final orderedUser = [for (final id in effOrder) ?byId[id]];
            final out = <_AlbumSection>[];
            for (final grp in effGroups) {
              final cards = [
                for (final e in orderedUser)
                  if (groupOf(e.album) == grp.id) e.card,
              ];
              if (_picking && cards.isEmpty) continue;
              out.add((
                groupId: grp.id,
                group: grp,
                label: grp.name,
                albums: cards,
              ));
            }
            // 未分组相册留在底层
            final ungrouped = [
              for (final e in orderedUser)
                if (groupOf(e.album) == null) e.card,
            ];
            if (ungrouped.isNotEmpty) {
              out.add((
                groupId: null,
                group: null,
                label: l10nNow.ungroupedAlbums,
                albums: ungrouped,
              ));
            }
            return out;
          }();

    final order = _albumHome
        ? const <String>[]
        : [
            if (open != null)
              for (final r in open.items) r.id
            else if (useStacks)
              for (final g in stackDayGroups)
                for (final s in g.stacks) s.lead.id
            else if (!_groupBy.stacked)
              for (final g in groups)
                for (final r in g.items) r.id,
          ];
    _viewKey = key;
    return _view = (
      albumResults: albumResults,
      filtered: filtered,
      stagedItems: stagedItems,
      savedCount: savedItems.length,
      keptCount: keptItems.length,
      visible: visible,
      deletedAt: deletedAt,
      groups: groups,
      stackDayGroups: stackDayGroups,
      stackIdsByLead: stackIdsByLead,
      allPhotosCovers: allPhotosCovers,
      favoritesCount: favoritesCount,
      trashCount: trashCount,
      userAlbums: userAlbums,
      albumSections: albumSections,
      open: open,
      order: order,
    );
  }

  static bool _sameKey(List<Object?> a, List<Object?> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i]) && a[i] != b[i]) return false;
    }
    return true;
  }

  bool _passModel(ResultImage r, Map<String, GallerySearchMeta> byId) {
    final want = _modelFilter;
    if (want == null) return true;
    return (byId[r.id]?.model ?? '') == want;
  }

  bool _passQuery(
    ResultImage r,
    Map<String, GallerySearchMeta> byId,
    List<String> terms,
  ) {
    if (terms.isEmpty) return true;
    final meta = byId[r.id];
    return meta != null && searchMatch(meta.text, terms);
  }

  /// 单选弹层(模型/时间共用):选项 = (文案, 值, 计数);值用单元素 record
  /// 包一层再 pop,可空的 T(全部=null)才与「取消」区分得开。
  Future<void> _pickFilter<T>({
    required String title,
    required List<(String, T, int?)> options,
    required T current,
    required ValueChanged<T> onPick,
  }) async {
    final scheme = context.scheme;
    // 弹层关闭后焦点会回落到搜索框(它一直在树里),不先收就会顺带弹出键盘
    _searchFocus.unfocus();
    final picked = await showModalBottomSheet<(T,)>(
      context: context,
      isScrollControlled: true,
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .85,
      ),
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
                child: Row(
                  children: [
                    Text(
                      title,
                      style: context.texts.titleMedium!.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
              for (final (label, value, count) in options)
                ListTile(
                  dense: true,
                  onTap: () => Navigator.pop(ctx, (value,)),
                  title: Text(label, style: context.texts.bodyMedium),
                  trailing: value == current
                      ? Icon(Icons.check, size: 18, color: scheme.primary)
                      : (count == null
                            ? null
                            : Text(
                                '$count',
                                style: mono(
                                  context,
                                  size: 12,
                                  color: scheme.outline,
                                ),
                              )),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
    if (picked != null) onPick(picked.$1);
  }

  void _pickModelFilter(
    List<ResultImage> results,
    Map<String, GallerySearchMeta> byId,
  ) {
    // 模型清单按整库统计(不按筛选后,免得选中一个后其余选项全消失)
    final counts = <String, int>{};
    for (final r in results) {
      counts.update(byId[r.id]?.model ?? '', (v) => v + 1, ifAbsent: () => 1);
    }
    final models = [
      for (final k in counts.keys)
        if (k.isNotEmpty) k,
    ]..sort((a, b) => counts[b]!.compareTo(counts[a]!));
    _pickFilter<String?>(
      title: context.l10n.filterByModel,
      current: _modelFilter,
      options: [
        (context.l10n.all, null, null),
        for (final m in models) (modelName(m), m, counts[m]),
        if ((counts[''] ?? 0) > 0) (context.l10n.unknown, '', counts['']),
      ],
      onPick: (v) => setState(() => _modelFilter = v),
    );
  }

  Future<void> _pickTimeFilter() async {
    _searchFocus.unfocus();
    final filter = await showGalleryDateFilter(context, _dateFilter);
    if (filter == null || !mounted) return;
    ref
        .read(uiPrefsProvider.notifier)
        .patch((p) => p.copyWith(galleryDateFilter: filter));
    setState(() => _dateFilter = filter);
  }

  void _pickGroupBy() {
    // 不带计数:算另外两个维度的归属要把它们的 provider 都拉起来,而用户只是
    // 想换个分组。归不了的有多少,封面墙上那堆「未归类」自己会说。
    _pickFilter<GalleryGroupBy>(
      title: context.l10n.groupMode,
      current: _groupBy,
      options: [for (final v in GalleryGroupBy.values) (v.label, v, null)],
      onPick: (v) {
        setState(() {
          _groupBy = v;
          _openKey = null; // 换了维度,原来点开的那一堆不存在了
        });
      },
    );
  }

  Widget _chip(
    ColorScheme scheme, {
    Key? key,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    final fg = active ? context.onSelectedFill : scheme.onSurfaceVariant;
    final radius = BorderRadius.circular(17);
    return Lifted(
      radius: radius,
      enabled: !active,
      child: Material(
        key: key,
        color: active ? context.selectedFill : context.pageControlFill,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 33),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(13, 6, 8, 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: context.texts.bodySmall!.copyWith(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(Icons.arrow_drop_down, size: 19, color: fg),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _toggleChip(
    ColorScheme scheme, {
    Key? key,
    required IconData icon,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    final fg = active ? context.onSelectedFill : scheme.onSurfaceVariant;
    final radius = BorderRadius.circular(17);
    return Lifted(
      radius: radius,
      enabled: !active,
      child: Material(
        key: key,
        color: active ? context.selectedFill : context.pageControlFill,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 33),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(11, 6, 12, 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 16, color: fg),
                  const SizedBox(width: 4),
                  Text(
                    label,
                    style: context.texts.bodySmall!.copyWith(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: fg,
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

  /// 一段图的网格 sliver。分段列表与点开的单堆共用 —— 两边的交互(点选回填、
  /// 长按菜单、拖选的 MetaData 反查)必须逐条一致,写两遍迟早走岔。
  ///
  /// 缩略图本体还各带 5(描边 2.5 + 让位 2.5)的内缩,所以图与图之间实际留白 =
  /// 这里的 gap + 10。等高行排布,见 [JustifiedGridLayout]。
  Widget _gridSliver(List<ResultImage> items, String? selectedId) =>
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
        sliver: SliverGrid(
          gridDelegate: _zoomDelegate(
            (cols) =>
                JustifiedGridDelegate(items, cols: cols, gap: 6, inset: 10),
          ),
          delegate: SliverChildBuilderDelegate((_, i) {
            final r = items[i];
            // 拖选靠命中路径反查这个 id,见 _idAt
            return MetaData(
              metaData: r.id,
              child: _GridThumb(
                result: r,
                selected:
                    !_picking && !_selecting && !_inTrash && r.id == selectedId,
                picked: _selecting && _picked.contains(r.id),
                selecting: _selecting,
                // 回收站按删除时间分段,生成时刻不标
                showTime: !_inTrash,
                onTap: (from) {
                  if (_selecting) {
                    if (_busy) return;
                    _toggle(r.id);
                  } else if (_picking) {
                    Navigator.of(context).pop([r.id]);
                  } else if (_inTrash) {
                    // 回收站里的图上不了画布,点一下就是抬起看看、恢复或彻底删除
                    _thumbMenu(r.id, from);
                  } else {
                    _selectAndClose(r.id);
                  }
                },
                // 捏合期间也关:两指按住不动够 500ms 就会在其中一张上弹菜单
                onLongPress: _selecting || _pinching || _picking
                    ? null
                    : (from) => _thumbMenu(r.id, from),
              ),
            );
          }, childCount: items.length),
        ),
      );

  /// 叠栈模式的按天网格 sliver:单图直接回填画布,多图演变链 / 连抽堆点开选优清理弹层。
  /// 直接复用 [GalleryStackDayGroup.leads] 不可变列表引用，保证命中 JustifiedGridDelegate 缓存。
  Widget _stackGridSliver(GalleryStackDayGroup g, String? selectedId) {
    final stacks = g.stacks;
    final leads = g.leads;
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      sliver: SliverGrid(
        gridDelegate: _zoomDelegate(
          (cols) => JustifiedGridDelegate(leads, cols: cols, gap: 6, inset: 10),
        ),
        delegate: SliverChildBuilderDelegate((_, i) {
          final s = stacks[i];
          final r = s.lead;
          final allPicked =
              _selecting && s.items.every((e) => _picked.contains(e.id));
          return MetaData(
            metaData: r.id,
            child: _GridThumb(
              result: r,
              selected:
                  !_picking &&
                  !_selecting &&
                  !_inTrash &&
                  s.items.any((e) => e.id == selectedId),
              picked: allPicked,
              selecting: _selecting,
              stackCount: s.count,
              stackKind: s.kind,
              stackBack: s.count > 1
                  ? s.items.skip(1).take(2).toList(growable: false)
                  : const [],
              onTap: (from) {
                if (_selecting) {
                  if (_busy) return;
                  final ids = [for (final e in s.items) e.id];
                  setState(() {
                    if (allPicked) {
                      _picked.removeAll(ids);
                    } else {
                      _picked.addAll(ids);
                    }
                  });
                } else if (s.isStacked) {
                  showGalleryStackSheet(
                    context,
                    stack: s,
                    onOpenCanvas: _selectAndClose,
                    targetAlbumId:
                        _inStaged || _inSaved || _activeAlbumId == favoritesId
                        ? null
                        : _activeAlbumId,
                  );
                } else {
                  _selectAndClose(r.id);
                }
              },
              onLongPress: _selecting || _pinching || _picking
                  ? null
                  : (from) => _thumbMenu(r.id, from),
            ),
          );
        }, childCount: stacks.length),
      ),
    );
  }

  /// 叠栈模式的按天段头:显示当日真实图片总张数,多选全选覆盖栈内全部图。
  Widget _stackDayHeader(ColorScheme scheme, GalleryStackDayGroup g) {
    final showSelect = _selecting && !_picking;
    final ids = [
      for (final s in g.stacks)
        for (final r in s.items) r.id,
    ];
    final allOn = showSelect && ids.isNotEmpty && ids.every(_picked.contains);
    return Stack(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 6),
          child: Row(
            children: [
              Text(
                g.label,
                style: context.texts.titleSmall!.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 7),
              Text(
                context.l10n.imagesN(ids.length),
                style: context.texts.bodySmall!.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        if (showSelect)
          Positioned(
            right: 8,
            top: 2,
            bottom: 0,
            child: TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      if (allOn) {
                        _picked.removeAll(ids);
                      } else {
                        _picked.addAll(ids);
                      }
                    }),
              child: Text(allOn ? context.l10n.cancel : context.l10n.selectAll),
            ),
          ),
      ],
    );
  }

  /// 方案 A 用户相册海报卡(横滑卷轴与展开 2 列网格共用)。
  Widget _buildPosterCard(
    GalleryGroup g, {
    required AlbumsData albumData,
    required String? saveAlbum,
    required bool sorting,
  }) {
    final albumId = g.key;
    final cover = albumCoverOf(albumData, albumId, g.items);
    final card = EditorialPosterCard(
      label: g.label,
      count: g.items.length,
      cover: cover,
      selecting: _selecting && !_picking,
      picked: _pickedAlbums.contains(albumId),
      onLongPress: !_picking && !_selecting && !sorting && !_pinching
          ? (from) =>
                _albumLongPress(albumId, from, isSave: saveAlbum == albumId)
          : null,
      onTap: sorting
          ? () {}
          : () => setState(() {
              if (_selecting && !_picking) {
                if (_busy) return;
                if (!_pickedAlbums.remove(albumId)) _pickedAlbums.add(albumId);
              } else {
                _openAlbum(albumId);
              }
            }),
    );
    return KeyedSubtree(
      key: ValueKey(albumId),
      child: sorting
          ? _AlbumSortCell(
              id: albumId,
              card: card,
              onMove: _sortMove,
              onDrop: () => unawaited(_saveSort()),
            )
          : card,
    );
  }

  /// 方案 A 用户相册 3:4 海报网格 sliver(默认 2 列,双指捏合可调 2~4 列)。
  Widget _posterGridSliver(
    List<GalleryGroup> items, {
    required AlbumsData albumData,
    required String? saveAlbum,
    required bool sorting,
  }) {
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 10),
      sliver: SliverGrid(
        gridDelegate: _zoomDelegate((cols) {
          final c = (cols - 1).clamp(2, 4);
          return SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: c,
            mainAxisSpacing: 12,
            crossAxisSpacing: 10,
            childAspectRatio: 0.75,
          );
        }),
        delegate: SliverChildBuilderDelegate(
          (_, i) => _buildPosterCard(
            items[i],
            albumData: albumData,
            saveAlbum: saveAlbum,
            sorting: sorting,
          ),
          childCount: items.length,
          findChildIndexCallback: (key) {
            final i = items.indexWhere((g) => ValueKey(g.key) == key);
            return i < 0 ? null : i;
          },
        ),
      ),
    );
  }

  /// 方案 A 分组横滑画廊卷轴 sliver。
  Widget _posterShelfSliver(
    List<GalleryGroup> items, {
    required String? groupId,
    required AlbumsData albumData,
    required String? saveAlbum,
  }) => SliverToBoxAdapter(
    child: Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 10),
      child: SizedBox(
        height: 196,
        child: ListView.separated(
          key: PageStorageKey<String>('album-shelf-${groupId ?? ''}'),
          scrollDirection: Axis.horizontal,
          physics: _pinching || _morph.isAnimating
              ? const _FrozenScrollPhysics()
              : null,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          itemCount: items.length,
          separatorBuilder: (_, _) => const SizedBox(width: 10),
          itemBuilder: (_, i) => SizedBox(
            width: 148,
            child: _buildPosterCard(
              items[i],
              albumData: albumData,
              saveAlbum: saveAlbum,
              sorting: false,
            ),
          ),
        ),
      ),
    ),
  );

  /// 角色 / 画风堆叠封面墙:一堆一张卡。点一下进那一堆;多选态下点一下整堆全勾/全取消。
  Widget _stackSliver(ColorScheme scheme, List<GalleryGroup> groups) {
    const pad = 12.0 * 2, gap = 6.0;
    final textH = 44 * MediaQuery.textScalerOf(context).scale(1);
    return SliverLayoutBuilder(
      builder: (_, cons) => SliverPadding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
        sliver: SliverGrid(
          gridDelegate: _zoomDelegate((cols) {
            final cellW =
                (cons.crossAxisExtent - pad - gap * (cols - 1)) / cols;
            return SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: cols,
              mainAxisSpacing: 12,
              crossAxisSpacing: gap,
              mainAxisExtent: cellW + textH,
            );
          }),
          delegate: SliverChildBuilderDelegate((_, i) {
            final g = groups[i];
            final ids = _selecting
                ? [for (final r in g.items) r.id]
                : const <String>[];
            final allOn = _selecting && ids.every(_picked.contains);
            return GalleryStackCard(
              group: g,
              selecting: _selecting && !_picking,
              picked: _selecting && !_picking && allOn,
              stacked: true,
              onTap: () => setState(() {
                if (_selecting && !_picking) {
                  if (_busy) return;
                  allOn ? _picked.removeAll(ids) : _picked.addAll(ids);
                } else {
                  _setOpen(g.key);
                }
              }),
            );
          }, childCount: groups.length),
        ),
      ),
    );
  }

  /// 大相册分组段头:折叠箭头 + 组名 + 相册数;常态右侧提供卷轴/展开切换及本组新建 /
  /// 重命名 / 解散按钮,多选态右侧提供整组全选,排序态右侧提供分组上移 / 下移。
  Widget _albumGroupSectionHeader(
    ColorScheme scheme,
    _AlbumSection section, {
    required bool collapsed,
    required bool expandedGrid,
    required int groupIndex,
    required int groupCount,
    required bool readOnly,
  }) {
    final group = section.group;
    final ids = [for (final a in section.albums) a.key];
    final allOn = ids.isNotEmpty && ids.every(_pickedAlbums.contains);
    final sorting = _sortOrder != null;
    final compactBtn = IconButton.styleFrom(
      fixedSize: const Size(30, 30),
      minimumSize: const Size(30, 30),
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 10, 4),
      child: SizedBox(
        height: 36,
        child: Row(
          children: [
            Expanded(
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => _toggleGroupCollapsed(section.groupId ?? ''),
                onLongPress:
                    group != null &&
                        !_picking &&
                        !_selecting &&
                        !sorting &&
                        !readOnly
                    ? () {
                        Haptics.medium();
                        setState(_enterSortMode);
                      }
                    : null,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 2,
                    vertical: 6,
                  ),
                  child: Row(
                    children: [
                      AnimatedRotation(
                        turns: collapsed ? -0.25 : 0,
                        duration: Motion.fast,
                        curve: Motion.standard,
                        child: Icon(
                          Icons.expand_more,
                          size: 19,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          section.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.texts.titleSmall!.copyWith(
                            fontSize: 15,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        context.l10n.nAlbums(section.albums.length),
                        style: context.texts.bodySmall!.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (group != null &&
                !collapsed &&
                section.albums.length > 1 &&
                !sorting &&
                !_selecting)
              Padding(
                padding: const EdgeInsets.only(right: 2),
                child: Material(
                  color: context.pageControlFill,
                  borderRadius: BorderRadius.circular(99),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: ValueKey('group-layout-${group.id}'),
                    onTap: () => _toggleGroupExpanded(group.id),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            expandedGrid
                                ? Icons.view_carousel_outlined
                                : Icons.grid_view_rounded,
                            size: 13,
                            color: scheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            expandedGrid
                                ? context.l10n.albumShelf
                                : context.l10n.albumExpand,
                            style: context.texts.labelSmall!.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            if (_selecting && !_picking && !collapsed && ids.isNotEmpty)
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: _busy
                    ? null
                    : () => setState(
                        () => allOn
                            ? _pickedAlbums.removeAll(ids)
                            : _pickedAlbums.addAll(ids),
                      ),
                child: Text(
                  allOn ? context.l10n.cancel : context.l10n.selectAll,
                ),
              )
            else if (sorting && group != null && groupCount > 1) ...[
              IconButton(
                style: compactBtn,
                tooltip: context.l10n.moveUp,
                onPressed: groupIndex > 0
                    ? () => _moveGroupOrder(group.id, -1)
                    : null,
                icon: const Icon(Icons.keyboard_arrow_up, size: 20),
              ),
              IconButton(
                style: compactBtn,
                tooltip: context.l10n.moveDown,
                onPressed: groupIndex < groupCount - 1
                    ? () => _moveGroupOrder(group.id, 1)
                    : null,
                icon: const Icon(Icons.keyboard_arrow_down, size: 20),
              ),
            ] else if (!sorting && !_picking && group != null) ...[
              IconButton(
                style: compactBtn,
                tooltip: context.l10n.newAlbumInGroup,
                onPressed: readOnly
                    ? null
                    : () => _createAlbum(groupId: group.id),
                icon: Icon(Icons.add, size: 18, color: scheme.onSurfaceVariant),
              ),
              IconButton(
                style: compactBtn,
                tooltip: context.l10n.renameAlbumGroup,
                onPressed: readOnly ? null : () => _renameAlbumGroup(group),
                icon: Icon(
                  Icons.drive_file_rename_outline,
                  size: 17,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              IconButton(
                style: compactBtn,
                tooltip: context.l10n.ungroupAction,
                onPressed: readOnly ? null : () => _deleteAlbumGroup(group),
                icon: Icon(
                  Icons.delete_outline,
                  size: 17,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 分段段头:组名 + 张数;多选态尾部整段全选/取消。
  ///
  /// 「全选」**叠**在段头上,不排进那一行:按钮再紧凑也有 32 高(默认点按区还要
  /// 撑到 40),排进去会把每个段头撑高一截 —— 一进多选,视口上方那些段头一齐
  /// 变高,整片网格就被往下推一段。叠上去之后段头在两种状态下一样高,点按区
  /// 照样竖着占满段头。
  ///
  /// [note]:张数后面再跟一句(回收站报还剩几天)。
  Widget _groupHeader(ColorScheme scheme, GalleryGroup g, {String? note}) {
    final showSelect = _selecting && !_picking;
    final allOn = showSelect && g.items.every((r) => _picked.contains(r.id));
    return Stack(
      children: [
        Padding(
          // 跟着网格一起往里收 4:段头文字要和其下第一张图的左边缘对齐
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 6),
          child: Row(
            children: [
              Text(
                g.label,
                style: context.texts.titleSmall!.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 7),
              Text(
                note == null
                    ? context.l10n.imagesN(g.items.length)
                    : '${context.l10n.imagesN(g.items.length)} · $note',
                style: context.texts.bodySmall!.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        if (showSelect)
          Positioned(
            right: 8,
            // 段头上留白 8、下留白 6:按钮顶端让出多的那 2,中线才和组名那行对齐
            top: 2,
            bottom: 0,
            child: TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      final ids = [for (final r in g.items) r.id];
                      if (allOn) {
                        _picked.removeAll(ids);
                      } else {
                        _picked.addAll(ids);
                      }
                    }),
              child: Text(allOn ? context.l10n.cancel : context.l10n.selectAll),
            ),
          ),
      ],
    );
  }

  void _enterSelect([String? pick]) {
    setState(() {
      _selecting = true;
      if (pick != null) _picked.add(pick);
    });
  }

  void _exitSelect() {
    _dragSelectEnd();
    setState(() {
      _selecting = false;
      _picked.clear();
      _pickedAlbums.clear();
    });
  }

  void _toggle(String id) {
    final cap = widget.pickMax;
    if (cap != null && !_picked.contains(id) && _picked.length >= cap) {
      hintSnack(
        context,
        context.l10n.maxSelectN(cap),
        icon: Icons.photo_library_outlined,
      );
      return;
    }
    setState(() => _picked.contains(id) ? _picked.remove(id) : _picked.add(id));
  }

  /// 挑图多选的底栏:一颗「添加 (n)」,把勾的按勾选顺序交回。单选没有底栏。
  Widget _pickBar() {
    if (!_multiPick) return const SizedBox(width: double.infinity);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, _actGap, 16, _actGap),
        child: SizedBox(
          width: double.infinity,
          height: _actH,
          child: FilledButton(
            onPressed: _picked.isEmpty
                ? null
                : () => Navigator.pop(context, _picked.toList()),
            child: Text(context.l10n.addN(_picked.length)),
          ),
        ),
      ),
    );
  }

  // ---- 滑动选择 ----
  //
  // 只认**横向**起手。竖向留给滚动 —— 多选态下照样要能翻到别的日期去,
  // 抢了竖向就等于把列表钉死。横向一旦被判定为拖选,后续 update 无论往哪个
  // 方向走都还归这个手势。
  //
  // 选的是**区间**(对齐系统相册):起手那张到手指下面那张之间、按列表顺序的每一张,
  // 跨日期段也连着;往回拖区间缩小,退出区间的回到起手前的样子。早先是「划过哪张
  // 选哪张」,可拖到列表边上要自动往下滚时,手指停着不动、图从底下滚过去,那样就
  // 只有手指所在的那一列被选上。
  //
  // 加/减看**起手那一格**的当前状态取反:从没选中的格子起手是整片选上,
  // 从已选中的起手是整片取消。
  bool? _dragAdding;
  String? _dragAnchor, _dragCurrent;

  /// 起手前的勾选集。区间每变一次都从它重算,缩回去的格子才回得去。
  Set<String> _dragBase = const {};

  /// 起手那一刻的排列顺序与下标。拖的途中来了新图也不换 —— 下标一挪区间就乱了。
  List<String> _dragOrder = const [];
  Map<String, int> _dragIndex = const {};

  /// 眼下这一屏的排列顺序:分段列表各段首尾相接 / 点开的那一堆;封面墙上没有
  /// (墙上一格是一整堆,不走拖选)。build 里刷新。
  List<String> _order = const [];
  Map<String, List<String>> _stackIdsByLead = const {};

  List<String> _expandDragId(String id) => _stackIdsByLead[id] ?? [id];

  // 贴边自动滚动:拖选时手指进了列表上下沿的感应带,就按贴得多近往那边滚,
  // 边滚边按手指下面那张续上区间。
  Offset? _dragPos; // 手指最近的屏幕坐标
  double _dragStartY = 0; // 起手时的屏幕纵坐标
  Ticker? _edgeTicker;
  Duration _edgeLast = Duration.zero;

  /// 感应带高度;列表太矮时按高度的四分之一收。
  static const _kEdgeBand = 56.0;

  /// 刚进感应带与贴到(越过)边缘时,每秒滚多少像素。
  static const _kEdgeMinSpeed = 120.0;
  static const _kEdgeMaxSpeed = 1500.0;

  /// 屏幕坐标 → 该点下面那张缩略图的 id。靠命中路径里的 [MetaData]
  /// (见网格 itemBuilder)反查,不自己按几何算 —— 网格是按日期分成多个
  /// sliver 的,中间还夹着日期头,几何换算既绕又容易在改版式后悄悄失准。
  String? _idAt(Offset globalPos) {
    final hit = HitTestResult();
    WidgetsBinding.instance.hitTestInView(
      hit,
      globalPos,
      View.of(context).viewId,
    );
    for (final e in hit.path) {
      final t = e.target;
      if (t is RenderMetaData) {
        final m = t.metaData;
        if (m is String) return m;
      }
    }
    return null;
  }

  void _dragSelectStart(DragStartDetails d) {
    if (_busy) return;
    // 起手坐标是按下的那一点(见 _dragSelectLayer 的 dragStartBehavior),
    // 不是越过横滑门槛之后的 —— 区间的起点得是手指落下的那张
    final id = _idAt(d.globalPosition);
    if (id == null) return;
    final index = <String, int>{
      for (var i = 0; i < _order.length; i++) _order[i]: i,
    };
    if (!index.containsKey(id)) return;
    _dragOrder = _order;
    _dragIndex = index;
    _dragAnchor = _dragCurrent = id;
    final expanded = _expandDragId(id);
    _dragAdding = !expanded.every(_picked.contains);
    _dragBase = Set.of(_picked);
    _dragPos = d.globalPosition;
    _dragStartY = d.globalPosition.dy;
    _applyDragRange();
  }

  void _dragSelectUpdate(DragUpdateDetails d) {
    if (_dragAdding == null) return;
    _dragPos = d.globalPosition;
    _trackDrag();
    final pull = _edgePull();
    if (pull == 0) {
      _edgeTicker?.stop();
    } else if (!(_edgeTicker?.isActive ?? false)) {
      _edgeLast = Duration.zero;
      (_edgeTicker ??= createTicker(_edgeTick)).start();
    }
  }

  void _dragSelectEnd() {
    _edgeTicker?.stop();
    _dragAdding = null;
    _dragAnchor = _dragCurrent = null;
    _dragBase = const {};
    _dragOrder = const [];
    _dragIndex = const {};
    _dragPos = null;
  }

  /// 手指下面换了一张就把区间终点挪过去。手指落在段头、缝里时沿用上一张。
  ///
  /// 探测点夹进网格视口:贴边滚动时手指常常已经拖出列表上下沿(压在筛选行或
  /// 底部操作栏上),照样认视口边上那一行。
  void _trackDrag() {
    final pos = _dragPos;
    final box = _bodyKey.currentContext?.findRenderObject() as RenderBox?;
    if (pos == null || box == null || !box.hasSize) return;
    final local = box.globalToLocal(pos);
    final id = _idAt(
      box.localToGlobal(
        Offset(
          local.dx.clamp(1.0, math.max(1.0, box.size.width - 1)),
          local.dy.clamp(1.0, math.max(1.0, box.size.height - 1)),
        ),
      ),
    );
    if (id == null || id == _dragCurrent || !_dragIndex.containsKey(id)) {
      return;
    }
    _dragCurrent = id;
    _applyDragRange();
  }

  void _applyDragRange() {
    final a = _dragIndex[_dragAnchor], c = _dragIndex[_dragCurrent];
    final adding = _dragAdding;
    if (a == null || c == null || adding == null) return;
    setState(() {
      _picked
        ..clear()
        ..addAll(_dragBase);
      // 挑图有上限:区间里超出的不勾
      final cap = widget.pickMax;
      for (var i = math.min(a, c); i <= math.max(a, c); i++) {
        for (final id in _expandDragId(_dragOrder[i])) {
          if (!adding) {
            _picked.remove(id);
          } else if (cap == null || _picked.length < cap) {
            _picked.add(id);
          }
        }
      }
    });
  }

  /// 往哪边滚、有多急:-1..1,0 = 不滚。越贴近列表上 / 下沿越接近 ±1,
  /// 拖出边缘就是满格。
  ///
  /// 起手就在感应带里的(比如从最后一行开始横扫),得先朝那条边再挪一截才算数 ——
  /// 不然刚按下去横着扫一行,列表就自己跑了。
  double _edgePull() {
    final pos = _dragPos;
    final box = _bodyKey.currentContext?.findRenderObject() as RenderBox?;
    if (pos == null || box == null || !box.hasSize) return 0;
    final h = box.size.height;
    final band = math.min(_kEdgeBand, h / 4);
    final y = box.globalToLocal(pos).dy;
    final startY = box.globalToLocal(Offset(pos.dx, _dragStartY)).dy;
    const arm = 16.0;
    if (y > h - band && (startY <= h - band || y - startY > arm)) {
      return ((y - (h - band)) / band).clamp(0.0, 1.0);
    }
    if (y < band && (startY >= band || startY - y > arm)) {
      return -((band - y) / band).clamp(0.0, 1.0);
    }
    return 0;
  }

  void _edgeTick(Duration elapsed) {
    final dt = (elapsed - _edgeLast).inMicroseconds / 1e6;
    _edgeLast = elapsed;
    final pull = _edgePull();
    if (pull == 0 ||
        _dragAdding == null ||
        !_selecting ||
        !_ctrl.hasClients ||
        _ctrl.positions.length != 1) {
      _edgeTicker?.stop();
      return;
    }
    // 先按这一帧的画面认手指下面那张,再滚 —— 滚过去的新布局要下一帧才有
    _trackDrag();
    final p = _ctrl.position;
    final t = pull.abs();
    // 二次方起步:刚碰到感应带时慢慢挪,越往边上压越快
    final speed = _kEdgeMinSpeed + (_kEdgeMaxSpeed - _kEdgeMinSpeed) * t * t;
    final to = (p.pixels + pull.sign * speed * dt).clamp(
      p.minScrollExtent,
      p.maxScrollExtent,
    );
    if (to == p.pixels) {
      // 已经滚到头:停下,手指再动时 _dragSelectUpdate 会重新判断
      if (dt > 0) _edgeTicker?.stop();
      return;
    }
    _ctrl.jumpTo(to);
  }

  double get _span {
    final p = _pointers.values.toList();
    return (p[0] - p[1]).distance;
  }

  Offset get _mid {
    final p = _pointers.values.toList();
    return (p[0] + p[1]) / 2;
  }

  /// 双指按住中。此时列表换 [_FrozenScrollPhysics]:不滚,但仍参与手势竞技场。
  bool get _pinching => _pointers.length >= 2;

  void _persistCols() {
    if (_cols == ref.read(uiPrefsProvider).galleryColumns) return;
    ref
        .read(uiPrefsProvider.notifier)
        .patch((p) => p.copyWith(galleryColumns: _cols));
  }

  /// 记下锚点:触发那一刻焦点落在**内容**里的相对位置。
  void _takeAnchor() {
    final box = _bodyKey.currentContext?.findRenderObject() as RenderBox?;
    _focalY = box == null || _pointers.length < 2
        ? 0
        : box.globalToLocal(_mid).dy;
    final c = _listCtrl;
    if (!_ctrlReady(c)) {
      _anchorOff = _anchorContent = 0;
      return;
    }
    final pos = c.position;
    _anchorOff = pos.pixels;
    _anchorContent = pos.maxScrollExtent + pos.viewportDimension;
  }

  /// 按锚点回正滚动位置。**必须在布局之后跑**(见下)。
  ///
  /// 列数一变内容总高就变,而 ScrollPosition 只认像素 —— 不回正的话,焦点上方
  /// 的内容长高/缩矮多少,画面就整体漂多少。这里保持**焦点在内容里的比例**不变。
  ///
  /// 内容总高取实测(`maxScrollExtent + viewportDimension`),不按列数推算:
  /// 三种视图(分段列表带段头、封面墙、单堆)的高度构成各不一样,推不准。
  ///
  /// ⚠ 放在指针事件 / 动画 tick 里算是**错的**,而且是会抖的那种错:那时拿到的
  /// 总高还是上一帧的(布局还没跟着新进度跑),按它算出的像素又会成为下一帧布局
  /// 的输入 —— 一来一回构成反馈环,整片网格每帧上下弹。放在帧后就没有环:总高与
  /// 当前进度对得上,跳完只改像素不改总高,下一次算出来就等于当前值,一帧收敛。
  void _reanchor() {
    final c = _listCtrl;
    if (_anchorContent <= 0 || !_ctrlReady(c)) {
      return;
    }
    final pos = c.position;
    final content = pos.maxScrollExtent + pos.viewportDimension;
    if (content <= 0) return;
    final want = ((_anchorOff + _focalY) * content / _anchorContent - _focalY)
        .clamp(0.0, pos.maxScrollExtent);
    if ((want - pos.pixels).abs() > 1.5) c.jumpTo(want);
  }

  bool _reanchorQueued = false;

  void _reanchorAfterLayout() {
    if (_reanchorQueued) return;
    _reanchorQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reanchorQueued = false;
      if (mounted) _reanchor();
    });
  }

  /// 起一次换档过渡。上一档还没跑完就先把它落定,再从新的一级起步 ——
  /// 一路捏下去时不会两段过渡叠在一起。
  void _startMorph(int to) {
    if (_morph.isAnimating) _endMorph();
    _takeAnchor();
    setState(() {
      _toCols = to;
      _t = 0;
    });
    Haptics.selection();
    _morph.forward(from: 0);
  }

  void _pinchDown(PointerDownEvent e) {
    _pointers[e.pointer] = e.position;
    if (_pointers.length != 2) return;
    _span0 = _span;
    _dragSelectEnd(); // 拖选可能已经起手了,清掉半截状态
    setState(() {}); // 进入捏合:冻结滚动、停拖选与长按
  }

  void _pinchMove(PointerMoveEvent e) {
    if (!_pointers.containsKey(e.pointer)) return;
    _pointers[e.pointer] = e.position;
    final s0 = _span0;
    if (_pointers.length != 2 || s0 == null || s0 < 1) return;

    final r = _span / s0;
    if (r < _kZoomIn && r > _kZoomOut) return; // 没到阈值,什么都不做
    // 重取基准:再捏同样的幅度就是下一档。到头时也要重取,否则会一直卡在
    // 阈值以外,手指一抖就反复触发。
    _span0 = _span;

    // 撑开 = 图变大 = 列变少
    final want = (r >= 1 ? _cols - 1 : _cols + 1).clamp(
      kGalleryMinColumns,
      kGalleryMaxColumns,
    );
    if (want == _cols) return; // 到头了
    _startMorph(want);
  }

  void _pinchUp(PointerEvent e) {
    final was = _pinching;
    _pointers.remove(e.pointer);
    if (!was) return;
    if (_pinching) {
      _span0 = _span; // 三指落回两指:重新取基准,免得拿旧间距算出一次误触发
      return;
    }
    _span0 = null;
    setState(() {}); // 退出捏合:放开滚动
    if (!_morph.isAnimating) _persistCols();
  }

  /// 进出堆的过场层。**结构常驻**:不在过场中时透明度 1(引擎按不透明直接画)、
  /// 缩放 1(不建变换层)、不拦点按。过场每一帧只重建这一层。
  ///
  /// 曾经是「不在过场就原样递出去、过场中才包一层」—— 包与不包换的是父节点类型,
  /// 过场一开始、一结束整个滚动视图都被拆掉重挂(每张缩略图重建一遍)。结束那一下
  /// 正好落在面板长高的动画中间,看着就是掉帧。
  Widget _openLayer(Widget child) => AnimatedBuilder(
    animation: _open,
    child: child,
    builder: (_, child) {
      final on = _open.isAnimating;
      final v = _open.value;
      final fading = v < _kFadeOut;
      final t = fading ? 1 - v / _kFadeOut : (v - _kFadeOut) / (1 - _kFadeOut);
      return IgnorePointer(
        ignoring: on && fading,
        child: Opacity(
          opacity: on
              ? (fading ? t : Curves.easeIn.transform(t)).clamp(0.0, 1.0)
              : 1,
          // 淡出的那一半不缩放:旧内容要走干净,再动一下只是噪音
          child: Transform.scale(
            scale: on && !fading
                ? .94 + .06 * Motion.emphasized.transform(t)
                : 1,
            child: child,
          ),
        ),
      );
    },
  );

  /// 网格几何的插值代理:没在两级之间就用当前列数的普通代理,不绕路。
  SliverGridDelegate _zoomDelegate(SliverGridDelegate Function(int cols) of) {
    final to = _toCols;
    if (to == null || _t <= 0) return of(_cols);
    return _ZoomGridDelegate(of, _cols, to, _t);
  }

  Widget _pinchLayer({required Widget child}) => Listener(
    // 几何取这一层:缩放锚点要按它的局部坐标算
    key: _bodyKey,
    onPointerDown: _pinchDown,
    onPointerMove: _pinchMove,
    onPointerUp: _pinchUp,
    onPointerCancel: _pinchUp,
    child: child,
  );

  /// 给网格套上拖选手势。非多选态传 null 处理器 —— 手势识别器不参与竞技场,
  /// 横滑照常落到下层(将来要加横滑手势也不会被这层截胡)。
  ///
  /// 捏合期间同样传 null:Listener 不进竞技场,双指横向张开在多选态下会被
  /// 拖选当成一次划选,一捏就勾中一排。
  Widget _dragSelectLayer({required Widget child}) {
    final on = _selecting && !_pinching;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      dragStartBehavior: DragStartBehavior.down,
      onHorizontalDragStart: on ? _dragSelectStart : null,
      onHorizontalDragUpdate: on ? _dragSelectUpdate : null,
      onHorizontalDragEnd: on ? (_) => _dragSelectEnd() : null,
      onHorizontalDragCancel: on ? _dragSelectEnd : null,
      child: child,
    );
  }

  void _toggleAll(List<ResultImage> results) {
    setState(() {
      if (_picked.length == results.length) {
        _picked.clear();
      } else {
        _picked
          ..clear()
          ..addAll([for (final r in results) r.id]);
      }
    });
  }

  /// 单行多选底栏的图标+文字槽位。
  Widget _selectionSlot({
    Key? key,
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
    bool danger = false,
  }) {
    final scheme = context.scheme;
    final enabled = onTap != null;
    final fg = danger ? scheme.error : scheme.onSurface;
    return Expanded(
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: key,
          borderRadius: BorderRadius.circular(20),
          onTap: onTap,
          child: SizedBox(
            height: 50,
            child: Opacity(
              opacity: enabled ? 1 : .38,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 21, color: fg),
                  const SizedBox(height: 2),
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.texts.labelSmall!.copyWith(
                      color: fg,
                      fontWeight: FontWeight.w600,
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

  /// 批量保存 / 准备分享 / 打包 ZIP 执行中的内联进度条(复用同一浮动胶囊高度)。
  Widget _busyActionBar() {
    final l = context.l10n;
    return SizedBox(
      height: 50,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2.2),
          ),
          const SizedBox(width: 10),
          Flexible(
            child: _saving
                ? _progressLabel((done) => l.savingProgress(done, _saveTotal))
                : _sharing
                ? _progressLabel(
                    (done) => l.preparingProgress(done, _saveTotal),
                  )
                : Text(
                    l.zipping,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.texts.bodyMedium!.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  /// 图片多选「更多」向上弹出菜单:收拢分享、自定义相册与打包 ZIP。
  Future<void> _showPhotoMoreMenu(Rect from) async {
    final l = context.l10n;
    final nav = Navigator.of(context);
    final box = nav.overlay?.context.findRenderObject() as RenderBox?;
    final at = box == null ? from : box.globalToLocal(from.topLeft) & from.size;
    final picked = await nav.push(
      _AlbumMenuRoute(
        from: at,
        actions: [
          (icon: Icons.ios_share, label: l.share, value: 'share'),
          (
            icon: Icons.photo_album_outlined,
            label: l.customAlbum,
            value: 'album',
          ),
          (icon: Icons.folder_zip_outlined, label: l.packZip, value: 'zip'),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == 'share') {
      await _sharePicked();
    } else if (picked == 'album') {
      await _downloadToAlbum();
    } else if (picked == 'zip') {
      await _zipPicked();
    }
  }

  /// 图片多选单行四键底栏:保存 / 移动 / 删除 / 更多。
  Widget _photoActions(bool canAct) {
    if (_saving || _sharing || _zipping) return _busyActionBar();
    final l = context.l10n;
    return Row(
      children: [
        _selectionSlot(
          key: const ValueKey('selection-save-btn'),
          icon: Icons.download_outlined,
          label: l.save,
          onTap: canAct ? () => _downloadPicked() : null,
        ),
        _selectionSlot(
          key: const ValueKey('selection-move-btn'),
          icon: Icons.drive_file_move_outlined,
          label: l.move,
          onTap: canAct && !_organizing ? _movePicked : null,
        ),
        _selectionSlot(
          key: const ValueKey('selection-delete-btn'),
          icon: Icons.delete_outline,
          label: l.delete,
          danger: true,
          onTap: canAct ? _deletePicked : null,
        ),
        Expanded(
          child: Builder(
            builder: (btnCtx) => Material(
              color: Colors.transparent,
              child: InkWell(
                key: const ValueKey('selection-more-btn'),
                borderRadius: BorderRadius.circular(20),
                onTap: canAct
                    ? () {
                        final box = btnCtx.findRenderObject() as RenderBox?;
                        if (box == null || !box.hasSize) return;
                        unawaited(
                          _showPhotoMoreMenu(
                            box.localToGlobal(Offset.zero) & box.size,
                          ),
                        );
                      }
                    : null,
                child: SizedBox(
                  height: 50,
                  child: Opacity(
                    opacity: canAct ? 1 : .38,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.more_horiz,
                          size: 21,
                          color: context.scheme.onSurface,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          l.more,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.texts.labelSmall!.copyWith(
                            color: context.scheme.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 相册首页多选单行四键底栏:保存 / 分组 / 打包 ZIP / 删除。
  Widget _albumActions(bool canAct) {
    if (_saving || _zipping) return _busyActionBar();
    final l = context.l10n;
    return Row(
      children: [
        _selectionSlot(
          icon: Icons.download_outlined,
          label: l.save,
          onTap: canAct ? _saveAlbums : null,
        ),
        _selectionSlot(
          icon: Icons.drive_file_move_outline,
          label: l.albumGroup,
          onTap: canAct
              ? () => _moveAlbumsToGroup(Set.of(_pickedAlbums))
              : null,
        ),
        _selectionSlot(
          icon: Icons.folder_zip_outlined,
          label: l.packZip,
          onTap: canAct ? _zipAlbums : null,
        ),
        _selectionSlot(
          icon: Icons.delete_outline,
          label: l.delete,
          danger: true,
          onTap: canAct ? _deleteAlbums : null,
        ),
      ],
    );
  }

  /// 回收站多选单行底栏:恢复 / 彻底删除。
  Widget _trashActions(bool canAct) {
    final l = context.l10n;
    return Row(
      children: [
        _selectionSlot(
          icon: Icons.restore,
          label: l.restore,
          onTap: canAct ? _restorePicked : null,
        ),
        _selectionSlot(
          icon: Icons.delete_forever_outlined,
          label: l.deleteForever,
          danger: true,
          onTap: canAct ? _purgePicked : null,
        ),
      ],
    );
  }

  void _toggleAllAlbums(List<String> visibleIds) {
    setState(() {
      if (_pickedAlbums.length == visibleIds.length && visibleIds.isNotEmpty) {
        _pickedAlbums.clear();
      } else {
        _pickedAlbums
          ..clear()
          ..addAll(visibleIds);
      }
    });
  }

  /// 批量保存:按生成时间从旧到新，逐张处理并等待写入后再存下一张;逐张计数,
  /// 中途关闭弹层即中止(已存的保留)。
  /// [album] 非空 = 存进该手机相册(按需创建 `Pictures/<album>/`)。
  /// [only] 非空 = 只存这些(长按菜单的单张保存借道同一条管线,
  /// 权限申请、保存设置、失败计数一条都不用重写)。
  Future<void> _downloadPicked({String? album, Set<String>? only}) async {
    final want = only ?? _picked;
    final items = oldestFirstForSave([
      for (final r in ref.read(galleryProvider).results)
        if (want.contains(r.id)) r,
    ]);
    final done = await _saveToPhone([(album: album, items: items)]);
    if (done == null || !mounted) return;
    final l = context.l10n;
    final where = album == null ? l.photosAlbum : l.quotedName(album);
    hintSnack(
      context,
      done.failed == 0
          ? l.savedNTo(done.saved, where)
          : l.savedNToFailed(done.saved, where, done.failed),
      icon: done.failed == 0 ? Icons.check_circle_outline : Icons.error_outline,
    );
  }

  /// 逐张存进手机:权限、保存设置、进度与失败计数都在这一处,图片多选和
  /// 相册多选共用。[jobs] 每项一个落点(album 为 null = 默认位置),张序由
  /// 调用方排好。返回 null = 没存(没权限 / 弹层已关)。
  Future<({int saved, int failed})?> _saveToPhone(
    List<({String? album, List<ResultImage> items})> jobs,
  ) async {
    final total = jobs.fold(0, (n, j) => n + j.items.length);
    if (total == 0 || _busy) return null;
    setState(() {
      _saving = true;
      _saveTotal = total;
    });
    _saveDone.value = 0;
    try {
      // 写自建相册**以外**的相册要额外权限位,按目标申请
      final toAlbum = jobs.any((j) => j.album != null);
      final ok =
          await Gal.hasAccess(toAlbum: toAlbum) ||
          await Gal.requestAccess(toAlbum: toAlbum);
      if (!mounted) return null;
      if (!ok) {
        hintSnack(
          context,
          context.l10n.noPhotoPermission,
          icon: Icons.error_outline,
        );
        return null;
      }
      final settings = await ref.read(saveSettingsProvider.future);
      if (!mounted) return null;
      final store = ref.read(appStoresProvider).gallery;
      final gallery = ref.read(galleryProvider.notifier);
      var saved = 0, failed = 0;
      // 已保存角标攒一批再打:逐张打要逐张整表复制、整页重建
      final marks = <String>[];
      void flushMarks() {
        if (marks.isEmpty) return;
        gallery.markSaved([...marks]);
        marks.clear();
      }

      for (final job in jobs) {
        var savedHere = 0;
        for (final r in job.items) {
          if (!mounted) {
            flushMarks();
            return null; // 弹层已关:中止剩余
          }
          try {
            final bytes = r.bytes ?? await store.readImage(r.id);
            if (bytes == null) {
              failed++;
            } else {
              final out = await processForSave(bytes, settings);
              await saveProcessedImageToPhone(
                out,
                image: r,
                format: settings.format,
                album: job.album,
              );
              marks.add(r.id);
              if (marks.length >= 20) flushMarks();
              saved++;
              savedHere++;
            }
          } catch (_) {
            failed++;
          }
          if (mounted) _saveDone.value = saved + failed;
        }
        flushMarks();
        // 存成过才记进"最近用过"(全失败的名字记下来只会碍事)
        final album = job.album;
        if (album != null && savedHere > 0) {
          try {
            await ref
                .read(saveSettingsProvider.notifier)
                .patch((s) => s.withAlbumUsed(album));
          } catch (_) {}
        }
      }
      if (!mounted) return null;
      return (saved: saved, failed: failed);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// 相册多选「保存」:每本存成手机里同名的相册(与「自定义相册」同一条
  /// 管线,`Pictures/<名字>/`),本内按生成时间从旧到新。
  Future<void> _saveAlbums() async {
    final data = ref.read(albumsProvider);
    final results = ref.read(galleryProvider).results;
    final jobs = [
      for (final a in data.albums)
        if (_pickedAlbums.contains(a.id))
          (
            album: sanitizeAlbumName(a.name),
            items: oldestFirstForSave([
              for (final r in results)
                if (!r.staged && data.contains(a.id, r.id)) r,
            ]),
          ),
    ];
    final albums = jobs.where((j) => j.items.isNotEmpty).length;
    if (albums == 0) {
      hintSnack(context, context.l10n.albumsNoImages, icon: Icons.info_outline);
      return;
    }
    final done = await _saveToPhone(jobs);
    if (done == null || !mounted) return;
    _exitSelect();
    hintSnack(
      context,
      done.failed == 0
          ? context.l10n.savedAlbumsN(albums, done.saved)
          : context.l10n.savedNFailed(done.saved, done.failed),
      icon: done.failed == 0 ? Icons.check_circle_outline : Icons.error_outline,
    );
  }

  /// 保存到自定义相册:先问名字,再走同一条保存管线。
  Future<void> _downloadToAlbum() async {
    final settings = await ref.read(saveSettingsProvider.future);
    if (!mounted) return;
    final name = await showAlbumNameSheet(
      context,
      recent: settings.recentAlbums,
      count: _picked.length,
    );
    if (name == null || !mounted) return;
    await _downloadPicked(album: name);
  }

  /// 相册多选「打包 ZIP」:几本相册的图合成一个包,同一张在多本里只算一次。
  /// 只选了一本时包名默认用相册名。
  Future<void> _zipAlbums() async {
    final data = ref.read(albumsProvider);
    final images = {
      for (final r in ref.read(galleryProvider).results)
        if (!r.staged && _pickedAlbums.any((id) => data.contains(id, r.id)))
          r.id,
    };
    if (images.isEmpty) {
      hintSnack(context, context.l10n.albumsNoImages, icon: Icons.info_outline);
      return;
    }
    await _zipPicked(
      only: images,
      defaultName: _pickedAlbums.length == 1
          ? sanitizeAlbumName(data.name(_pickedAlbums.single))
          : null,
    );
  }

  /// 相册多选「删除」:只删相册本身,图片仍在全部相册(同长按里的删除)。
  Future<void> _deleteAlbums() async {
    final ids = _pickedAlbums.toList();
    if (ids.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.deleteNAlbumsQ(ids.length)),
        content: Text(context.l10n.deleteAlbumBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.deleteAlbum),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final notifier = ref.read(albumsProvider.notifier);
    try {
      for (final id in ids) {
        await notifier.delete(id);
      }
    } catch (e) {
      if (mounted) albumError(context, e);
      return;
    }
    if (!mounted) return;
    _exitSelect();
    hintSnack(
      context,
      context.l10n.deletedNAlbums(ids.length),
      icon: Icons.delete_outline,
    );
  }

  /// 打包 ZIP:弹层里定包名、按需设密码,就地打包(进度条也在那张弹层里),
  /// 打完交给系统保存对话框让用户挑落点([saveFileAs],包再大也不整份进内存)。
  ///
  /// **不进相册** —— zip 不是图片,Gal 收不了;而且「一次拿走几十张」这件事
  /// 本来就更像存进文件管理器 / 网盘,而不是散进相机胶卷里。
  Future<void> _zipPicked({Set<String>? only, String? defaultName}) async {
    if (_busy) return;
    final want = only ?? _picked;
    final items = [
      for (final r in ref.read(galleryProvider).results)
        if (want.contains(r.id)) r,
    ];
    if (items.isEmpty) return;
    setState(() => _zipping = true);
    try {
      final settings = await ref.read(saveSettingsProvider.future);
      if (!mounted) return;
      final now = DateTime.now();
      String two(int n) => n.toString().padLeft(2, '0');
      final packed = await showZipPackSheet(
        context,
        items: items,
        store: ref.read(appStoresProvider).gallery,
        settings: settings,
        defaultName:
            defaultName ??
            'plana-${now.year}${two(now.month)}${two(now.day)}'
                '-${two(now.hour)}${two(now.minute)}',
      );
      if (packed == null || !mounted) return; // 取消:不报也不留
      final zip = packed.file;
      if (zip == null) {
        hintSnack(context, context.l10n.packFailed, icon: Icons.error_outline);
        return;
      }
      // 只交路径,由原生侧边读边写(见 saveFileAs)—— 包再大也不整份进内存。
      // 存完、取消、失败,缓存里这份都没用了。
      final String? path;
      try {
        path = await saveFileAs(
          zip,
          fileName: packed.fileName,
          mime: 'application/zip',
        );
      } finally {
        try {
          await zip.delete();
        } catch (_) {}
      }
      if (path == null || !mounted) return; // 取消:不报也不留
      hintSnack(
        context,
        packed.failed == 0
            ? context.l10n.packedN(packed.packed)
            : context.l10n.packedNFailed(packed.packed, packed.failed),
        icon: packed.failed == 0
            ? Icons.check_circle_outline
            : Icons.error_outline,
      );
    } on PlatformException catch (e) {
      // 原生侧写盘失败(盘满等):message 是原因,整串 PlatformException(...) 没法看
      if (mounted) {
        hintSnack(
          context,
          context.l10n.saveFailedWith(e.message ?? e.code),
          icon: Icons.error_outline,
        );
      }
    } catch (e) {
      if (mounted) {
        hintSnack(
          context,
          context.l10n.saveFailedWith(friendlyError(e)),
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) setState(() => _zipping = false);
    }
  }

  /// 长按缩略图:压暗背景,把按住的那张从原位放大浮起,菜单紧贴在它下面。
  ///
  /// 之前是 showMenu 锚在手指坐标上 —— 图本身一点变化都没有,菜单跟哪张图
  /// 有关全靠猜。指向感只能由**图自己动**来给,锚点给不了。
  Future<void> _thumbMenu(String id, Rect from) async {
    if (_openingMenu) return;
    _openingMenu = true;
    try {
      final inTrash = _inTrash;
      final r = inTrash
          ? ref
                .read(galleryProvider)
                .trash
                .where((t) => t.image.id == id)
                .firstOrNull
                ?.image
          : _resultOf(id);
      if (r == null) return;
      Haptics.medium();
      // 先把原图读出来**并解码**,再开抬起层。只读不解码不够:Image.memory
      // 拿到字节还要一两帧才落笔,那一两帧照样露出底下垫着的缩略图 ——
      // 看着就是「先糊一下再变清」。
      final warm = await _warmFull(r).timeout(
        const Duration(milliseconds: 300),
        onTimeout: () => null, // 读得慢就先抬起来,手势不能被读盘卡住
      );
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) return;
      final nav = Navigator.of(context);
      // 缩略图报的是屏幕坐标,路由画在 overlay 里 —— 有嵌套导航时两者不重合
      final box = nav.overlay?.context.findRenderObject() as RenderBox?;
      final at = box == null
          ? from
          : box.globalToLocal(from.topLeft) & from.size;
      final albums = ref.read(albumsProvider);
      final isCover = albums.cover(_activeAlbumId)?.sourceImageId == id;
      final picked = await nav.push(
        inTrash
            ? _ThumbMenuRoute(
                from: at,
                result: r,
                warm: warm,
                actions: const [
                  (icon: Icons.restore, label: '恢复', value: 'restore'),
                ],
                danger: (
                  icon: Icons.delete_forever_outlined,
                  label: '彻底删除',
                  value: 'purge',
                ),
              )
            : _ThumbMenuRoute(
                from: at,
                result: r,
                warm: warm,
                actions: [
                  ..._ThumbMenuRoute.imageActions,
                  if (r.staged)
                    (
                      icon: Icons.check_circle_outline,
                      label: '存入',
                      value: 'keep',
                    ),
                  albums.isFavorite(id)
                      ? (icon: Icons.favorite, label: '取消收藏', value: 'favorite')
                      : (
                          icon: Icons.favorite_border,
                          label: '收藏',
                          value: 'favorite',
                        ),
                  // 收藏的封面是固定图标;暂存收件箱不设封面
                  if (!_inStaged && albumCoverIcon(_activeAlbumId) == null)
                    isCover
                        ? (
                            icon: Icons.hide_image_outlined,
                            label: '取消封面',
                            value: 'uncover',
                          )
                        : (
                            icon: Icons.wallpaper_outlined,
                            label: '设为封面',
                            value: 'cover',
                          ),
                ],
              ),
      );
      if (picked == null || !mounted) return;
      switch (picked) {
        case 'import':
          await _importOne(id);
        case 'save':
          await _downloadPicked(only: {id});
        case 'share':
          await _sharePicked(only: {id});
        case 'keep':
          await keepStagedImage(context, ref, r);
        case 'favorite':
          await toggleFavorite(context, id);
        case 'cover':
          await _setCover(id);
        case 'uncover':
          await _setCover(null);
        case 'delete':
          _deleteOne(id);
        case 'restore':
          ref.read(galleryProvider.notifier).restoreTrash([id]);
          hintSnack(context, context.l10n.restored, icon: Icons.restore);
        case 'purge':
          if (!await _confirmPurge(
                context.l10n.deleteForeverQ,
                context.l10n.deleteForever,
              ) ||
              !mounted) {
            return;
          }
          ref.read(galleryProvider.notifier).purgeTrash([id]);
          hintSnack(
            context,
            context.l10n.deletedForever,
            icon: Icons.delete_forever_outlined,
          );
      }
    } finally {
      _openingMenu = false;
    }
  }

  /// 设 / 取消当前这本(含全部相册)的封面;取消后回到用最新一张。
  Future<void> _setCover(String? imageId) async {
    final album = _activeAlbumId;
    final name = ref.read(albumsProvider).name(album);
    try {
      await ref.read(albumsProvider.notifier).setCover(album, imageId);
      if (mounted) {
        hintSnack(
          context,
          imageId == null
              ? context.l10n.coverRemoved(name)
              : context.l10n.coverSet(name),
        );
      }
    } catch (e) {
      if (mounted) albumError(context, e);
    }
  }

  /// 读原图并按屏幕像素宽上限预解码,与长按抬起预览共用同一 ResizeImage 缓存键。
  Future<Uint8List?> _warmFull(ResultImage r) async {
    try {
      final bytes =
          r.bytes ?? await ref.read(appStoresProvider).gallery.readImage(r.id);
      if (bytes == null || !mounted) return null;
      await precacheImage(
        ResizeImage.resizeIfNeeded(
          _liftDecodeWidth(context),
          null,
          MemoryImage(bytes),
        ),
        context,
      );
      return bytes;
    } catch (_) {
      return null;
    }
  }

  ResultImage? _resultOf(String id) =>
      ref.read(galleryProvider).results.where((e) => e.id == id).firstOrNull;

  /// 导入:这张送进导入面板(解析内嵌元数据 / 用作参考),与画布侧栏同一个面板。
  /// 留在当前相册页上推入面板:点返回回到原相册页,实际完成导入/用作并切去创作页时再关闭相册页。
  Future<void> _importOne(String id) async {
    final r = ref
        .read(galleryProvider)
        .results
        .where((e) => e.id == id)
        .firstOrNull;
    if (r == null) return;
    final bytes =
        r.bytes ?? await ref.read(appStoresProvider).gallery.readImage(id);
    if (!mounted) return;
    if (bytes == null) {
      hintSnack(
        context,
        context.l10n.imageNotReady,
        icon: Icons.hourglass_empty,
      );
      return;
    }
    if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) return;
    final imported = await Navigator.of(context).push<bool>(
      sharedAxisRoute<bool>(
        ImportImagePanel(
          bytes: bytes,
          fileName: 'plana_${r.seed}.png',
          displayName: 'plana_${r.seed}',
        ),
      ),
    );
    if (imported == true &&
        mounted &&
        (ModalRoute.of(context)?.isCurrent ?? false)) {
      Navigator.of(context).pop();
    }
  }

  /// 分享:按保存设置处理后落进缓存,交给系统分享面板(管线见
  /// [prepareShareFiles],胶片条的上滑分享也走那条)。
  /// [only] 指定就只分享这几张(长按菜单那条单张的路),否则分享多选选中的。
  Future<void> _sharePicked({Set<String>? only}) async {
    if (_busy) return;
    final want = only ?? _picked;
    final items = [
      for (final r in ref.read(galleryProvider).results)
        if (want.contains(r.id)) r,
    ];
    if (items.isEmpty) return;
    setState(() {
      _sharing = true;
      _saveTotal = items.length;
    });
    _saveDone.value = 0;
    try {
      final settings = await ref.read(saveSettingsProvider.future);
      if (!mounted) return;
      final prep = await prepareShareFiles(
        items,
        store: ref.read(appStoresProvider).gallery,
        settings: settings,
        onEach: (done) {
          if (!mounted) return false; // 弹层已关:中止剩余
          _saveDone.value = done;
          return true;
        },
      );
      if (!mounted) return;
      if (prep.files.isEmpty) {
        hintSnack(
          context,
          context.l10n.nothingToShare,
          icon: Icons.error_outline,
        );
        return;
      }
      await SharePlus.instance.share(ShareParams(files: prep.files));
      if (prep.failed > 0 && mounted) {
        hintSnack(
          context,
          context.l10n.unreadableSkipped(prep.failed),
          icon: Icons.error_outline,
        );
      }
    } catch (e) {
      if (mounted) {
        hintSnack(
          context,
          context.l10n.saveFailedWith(friendlyError(e)),
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  /// 单张删除(长按菜单里那项)。**不再二次确认** —— 长按抬起、看清是哪张、
  /// 再点删除,本身已是三步;弹窗只是给这条路再加一次点击。
  /// 批量删除那条仍然确认:一次十几张,误触代价不在一个量级。
  void _deleteOne(String id) {
    final wasSelected = ref.read(galleryProvider).selectedId == id;
    ref.read(galleryProvider.notifier).deleteResults([id]);
    if (ref.read(galleryProvider).results.isEmpty) {
      Navigator.of(context).pop(); // 删空了,弹层没得看
    }
    _trashedSnack([id], reselect: wasSelected ? id : null);
  }

  /// 移进回收站后的提示,带撤销;[reselect] 撤销后重新选中这张。
  /// 提示条挂在根 overlay 上,弹层关了它还在:撤销不能再经弹层的 ref。
  void _trashedSnack(List<String> ids, {String? reselect}) {
    final gallery = ref.read(galleryProvider.notifier);
    hintSnack(
      context,
      ids.length == 1
          ? context.l10n.movedToTrash
          : context.l10n.movedNToTrash(ids.length),
      icon: Icons.delete_outline,
      actionLabel: context.l10n.undo,
      onAction: () {
        if (gallery.restoreTrash(ids) > 0 && reselect != null) {
          gallery.select(reselect);
        }
      },
    );
  }

  void _restorePicked() {
    final n = ref.read(galleryProvider.notifier).restoreTrash(_picked);
    _exitSelect();
    hintSnack(context, context.l10n.restoredN(n), icon: Icons.restore);
  }

  Future<void> _purgePicked() async {
    final ids = _picked.toList();
    if (ids.isEmpty) return;
    if (!await _confirmPurge(
          context.l10n.deleteNForeverQ(ids.length),
          context.l10n.deleteForever,
        ) ||
        !mounted) {
      return;
    }
    ref.read(galleryProvider.notifier).purgeTrash(ids);
    _exitSelect();
    hintSnack(
      context,
      context.l10n.deletedForeverN(ids.length),
      icon: Icons.delete_forever_outlined,
    );
  }

  /// 彻底删除前确认(单张、多选、清空回收站共用)。
  Future<bool> _confirmPurge(String title, String confirm) async {
    final scheme = context.scheme;
    final yes = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: Text(title),
        content: Text(context.l10n.cantUndo),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(false),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
            ),
            onPressed: () => Navigator.of(dctx).pop(true),
            child: Text(confirm),
          ),
        ],
      ),
    );
    return yes == true;
  }

  Future<void> _deletePicked() async {
    final ids = _picked.toList();
    if (ids.isEmpty) return;
    final scheme = context.scheme;
    final yes = await showDialog<bool>(
      context: context,
      builder: (dctx) => AlertDialog(
        title: Text(context.l10n.deleteNImagesQ(ids.length)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dctx).pop(false),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: scheme.error,
              foregroundColor: scheme.onError,
            ),
            onPressed: () => Navigator.of(dctx).pop(true),
            child: Text(context.l10n.delete),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    ref.read(galleryProvider.notifier).deleteResults(ids);
    _exitSelect();
    if (ref.read(galleryProvider).results.isEmpty) {
      Navigator.of(context).pop(); // 删空了,弹层没得看
    }
    _trashedSnack(ids);
  }

  /// 多选「移动」:选一个相册就移过去,事后给撤销。在相册里是移出本相册、
  /// 放进目标(目标选全部相册即只移出);在全部相册里是放进目标,别的归属不动。
  Future<void> _movePicked() async {
    if (_busy || _picked.isEmpty) return;
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() => _organizing = true);
    try {
      final source = _albumHome || _inStaged || _inSaved ? null : _activeAlbumId;
      final pick = await showAlbumMovePicker(
        context,
        sourceAlbum: source,
        includeAll: _inStaged ? true : null,
      );
      if (!mounted || pick == null) return;
      if (_inStaged && pick.id == null) {
        final ids = Set.of(_picked);
        final gallery = ref.read(galleryProvider.notifier);
        gallery.markKept(ids);
        _exitSelect();
        hintSnack(
          context,
          context.l10n.keptToNamed(allPhotosName),
          icon: Icons.check_circle_outline,
          actionLabel: context.l10n.undo,
          onAction: () {
            final albums = container.read(albumsProvider);
            final revert = [
              for (final id in ids)
                if (albums.ofImage(id).isEmpty) id,
            ];
            if (revert.isNotEmpty) gallery.setStaged(revert, true);
          },
        );
        return;
      }
      final stagedIds = _inStaged ? Set.of(_picked) : const <String>{};
      final change = await ref.read(albumsProvider.notifier).organize(
        Set.of(_picked),
        {?pick.id},
        sources: source == null ? null : {source},
      );
      if (!mounted) return;
      _exitSelect();
      final name = ref.read(albumsProvider).name(pick.id);
      // 提示条挂在根 overlay 上,弹层关了它还在:撤销不能再经弹层的 ref
      final albums = ref.read(albumsProvider.notifier);
      final gallery = ref.read(galleryProvider.notifier);
      hintSnack(
        context,
        change.count == 0
            ? context.l10n.alreadyInAlbum(name)
            : context.l10n.movedNTo(change.count, name),
        icon: Icons.drive_file_move_outline,
        actionLabel: change.count == 0 ? null : context.l10n.undo,
        onAction: change.count == 0
            ? null
            : () => unawaited(() async {
                try {
                  await albums.undo(change);
                  if (stagedIds.isNotEmpty) {
                    final cur = container.read(albumsProvider);
                    final revert = [
                      for (final id in stagedIds)
                        if (cur.ofImage(id).isEmpty) id,
                    ];
                    if (revert.isNotEmpty) gallery.setStaged(revert, true);
                  }
                } catch (_) {}
              }()),
      );
    } catch (e) {
      if (mounted) albumError(context, e);
    } finally {
      if (mounted) setState(() => _organizing = false);
    }
  }

  /// 筛选 / 分组 / 叠栈开关条:氛围头模式内嵌为首张 sliver,其余态固定在顶栏下方。
  Widget _filterChipsRow(
    ColorScheme scheme, {
    required List<ResultImage> results,
    required GallerySearchState search,
    required bool grouping,
    required bool foldStacks,
    required DateTime now,
  }) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
    child: SizedBox(
      width: double.infinity,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            _chip(
              scheme,
              label: _groupBy.label,
              active: _groupBy != GalleryGroupBy.day,
              onTap: _pickGroupBy,
            ),
            const SizedBox(width: 8),
            _chip(
              scheme,
              label: _modelFilter == null
                  ? context.l10n.model
                  : (_modelFilter!.isEmpty
                        ? context.l10n.unknown
                        : modelName(_modelFilter!)),
              active: _modelFilter != null,
              onTap: () => _pickModelFilter(results, search.byId),
            ),
            const SizedBox(width: 8),
            _chip(
              scheme,
              key: const ValueKey('gallery-date-filter'),
              label: _dateFilter.label(now),
              active: _dateFilter.active,
              onTap: _pickTimeFilter,
            ),
            if (_groupBy == GalleryGroupBy.day && !_picking) ...[
              const SizedBox(width: 8),
              _toggleChip(
                scheme,
                key: const ValueKey('gallery-stack-toggle'),
                icon: Icons.layers_outlined,
                label: foldStacks
                    ? context.l10n.foldStacks
                    : context.l10n.expandStacks,
                active: foldStacks,
                onTap: () {
                  final nextFold = !foldStacks;
                  if (_selecting && nextFold) {
                    // 切到叠栈态时清空散选，防止部分选中的栈出现视觉未勾却在 _picked 中的隐形勾选
                    setState(() => _picked.clear());
                  }
                  ref
                      .read(uiPrefsProvider.notifier)
                      .patch((p) => p.copyWith(galleryFoldStacks: nextFold));
                },
              ),
            ],
            if (search.building || grouping) ...[
              const SizedBox(width: 12),
              const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 1.8),
              ),
              const SizedBox(width: 6),
              Text(
                search.building
                    ? context.l10n.indexingProgress(search.done, search.total)
                    : context.l10n.grouping,
                style: context.texts.bodySmall!.copyWith(color: scheme.outline),
              ),
            ],
          ],
        ),
      ),
    ),
  );

  /// 氛围沉浸头模式下的顶栏行(由 [_AtmosphereSliverDelegate] 传入收起进度 [t])。
  Widget _atmosphereTopBarRow(
    ColorScheme scheme, {
    required double t,
    required String title,
    required String subtitle,
    required List<ResultImage> filtered,
  }) {
    final pillBg = Color.lerp(
      Colors.black.withValues(alpha: .38),
      Colors.transparent,
      t,
    )!;
    final backFg = Color.lerp(Colors.white, scheme.onSurface, t)!;
    final iconFg = Color.lerp(Colors.white, scheme.onSurfaceVariant, t)!;
    final selectFg = Color.lerp(Colors.white, scheme.primary, t)!;
    if (_selecting && !_picking) {
      final allPicked =
          _picked.length == filtered.length && filtered.isNotEmpty;
      final badgeBg = Color.lerp(
        Colors.black.withValues(alpha: .42),
        Colors.transparent,
        t,
      )!;
      return SafeArea(
        bottom: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(t > .5 ? 20 : 12, 6, 8, 6),
          child: SizedBox(
            height: 40,
            child: Row(
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: (1 - t) * 12,
                        vertical: (1 - t) * 6,
                      ),
                      decoration: BoxDecoration(
                        color: badgeBg,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        context.l10n.selectedNImages(_picked.length),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.titleMedium!.copyWith(
                          fontWeight: FontWeight.w700,
                          color: backFg,
                        ),
                      ),
                    ),
                  ),
                ),
                _topButton(scheme, hasList: filtered.isNotEmpty),
                TextButton(
                  style: _headerBtn.merge(
                    TextButton.styleFrom(
                      backgroundColor: pillBg,
                      foregroundColor: selectFg,
                      shape: const StadiumBorder(),
                    ),
                  ),
                  onPressed: _busy ? null : () => _toggleAll(filtered),
                  child: Text(
                    allPicked
                        ? context.l10n.selectNone
                        : context.l10n.selectAll,
                  ),
                ),
                const SizedBox(width: 4),
                TextButton(
                  style: _headerBtn.merge(
                    TextButton.styleFrom(
                      backgroundColor: pillBg,
                      foregroundColor: selectFg,
                      shape: const StadiumBorder(),
                    ),
                  ),
                  onPressed: _busy ? null : _exitSelect,
                  child: Text(context.l10n.done),
                ),
              ],
            ),
          ),
        ),
      );
    }
    final iconStyle = IconButton.styleFrom(
      fixedSize: const Size(38, 38),
      minimumSize: const Size(38, 38),
      padding: EdgeInsets.zero,
      backgroundColor: pillBg,
      foregroundColor: iconFg,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
    final compactTitleOpacity = ((t - 0.5) * 2).clamp(0.0, 1.0);
    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
        child: SizedBox(
          height: 40,
          child: Row(
            children: [
              IconButton(
                onPressed: () => _setAlbumHome(true),
                style: IconButton.styleFrom(
                  fixedSize: const Size(40, 40),
                  minimumSize: const Size(40, 40),
                  padding: EdgeInsets.zero,
                  backgroundColor: pillBg,
                  foregroundColor: backFg,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                tooltip: context.l10n.backToAlbums,
                icon: const Icon(Icons.arrow_back, size: 22),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: compactTitleOpacity <= 0.01
                    ? const SizedBox.shrink()
                    : Opacity(
                        opacity: compactTitleOpacity,
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: context.texts.titleMedium!.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              subtitle,
                              style: context.texts.bodySmall!.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
              ),
              _topButton(scheme, hasList: filtered.isNotEmpty),
              if (!_picking &&
                  (filtered.length > 1 ||
                      (_inStaged && filtered.isNotEmpty))) ...[
                IconButton(
                  style: iconStyle,
                  onPressed: () => showGalleryCullPage(
                    context,
                    imageIds: [for (final r in filtered) r.id],
                    title: title,
                    targetAlbumId:
                        _inStaged || _inSaved || _activeAlbumId == favoritesId
                        ? null
                        : _activeAlbumId,
                  ),
                  tooltip: context.l10n.quickCull,
                  icon: Icon(Icons.swipe_outlined, size: 20, color: iconFg),
                ),
                const SizedBox(width: 4),
              ],
              IconButton(
                style: iconStyle,
                onPressed: _toggleSearch,
                tooltip: context.l10n.searchPromptTags,
                icon: Icon(Icons.search, size: 20, color: iconFg),
              ),
              if (!_picking) ...[
                const SizedBox(width: 4),
                TextButton(
                  style: _headerBtn.merge(
                    TextButton.styleFrom(
                      backgroundColor: pillBg,
                      foregroundColor: selectFg,
                      shape: const StadiumBorder(),
                    ),
                  ),
                  onPressed: () => _enterSelect(),
                  child: Text(context.l10n.multiSelect),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(galleryProvider);
    final albumData = ref.watch(albumsProvider);
    final saveAlbum = ref.watch(gallerySaveTargetProvider).albumId;
    if (_activeAlbumId != trashId &&
        _activeAlbumId != stagingId &&
        _activeAlbumId != savedId &&
        !albumData.exists(_activeAlbumId)) {
      _activeAlbumId = null;
      _albumHome = true;
    }
    final inTrash = _inTrash;
    final inStaged = _inStaged;
    final inSaved = _inSaved;
    final results = state.results;
    final search = ref.watch(gallerySearchProvider);
    final now = DateTime.now();

    // 归属表只拉当前这个维度的 —— 另一个维度的 provider 不 watch 就不开算。
    // 还在算(冷启第一次点开)时先当空表:全落「未归类」,算完自然刷成正确的堆,
    // 不拿一个转圈把整页挡住。
    final tags = switch (_albumHome ? GalleryGroupBy.day : _groupBy) {
      GalleryGroupBy.character => ref.watch(galleryCharTagsProvider),
      GalleryGroupBy.style => ref.watch(galleryStyleTagsProvider),
      GalleryGroupBy.day => const AsyncValue<Map<String, List<GroupTag>>>.data(
        {},
      ),
    };
    // 只有从没算出过结果时才提示。增量重算(每出一张新图)也会 isLoading 一帧,
    // 那一下闪字纯属噪音 —— 旧结果还在,画面根本没变。
    final grouping = tags.isLoading && !tags.hasValue;
    final foldStacks = ref.watch(
      uiPrefsProvider.select((p) => p.galleryFoldStacks),
    );
    final collapsedGroups = ref.watch(
      uiPrefsProvider.select((p) => p.collapsedAlbumGroups),
    );
    final expandedGroups = ref.watch(
      uiPrefsProvider.select((p) => p.expandedAlbumGroups),
    );
    final trashKeepDays = ref.watch(
      uiPrefsProvider.select((p) => p.galleryTrashKeepDays),
    );

    final d = _deriveView(
      state,
      albumData,
      search.byId,
      tags.value ?? const {},
      now,
      foldStacks: foldStacks,
    );
    final albumResults = d.albumResults;
    final filtered = d.filtered;
    final stagedItems = d.stagedItems;
    final groups = d.groups;
    final stackDayGroups = d.stackDayGroups;
    final userAlbums = d.userAlbums;
    final albumSections = d.albumSections;
    final deletedAt = d.deletedAt;
    final hasAlbumGroups = albumData.groups.isNotEmpty;
    final readOnly = ref.watch(appStoresProvider).albums.readOnly;
    final filtering =
        !inTrash &&
        (_query.isNotEmpty || _modelFilter != null || _dateFilter.active);
    final useStacks =
        !_albumHome && !inTrash && !_groupBy.stacked && !_picking && foldStacks;

    // 页面开着期间条目可能被裁剪/删除/筛掉,勾选集随之收敛 ——
    // 批量操作永远只作用于当前可见集合,不留筛选外的"隐形勾选"。
    // 挑图时换相册接着挑:只去掉已经不在图库里的
    final visible = d.visible;
    _picked.removeWhere((id) => !visible.contains(id));
    final visibleAlbumIds = !_albumHome
        ? const <String>[]
        : !hasAlbumGroups
        ? [for (final a in userAlbums) a.key]
        : [
            for (final s in albumSections)
              if (!collapsedGroups.contains(s.groupId ?? ''))
                for (final a in s.albums) a.key,
          ];
    if (_albumHome) {
      final visibleAlbumSet = visibleAlbumIds.toSet();
      _pickedAlbums.removeWhere((id) => !visibleAlbumSet.contains(id));
    }

    String? trashNote(GalleryGroup g) {
      if (trashKeepDays <= 0) return null;
      final at = deletedAt[g.items.first.id];
      if (at == null) return null;
      final left = galleryDaysRemaining(at, trashKeepDays, now);
      if (left == null) return null;
      return context.l10n.deletesInDays(math.max(left, 1));
    }

    // 点开的那一堆:筛选变了/图删了可能已经不在,不在就自动退回封面墙
    final open = d.open;
    final selectScope = open != null ? open.items : filtered;
    _order = d.order;
    _stackIdsByLead = d.stackIdsByLead;

    final scheme = context.scheme;
    final canAlbumAct = _pickedAlbums.isNotEmpty && !_busy;
    final canAct = _picked.isNotEmpty && !_busy;
    final showPickBar = _picking && _multiPick;
    final showFloatingBar = !_picking && _selecting;
    final showBackToGallery = !_albumHome && !_picking && !_selecting;
    final groupCount = albumSections.where((s) => s.group != null).length;
    final sorting = _albumHome && _sortOrder != null;
    final dimFixed = sorting || (_selecting && !_picking);
    final fixedAlbumCount =
        3 + (_picking ? 0 : 1) + (!_picking || stagedItems.isNotEmpty ? 1 : 0);
    final activeTitle = albumData.name(_activeAlbumId);
    final activeSubtitle = filtering
        ? context.l10n.filteredOfTotal(filtered.length, albumResults.length)
        : context.l10n.imagesN(albumResults.length);
    final albumCover = !_albumHome && !inTrash
        ? (inStaged || inSaved
              ? albumResults.firstOrNull
              : albumCoverOf(albumData, _activeAlbumId, albumResults))
        : null;
    final useAtmosphereHeader =
        !_albumHome &&
        !inTrash &&
        open == null &&
        !_searchOpen &&
        filtered.isNotEmpty &&
        albumCover != null;

    return PopScope(
      // 多选态 / 排序态下系统返回先退出当前模式;点开了某一堆或进了相册先逐级返回,
      // 都在最顶层首页才放行离页。挑图的多选不退,返回照常一级级退回封面墙。
      canPop: (_picking || !_selecting) && _albumHome && _sortOrder == null,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_sortOrder != null) {
          setState(_exitSortMode);
        } else if (_selecting && !_picking) {
          _exitSelect();
        } else if (open != null) {
          _setOpen(null);
        } else if (!_albumHome) {
          _setAlbumHome(true);
        }
      },
      child: Scaffold(
        backgroundColor: scheme.surface,
        body: Stack(
          children: [
            Column(
              children: [
                if (!useAtmosphereHeader)
                  SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        _sortOrder != null || (_selecting && !_picking)
                            ? 20
                            : 4,
                        6,
                        8,
                        6,
                      ),
                      child: SizedBox(
                        height: 40,
                        child: _sortOrder != null
                            ? Row(
                                children: [
                                  Text(
                                    context.l10n.reorderAlbums,
                                    style: context.texts.titleMedium!.copyWith(
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  const Spacer(),
                                  TextButton(
                                    style: _headerBtn,
                                    onPressed: () => setState(_exitSortMode),
                                    child: Text(context.l10n.done),
                                  ),
                                ],
                              )
                            : _selecting && !_picking
                            ? Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      _albumHome
                                          ? context.l10n.selectedNAlbums(
                                              _pickedAlbums.length,
                                            )
                                          : context.l10n.selectedNImages(
                                              _picked.length,
                                            ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: context.texts.titleMedium!
                                          .copyWith(
                                            fontWeight: FontWeight.w700,
                                          ),
                                    ),
                                  ),
                                  _topButton(
                                    scheme,
                                    hasList:
                                        _albumHome || selectScope.isNotEmpty,
                                  ),
                                  TextButton(
                                    style: _headerBtn,
                                    onPressed: _busy
                                        ? null
                                        : _albumHome
                                        ? () =>
                                              _toggleAllAlbums(visibleAlbumIds)
                                        : () => _toggleAll(selectScope),
                                    child: Text(
                                      (_albumHome
                                              ? _pickedAlbums.isNotEmpty &&
                                                    _pickedAlbums.length ==
                                                        visibleAlbumIds.length
                                              : _picked.length ==
                                                        selectScope.length &&
                                                    selectScope.isNotEmpty)
                                          ? context.l10n.selectNone
                                          : context.l10n.selectAll,
                                    ),
                                  ),
                                  TextButton(
                                    style: _headerBtn,
                                    onPressed: _busy ? null : _exitSelect,
                                    child: Text(context.l10n.done),
                                  ),
                                ],
                              )
                            : Row(
                                children: [
                                  IconButton(
                                    onPressed: () => _albumHome
                                        ? Navigator.of(context).pop()
                                        : open != null
                                        ? _setOpen(null)
                                        : _setAlbumHome(true),
                                    style: IconButton.styleFrom(
                                      fixedSize: const Size(40, 40),
                                      minimumSize: const Size(40, 40),
                                      padding: EdgeInsets.zero,
                                      tapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                    ),
                                    tooltip: _albumHome
                                        ? MaterialLocalizations.of(
                                            context,
                                          ).backButtonTooltip
                                        : open != null
                                        ? context.l10n.backToAll
                                        : context.l10n.backToAlbums,
                                    icon: const Icon(
                                      Icons.arrow_back,
                                      size: 22,
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  Expanded(
                                    child: Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            _albumHome
                                                ? context.l10n.albums
                                                : open?.label ?? activeTitle,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: context.texts.titleMedium!
                                                .copyWith(
                                                  fontSize: _albumHome
                                                      ? 19
                                                      : null,
                                                  fontWeight: _albumHome
                                                      ? FontWeight.w800
                                                      : FontWeight.w700,
                                                ),
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Text(
                                          _albumHome
                                              ? context.l10n.nAlbums(
                                                  albumData.albums.length +
                                                      fixedAlbumCount,
                                                )
                                              : open != null
                                              ? context.l10n.imagesN(
                                                  open.items.length,
                                                )
                                              : activeSubtitle,
                                          style: context.texts.bodySmall!
                                              .copyWith(
                                                color: scheme.onSurfaceVariant,
                                              ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (_albumHome && !_picking) ...[
                                    _topButton(scheme, hasList: true),
                                    IconButton(
                                      onPressed: readOnly
                                          ? null
                                          : _createAlbumGroup,
                                      visualDensity: VisualDensity.compact,
                                      tooltip: context.l10n.newAlbumGroup,
                                      icon: Icon(
                                        Icons.create_new_folder_outlined,
                                        size: 21,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                    TextButton.icon(
                                      style: _headerBtn,
                                      onPressed: readOnly
                                          ? null
                                          : () => _createAlbum(),
                                      icon: const Icon(Icons.add, size: 18),
                                      label: Text(context.l10n.newLabel),
                                    ),
                                    TextButton(
                                      style: _headerBtn,
                                      onPressed: albumData.albums.isEmpty
                                          ? null
                                          : () => _enterSelect(),
                                      child: Text(context.l10n.multiSelect),
                                    ),
                                  ],
                                  if (!_albumHome) ...[
                                    _topButton(
                                      scheme,
                                      hasList: filtered.isNotEmpty,
                                    ),
                                    if (!_picking &&
                                        !inTrash &&
                                        (filtered.length > 1 ||
                                            (inStaged &&
                                                filtered.isNotEmpty)) &&
                                        open == null)
                                      IconButton(
                                        onPressed: () => showGalleryCullPage(
                                          context,
                                          imageIds: [
                                            for (final r in filtered) r.id,
                                          ],
                                          title: activeTitle,
                                          targetAlbumId:
                                              inStaged ||
                                                  inSaved ||
                                                  _activeAlbumId == favoritesId
                                              ? null
                                              : _activeAlbumId,
                                        ),
                                        visualDensity: VisualDensity.compact,
                                        tooltip: context.l10n.quickCull,
                                        icon: Icon(
                                          Icons.swipe_outlined,
                                          size: 20,
                                          color: scheme.onSurfaceVariant,
                                        ),
                                      ),
                                    if (!inTrash)
                                      IconButton(
                                        onPressed: _toggleSearch,
                                        visualDensity: VisualDensity.compact,
                                        tooltip: context.l10n.searchPromptTags,
                                        icon: Icon(
                                          Icons.search,
                                          size: 21,
                                          color: _searchOpen
                                              ? scheme.primary
                                              : scheme.onSurfaceVariant,
                                        ),
                                      ),
                                    if (!_picking)
                                      TextButton(
                                        style: _headerBtn,
                                        onPressed: () => _enterSelect(),
                                        child: Text(context.l10n.multiSelect),
                                      ),
                                  ],
                                ],
                              ),
                      ),
                    ),
                  ),
                // 搜索框(点放大镜展开;关闭即清词)
                ExpandBody(
                  expanded: !_albumHome && !inTrash && _searchOpen,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: TextField(
                      controller: _searchCtrl,
                      focusNode: _searchFocus,
                      onChanged: _onSearchChanged,
                      textInputAction: TextInputAction.search,
                      style: context.texts.bodyMedium,
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: context.l10n.searchPromptTagsHint,
                        prefixIcon: const Icon(Icons.search, size: 19),
                        suffixIcon: _searchCtrl.text.isEmpty
                            ? null
                            : IconButton(
                                icon: const Icon(Icons.close, size: 17),
                                onPressed: () {
                                  _searchCtrl.clear();
                                  _onSearchChanged('');
                                },
                              ),
                        filled: true,
                        fillColor: context.pageControlFill,
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: context.skin.edge != null
                              ? BorderSide(color: context.skin.edge!)
                              : BorderSide.none,
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(
                            color: scheme.primary,
                            width: 1.5,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                // 分组 + 筛选 chips + 叠栈切换 + 检索索引回填进度
                if (!_albumHome && !inTrash && !useAtmosphereHeader)
                  _filterChipsRow(
                    scheme,
                    results: results,
                    search: search,
                    grouping: grouping,
                    foldStacks: foldStacks,
                    now: now,
                  ),
                Expanded(
                  child: _pinchLayer(
                    child: _dragSelectLayer(
                      child: !_albumHome && filtered.isEmpty
                          ? Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    filtering
                                        ? Icons.search_off
                                        : inTrash
                                        ? Icons.delete_outline
                                        : inStaged
                                        ? Icons.inbox_outlined
                                        : inSaved
                                        ? Icons.download_done
                                        : Icons.image_outlined,
                                    size: 40,
                                    color: scheme.outline,
                                  ),
                                  const SizedBox(height: 10),
                                  Text(
                                    filtering
                                        ? context.l10n.noMatchingWorks
                                        : inTrash
                                        ? context.l10n.trashEmpty
                                        : inStaged
                                        ? context.l10n.stagingEmpty
                                        : inSaved
                                        ? context.l10n.savedAlbumEmpty
                                        : _activeAlbumId == null
                                        ? context.l10n.galleryEmpty
                                        : context.l10n.albumNoImages,
                                    style: context.texts.bodyMedium!.copyWith(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            )
                          : _openLayer(
                              FastScrollHandle(
                                // 不在多选时内容底下垫着手势条,滑轨一并让开
                                padding: EdgeInsets.only(
                                  top: useAtmosphereHeader
                                      ? MediaQuery.paddingOf(context).top + 98
                                      : 8,
                                  bottom: showPickBar
                                      ? 8
                                      : showFloatingBar
                                      ? MediaQuery.paddingOf(context).bottom +
                                            80
                                      : showBackToGallery
                                      ? MediaQuery.paddingOf(context).bottom +
                                            96
                                      : 8 +
                                            MediaQuery.paddingOf(
                                              context,
                                            ).bottom,
                                ),
                                child: CustomScrollView(
                                  key: PageStorageKey<String>(
                                    _albumHome
                                        ? 'gallery-albums'
                                        : 'gallery-photos-${_activeAlbumId ?? 'all'}',
                                  ),
                                  controller: _albumHome ? _albumCtrl : _ctrl,
                                  // 双指按住、以及换档过渡跑完之前都不滚 ——
                                  // 见 [_FrozenScrollPhysics]
                                  physics: _pinching || _morph.isAnimating
                                      ? const _FrozenScrollPhysics()
                                      : null,
                                  slivers: [
                                    // 方案 A 相册首页:通栏拼画 Hero + 双快捷药丸 + 待筛选暂存条 + 横滑卷轴/海报网格
                                    if (_albumHome) ...[
                                      SliverPadding(
                                        padding: const EdgeInsets.fromLTRB(
                                          14,
                                          4,
                                          14,
                                          8,
                                        ),
                                        sliver: SliverToBoxAdapter(
                                          child: AnimatedOpacity(
                                            duration: Motion.fast,
                                            opacity: dimFixed ? .38 : 1,
                                            child: AllPhotosHeroCard(
                                              label: allPhotosName,
                                              count: d.keptCount,
                                              covers: d.allPhotosCovers,
                                              onTap: dimFixed
                                                  ? null
                                                  : () => _openAlbum(null),
                                              onLongPress:
                                                  !_picking &&
                                                      !dimFixed &&
                                                      !_pinching &&
                                                      saveAlbum != null
                                                  ? (from) => _albumLongPress(
                                                      null,
                                                      from,
                                                      isSave: false,
                                                    )
                                                  : null,
                                            ),
                                          ),
                                        ),
                                      ),
                                      SliverPadding(
                                        padding: const EdgeInsets.fromLTRB(
                                          14,
                                          0,
                                          14,
                                          6,
                                        ),
                                        sliver: SliverToBoxAdapter(
                                          child: AnimatedOpacity(
                                            duration: Motion.fast,
                                            opacity: dimFixed ? .38 : 1,
                                            child: QuickFixedRow(
                                              favoritesLabel: favoritesName,
                                              favoritesCount: d.favoritesCount,
                                              onTapFavorites: dimFixed
                                                  ? null
                                                  : () =>
                                                        _openAlbum(favoritesId),
                                              onLongPressFavorites: null,
                                              trashLabel: _picking
                                                  ? null
                                                  : trashName,
                                              trashCount: d.trashCount,
                                              onTapTrash: _picking || dimFixed
                                                  ? null
                                                  : () => _openAlbum(trashId),
                                              onLongPressTrash:
                                                  !_picking &&
                                                      !dimFixed &&
                                                      !_pinching &&
                                                      d.trashCount > 0
                                                  ? (from) => _albumLongPress(
                                                      trashId,
                                                      from,
                                                      isSave: false,
                                                    )
                                                  : null,
                                            ),
                                          ),
                                        ),
                                      ),
                                      SliverPadding(
                                        padding: const EdgeInsets.fromLTRB(
                                          14,
                                          0,
                                          14,
                                          10,
                                        ),
                                        sliver: SliverToBoxAdapter(
                                          child: AnimatedOpacity(
                                            duration: Motion.fast,
                                            opacity: dimFixed ? .38 : 1,
                                            child: StagingSavedRow(
                                              stagingLabel:
                                                  !_picking ||
                                                      stagedItems.isNotEmpty
                                                  ? stagingName
                                                  : null,
                                              stagingCount: stagedItems.length,
                                              onTapStaging: dimFixed
                                                  ? null
                                                  : () => _openAlbum(stagingId),
                                              onStartCull: _picking
                                                  ? null
                                                  : () => showGalleryCullPage(
                                                      context,
                                                      imageIds: [
                                                        for (final r
                                                            in stagedItems)
                                                          r.id,
                                                      ],
                                                      title: stagingName,
                                                    ),
                                              onLongPressStaging:
                                                  !_picking &&
                                                      !dimFixed &&
                                                      !_pinching &&
                                                      saveAlbum != stagingId
                                                  ? (from) => _albumLongPress(
                                                      stagingId,
                                                      from,
                                                      isSave: false,
                                                    )
                                                  : null,
                                              savedLabel: savedName,
                                              savedCount: d.savedCount,
                                              onTapSaved: dimFixed
                                                  ? null
                                                  : () => _openAlbum(savedId),
                                            ),
                                          ),
                                        ),
                                      ),
                                      if (!hasAlbumGroups) ...[
                                        if (userAlbums.isNotEmpty)
                                          _posterGridSliver(
                                            userAlbums,
                                            albumData: albumData,
                                            saveAlbum: saveAlbum,
                                            sorting: sorting,
                                          ),
                                      ] else
                                        for (
                                          var idx = 0;
                                          idx < albumSections.length;
                                          idx++
                                        ) ...[
                                          SliverToBoxAdapter(
                                            child: _albumGroupSectionHeader(
                                              scheme,
                                              albumSections[idx],
                                              collapsed: collapsedGroups
                                                  .contains(
                                                    albumSections[idx]
                                                            .groupId ??
                                                        '',
                                                  ),
                                              expandedGrid:
                                                  albumSections[idx].groupId !=
                                                      null &&
                                                  expandedGroups.contains(
                                                    albumSections[idx].groupId,
                                                  ),
                                              groupIndex: idx,
                                              groupCount: groupCount,
                                              readOnly: readOnly,
                                            ),
                                          ),
                                          if (!collapsedGroups.contains(
                                            albumSections[idx].groupId ?? '',
                                          ))
                                            if (albumSections[idx]
                                                .albums
                                                .isEmpty)
                                              SliverToBoxAdapter(
                                                child: Padding(
                                                  padding:
                                                      const EdgeInsets.fromLTRB(
                                                        16,
                                                        2,
                                                        16,
                                                        12,
                                                      ),
                                                  child: Text(
                                                    context
                                                        .l10n
                                                        .noAlbumsInGroup,
                                                    style: context
                                                        .texts
                                                        .bodySmall!
                                                        .copyWith(
                                                          color: scheme.outline,
                                                        ),
                                                  ),
                                                ),
                                              )
                                            else if (albumSections[idx].group !=
                                                    null &&
                                                !expandedGroups.contains(
                                                  albumSections[idx].groupId,
                                                ) &&
                                                !_selecting &&
                                                !sorting &&
                                                albumSections[idx]
                                                        .albums
                                                        .length >
                                                    1)
                                              _posterShelfSliver(
                                                albumSections[idx].albums,
                                                groupId:
                                                    albumSections[idx].groupId,
                                                albumData: albumData,
                                                saveAlbum: saveAlbum,
                                              )
                                            else
                                              _posterGridSliver(
                                                albumSections[idx].albums,
                                                albumData: albumData,
                                                saveAlbum: saveAlbum,
                                                sorting: sorting,
                                              ),
                                        ],
                                    ] else ...[
                                      if (useAtmosphereHeader)
                                        SliverPersistentHeader(
                                          pinned: true,
                                          delegate: _AtmosphereSliverDelegate(
                                            topInset: MediaQuery.paddingOf(
                                              context,
                                            ).top,
                                            filterHeight:
                                                34 *
                                                    MediaQuery.textScalerOf(
                                                      context,
                                                    ).scale(1) +
                                                12,
                                            surface: scheme.surface,
                                            cover: albumCover,
                                            title: activeTitle,
                                            subtitle: activeSubtitle,
                                            headerKey: (
                                              _selecting,
                                              _picking,
                                              _picked.length,
                                              _busy,
                                              _activeAlbumId,
                                              filtered,
                                              _groupBy,
                                              _modelFilter,
                                              _dateFilter,
                                              foldStacks,
                                              search.building,
                                              search.done,
                                              search.total,
                                              grouping,
                                              scheme.primary,
                                            ),
                                            topBarBuilder: (t) =>
                                                _atmosphereTopBarRow(
                                                  scheme,
                                                  t: t,
                                                  title: activeTitle,
                                                  subtitle: activeSubtitle,
                                                  filtered: filtered,
                                                ),
                                            filterRow: _filterChipsRow(
                                              scheme,
                                              results: results,
                                              search: search,
                                              grouping: grouping,
                                              foldStacks: foldStacks,
                                              now: now,
                                            ),
                                          ),
                                        ),
                                      if (open != null)
                                        _gridSliver(
                                          open.items,
                                          state.selectedId,
                                        )
                                      else if (_groupBy.stacked)
                                        _stackSliver(scheme, groups)
                                      else if (useStacks)
                                        for (final g in stackDayGroups) ...[
                                          SliverToBoxAdapter(
                                            child: _stackDayHeader(scheme, g),
                                          ),
                                          _stackGridSliver(g, state.selectedId),
                                        ]
                                      else
                                        for (final g in groups) ...[
                                          SliverToBoxAdapter(
                                            child: _groupHeader(
                                              scheme,
                                              g,
                                              note: inTrash
                                                  ? trashNote(g)
                                                  : null,
                                            ),
                                          ),
                                          _gridSliver(
                                            g.items,
                                            state.selectedId,
                                          ),
                                        ],
                                    ],
                                    // 底部留白:多选浮栏或右下角返回按钮态多留出高度,保证最后一行可完整滚出
                                    SliverToBoxAdapter(
                                      child: SizedBox(
                                        height: showPickBar
                                            ? 10
                                            : showFloatingBar
                                            ? MediaQuery.paddingOf(
                                                    context,
                                                  ).bottom +
                                                  88
                                            : showBackToGallery
                                            ? MediaQuery.paddingOf(
                                                    context,
                                                  ).bottom +
                                                  100
                                            : 10 +
                                                  MediaQuery.paddingOf(
                                                    context,
                                                  ).bottom,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                    ),
                  ),
                ),
              ],
            ),
            // 浮动单行多选胶囊栏:浮在内容区底部上方,带发丝边与阴影
            Positioned(
              left: 16,
              right: 16,
              bottom: MediaQuery.paddingOf(context).bottom + 12,
              child: AnimatedSwitcher(
                duration: Motion.medium,
                reverseDuration: Motion.fast,
                switchInCurve: Motion.emphasized,
                switchOutCurve: Curves.easeIn,
                transitionBuilder: (child, anim) => FadeTransition(
                  opacity: anim,
                  child: SlideTransition(
                    position: Tween<Offset>(
                      begin: const Offset(0, 0.35),
                      end: Offset.zero,
                    ).animate(anim),
                    child: child,
                  ),
                ),
                child: !showFloatingBar
                    ? const SizedBox.shrink()
                    : Center(
                        key: const ValueKey('floating-selection-bar'),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: inTrash ? 240 : 352,
                          ),
                          child: DecoratedBox(
                            decoration: context.floatingPill(28),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(28),
                              child: Material(
                                type: MaterialType.transparency,
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 5,
                                  ),
                                  child: _albumHome
                                      ? _albumActions(canAlbumAct)
                                      : inTrash
                                      ? _trashActions(canAct)
                                      : _photoActions(canAct),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
              ),
            ),
            // 相册内页右下角快捷「返回图库」胶囊:跳过相册首页直返图库主页
            Positioned(
              right: 18,
              bottom: MediaQuery.paddingOf(context).bottom + 36,
              child: IgnorePointer(
                ignoring: !showBackToGallery,
                child: AnimatedSwitcher(
                  duration: Motion.medium,
                  reverseDuration: Motion.fast,
                  switchInCurve: Motion.emphasized,
                  switchOutCurve: Curves.easeIn,
                  transitionBuilder: (child, anim) => FadeTransition(
                    opacity: anim,
                    child: SlideTransition(
                      position: Tween<Offset>(
                        begin: const Offset(0, 0.28),
                        end: Offset.zero,
                      ).animate(anim),
                      child: child,
                    ),
                  ),
                  child: !showBackToGallery
                      ? const SizedBox.shrink()
                      : DecoratedBox(
                          key: const ValueKey('back-to-gallery-btn'),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(999),
                            boxShadow: [
                              BoxShadow(
                                color: scheme.primary.withValues(
                                  alpha:
                                      Theme.of(context).brightness ==
                                          Brightness.dark
                                      ? .24
                                      : .30,
                                ),
                                blurRadius: 16,
                                offset: const Offset(0, 6),
                              ),
                              BoxShadow(
                                color: Colors.black.withValues(alpha: .14),
                                blurRadius: 6,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: Material(
                            color: scheme.primary,
                            shape: const StadiumBorder(),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              onTap: _busy
                                  ? null
                                  : () => Navigator.of(context).pop(),
                              child: SizedBox(
                                height: 44,
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    16,
                                    0,
                                    18,
                                    0,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        context.skin.float
                                            ? Symbols.photo_library_rounded
                                            : Icons.photo_library_outlined,
                                        fill: context.skin.float ? 1 : null,
                                        weight: context.skin.float ? 500 : null,
                                        size: context.skin.float ? 19 : 18,
                                        color: scheme.onPrimary,
                                      ),
                                      const SizedBox(width: 7),
                                      Text(
                                        context.l10n.backToGallery,
                                        maxLines: 1,
                                        style: context.texts.labelLarge!
                                            .copyWith(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w600,
                                              letterSpacing: 0.1,
                                              color: scheme.onPrimary,
                                            ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                ),
              ),
            ),
          ],
        ),
        // 挑图多选底栏(一颗「添加」);图库自身的多选已改为上方浮动胶囊栏
        bottomNavigationBar: AnimatedSize(
          duration: Motion.medium,
          curve: Motion.emphasized,
          child: !showPickBar
              ? const SizedBox(width: double.infinity)
              : Docked(
                  child: Material(
                    color: context.raisedFill(scheme.surfaceContainer),
                    child: _pickBar(),
                  ),
                ),
        ),
      ),
    );
  }
}

/// 两套网格几何之间的线性插值代理。
///
/// 这是「图片真的在挪窝」的全部实现:每一格的位置与尺寸,都从 [colsA] 列下的值
/// 连续走到 [colsB] 列下的值。整张画面缩放做不到这件事 —— 那样所有格子只是被
/// 一起放大,相对关系纹丝不动,而换列数恰恰是**相对关系**在变(第 4 张从第一行
/// 末尾挪到第二行开头)。
class _ZoomGridDelegate extends SliverGridDelegate {
  const _ZoomGridDelegate(this.of, this.colsA, this.colsB, this.t);

  /// 按列数造一份普通代理。两种网格(方格缩略图 / 带两行字的封面卡)各自的
  /// 尺寸算法不同,所以由调用方传进来。
  final SliverGridDelegate Function(int cols) of;
  final int colsA, colsB;
  final double t;

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) => _LerpGridLayout(
    of(colsA).getLayout(constraints),
    of(colsB).getLayout(constraints),
    t,
  );

  @override
  bool shouldRelayout(covariant _ZoomGridDelegate old) =>
      old.t != t || old.colsA != colsA || old.colsB != colsB;
}

class _LerpGridLayout extends SliverGridLayout {
  const _LerpGridLayout(this.a, this.b, this.t);

  final SliverGridLayout a, b;
  final double t;

  double _l(double x, double y) => x + (y - x) * t;

  @override
  SliverGridGeometry getGeometryForChildIndex(int index) {
    final ga = a.getGeometryForChildIndex(index);
    final gb = b.getGeometryForChildIndex(index);
    return SliverGridGeometry(
      scrollOffset: _l(ga.scrollOffset, gb.scrollOffset),
      crossAxisOffset: _l(ga.crossAxisOffset, gb.crossAxisOffset),
      mainAxisExtent: _l(ga.mainAxisExtent, gb.mainAxisExtent),
      crossAxisExtent: _l(ga.crossAxisExtent, gb.crossAxisExtent),
    );
  }

  @override
  double computeMaxScrollOffset(int childCount) => _l(
    a.computeMaxScrollOffset(childCount),
    b.computeMaxScrollOffset(childCount),
  );

  // 可见区间取两套布局的**并集**:插值后的位置一定夹在两者之间,取并集才不会
  // 把边缘上那一两格漏建(漏了就是滚动到边界时凭空出现一块空白)。
  @override
  int getMinChildIndexForScrollOffset(double scrollOffset) => math.min(
    a.getMinChildIndexForScrollOffset(scrollOffset),
    b.getMinChildIndexForScrollOffset(scrollOffset),
  );

  @override
  int getMaxChildIndexForScrollOffset(double scrollOffset) => math.max(
    a.getMaxChildIndexForScrollOffset(scrollOffset),
    b.getMaxChildIndexForScrollOffset(scrollOffset),
  );
}

/// 捏合期间给列表用的滚动物理:**照常参与手势竞技场,但不产生位移**。
///
/// 为什么不用 `NeverScrollableScrollPhysics`:它的 `shouldAcceptUserOffset`
/// 返回 false,Scrollable 会把自己的拖动识别器撤掉 —— 竞技场里少了它,弹层
/// 自己的「下拉关闭」就赢了,于是捏一下整个浮窗被拽下去。捏合时既要列表别动,
/// 又要它继续占着这个手势不放,两件事得分开:accept 照给,位移给 0。
///
/// 顺带,不给弹道模拟 —— 否则松手那一下还会甩出一段惯性。
class _FrozenScrollPhysics extends ScrollPhysics {
  const _FrozenScrollPhysics({super.parent});

  @override
  _FrozenScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      _FrozenScrollPhysics(parent: buildParent(ancestor));

  /// 恒真:内容不足一屏时也要占住手势,否则短列表捏一下就把弹层拖走了。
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

class _GridThumb extends StatelessWidget {
  const _GridThumb({
    required this.result,
    required this.selected,
    required this.picked,
    required this.selecting,
    required this.onTap,
    this.onLongPress,
    this.showTime = true,
    this.stackCount = 0,
    this.stackKind = StackKind.single,
    this.stackBack = const [],
  });

  final ResultImage result;

  /// 普通模式:是否为画布当前选中项(主题色描边)。
  final bool selected;

  /// 多选模式:是否已勾选(主题色描边 + 勾选圆标)。
  final bool picked;
  final bool selecting;

  /// 点按与长按都带上**这张图当前占的屏幕矩形**(不是手指坐标)——
  /// 抬起动画要从这块地方长出来,菜单才看得出是属于哪一张的。
  final void Function(Rect from) onTap;
  final void Function(Rect from)? onLongPress;

  /// 右下角标生成时刻。
  final bool showTime;

  /// 叠栈角标(> 1 时绘实图错位叠层 + 实心主题色数量胶囊)。
  final int stackCount;
  final StackKind stackKind;
  final List<ResultImage> stackBack;

  Widget _stackPlate(
    ColorScheme scheme, {
    required double inset,
    required double width,
    required double height,
    required double veil,
    required ResultImage? img,
  }) => Positioned(
    left: inset,
    top: inset,
    width: width,
    height: height,
    child: ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (img != null)
            ResultThumb(
              result: img,
              width: width,
              height: height,
              radius: 0,
              maxDecodeWidth: 96,
            ),
          DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              color: img == null
                  ? scheme.surfaceContainerHighest.withValues(alpha: 1 - veil)
                  : scheme.surface.withValues(alpha: veil),
              border: Border.all(
                color: scheme.outlineVariant.withValues(alpha: .8),
                width: 1,
              ),
            ),
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final ring = selecting ? picked : selected;
    final backCount = stackCount >= 3 ? 2 : (stackCount == 2 ? 1 : 0);
    final piled = backCount > 0;
    void withRect(void Function(Rect from) f) {
      final box = context.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) return;
      // 减掉描边 + 让位的那 5,让抬起从图的边缘起算,不是从格子边缘
      f((box.localToGlobal(Offset.zero) & box.size).deflate(5));
    }

    return GestureDetector(
      onTap: () => withRect(onTap),
      onLongPress: onLongPress == null ? null : () => withRect(onLongPress!),
      child: AnimatedContainer(
        duration: Motion.fast,
        curve: Motion.standard,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: ring ? scheme.primary : Colors.transparent,
            width: 2.5,
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.all(2.5),
          child: LayoutBuilder(
            builder: (_, c) {
              const step = 4.5;
              final totalPeek = piled
                  ? math.min(
                      backCount * step,
                      math.min(c.maxWidth, c.maxHeight) * 0.25,
                    )
                  : 0.0;
              final leadW = c.maxWidth - totalPeek;
              final leadH = c.maxHeight - totalPeek;
              final frontCard = Stack(
                fit: StackFit.expand,
                children: [
                  ResultThumb(
                    result: result,
                    width: leadW,
                    height: leadH,
                    radius: 10,
                  ),
                  // 多选模式左上角换勾选圆标(角标让位)
                  if (selecting)
                    Positioned(
                      left: 5,
                      top: 5,
                      child: AnimatedContainer(
                        duration: Motion.fast,
                        width: 22,
                        height: 22,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: picked
                              ? scheme.primary
                              : Colors.black.withValues(alpha: .35),
                          border: picked
                              ? null
                              : Border.all(
                                  color: Colors.white.withValues(alpha: .85),
                                  width: 1.5,
                                ),
                        ),
                        child: picked
                            ? Icon(
                                Icons.check,
                                size: 15,
                                color: scheme.onPrimary,
                              )
                            : null,
                      ),
                    )
                  else if (result.badge != ResultBadge.none)
                    Positioned(
                      left: 5,
                      top: 5,
                      child: ResultBadgeChip(badge: result.badge),
                    ),
                  if (result.saved)
                    const Positioned(right: 5, top: 5, child: SavedMark()),
                  if (stackCount > 1)
                    Positioned(
                      left: 5,
                      bottom: 5,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 3.5,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.primary,
                          borderRadius: BorderRadius.circular(99),
                          border: Border.all(
                            color: scheme.surface.withValues(alpha: .55),
                            width: 1,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: .22),
                              blurRadius: 6,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              stackKind == StackKind.lineage
                                  ? Icons.layers_rounded
                                  : Icons.auto_awesome_motion,
                              size: 12,
                              color: scheme.onPrimary,
                            ),
                            const SizedBox(width: 3),
                            Text(
                              stackKind == StackKind.lineage
                                  ? context.l10n.versionsN(stackCount)
                                  : '×$stackCount',
                              style: context.texts.labelSmall!.copyWith(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w800,
                                color: scheme.onPrimary,
                                height: 1,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  // 右下角生成时刻(日期由段头承担,段内标时刻才是增量信息)
                  if (galleryTimeBadge(result.createdAt) case final String t
                      when showTime && t.isNotEmpty)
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
                          t,
                          style: mono(context, size: 9, weight: FontWeight.w600)
                              .copyWith(
                                color: Colors.white.withValues(alpha: .92),
                                height: 1,
                              ),
                        ),
                      ),
                    ),
                ],
              );
              return Stack(
                children: [
                  if (backCount == 2) ...[
                    _stackPlate(
                      scheme,
                      inset: totalPeek,
                      width: leadW,
                      height: leadH,
                      veil: .50,
                      img: stackBack.length >= 2
                          ? stackBack[1]
                          : stackBack.firstOrNull,
                    ),
                    _stackPlate(
                      scheme,
                      inset: totalPeek * .5,
                      width: leadW,
                      height: leadH,
                      veil: .28,
                      img: stackBack.firstOrNull,
                    ),
                  ] else if (backCount == 1)
                    _stackPlate(
                      scheme,
                      inset: totalPeek,
                      width: leadW,
                      height: leadH,
                      veil: .32,
                      img: stackBack.firstOrNull,
                    ),
                  Positioned(
                    left: 0,
                    top: 0,
                    width: leadW,
                    height: leadH,
                    child: piled
                        ? DecoratedBox(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(10),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: .18),
                                  blurRadius: 4,
                                  offset: const Offset(1, 1),
                                ),
                              ],
                            ),
                            child: DecoratedBox(
                              position: DecorationPosition.foreground,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: scheme.surface.withValues(alpha: .92),
                                  width: 1.2,
                                ),
                              ),
                              child: frontCard,
                            ),
                          )
                        : frontCard,
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// 排序态的一张用户相册卡:按住一下即可拖,拖进别的相册卡就换到它的位置,
/// 贴着列表上下沿时自动滚。保活:拖着的那张滚出视口也不丢这次拖动。
class _AlbumSortCell extends StatefulWidget {
  const _AlbumSortCell({
    required this.id,
    required this.card,
    required this.onMove,
    required this.onDrop,
  });

  final String id;
  final Widget card;
  final void Function(String from, String to) onMove;
  final VoidCallback onDrop;

  @override
  State<_AlbumSortCell> createState() => _AlbumSortCellState();
}

class _AlbumSortCellState extends State<_AlbumSortCell>
    with AutomaticKeepAliveClientMixin {
  EdgeDraggingAutoScroller? _scroller;

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _scroller?.stopAutoScroll();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return LayoutBuilder(
      builder: (context, box) => DragTarget<String>(
        onWillAcceptWithDetails: (d) {
          widget.onMove(d.data, widget.id);
          return true;
        },
        builder: (_, _, _) => LongPressDraggable<String>(
          data: widget.id,
          delay: const Duration(milliseconds: 150),
          hapticFeedbackOnStart: false,
          onDragStarted: Haptics.medium,
          onDragUpdate: (d) =>
              (_scroller ??= EdgeDraggingAutoScroller(
                Scrollable.of(context),
                velocityScalar: 50,
              )).startAutoScrollIfNecessary(
                Rect.fromCenter(
                  center: d.globalPosition,
                  width: box.maxWidth,
                  height: box.maxHeight / 2,
                ),
              ),
          onDragEnd: (_) {
            _scroller?.stopAutoScroll();
            _scroller = null;
            Haptics.selection();
            widget.onDrop();
          },
          feedback: Material(
            type: MaterialType.transparency,
            child: SizedBox.fromSize(
              size: box.biggest,
              child: Transform.scale(scale: 1.06, child: widget.card),
            ),
          ),
          childWhenDragging: Opacity(opacity: .3, child: widget.card),
          child: widget.card,
        ),
      ),
    );
  }
}

// ---- 长按:按住抬起 + 贴着图的菜单 ----

/// 缩略图长按后的「抬起」层。
///
/// 用 PopupRoute 而不是自己搭 Overlay:遮罩、返回键、点空白关闭、进出动画
/// 全是路由自带的,手搭一遍只会漏掉其中一两样。
/// 抬起菜单的一项:图标 + 文字,点了把 value 作为路由结果交回。
typedef _LiftAction = ({IconData icon, String label, String value});

/// 菜单卷出时只裁下沿。按菜单盒子整个裁的话,圆角外那一圈阴影会被切成
/// 灰色的直角;所以左右上三边留出阴影的余量,卷到底时下沿也放开。
class _RollOutClip extends CustomClipper<Rect> {
  const _RollOutClip(this.t);

  final double t;
  static const _shadow = 24.0;

  @override
  Rect getClip(Size size) => Rect.fromLTRB(
    -_shadow,
    -_shadow,
    size.width + _shadow,
    size.height + _shadow * t,
  );

  @override
  bool shouldReclip(_RollOutClip old) => old.t != t;
}

/// 相册卡长按菜单路由:不放大封面预览,只在卡片附近弹出操作菜单。
class _AlbumMenuRoute extends PopupRoute<String> {
  _AlbumMenuRoute({required this.from, required this.actions, this.danger});

  final Rect from;
  final List<_LiftAction> actions;
  final _LiftAction? danger;

  @override
  Color? get barrierColor => Colors.black.withValues(alpha: .32);

  @override
  bool get barrierDismissible => true;

  @override
  String? get barrierLabel => l10nNow.closeMenu;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 180);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 130);

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> anim,
    Animation<double> _,
  ) {
    const margin = 16.0;
    const gap = 8.0;
    const menuW = _LiftedThumb._menuW;
    const itemH = _LiftedThumb._itemH;
    const dividerH = _LiftedThumb._dividerH;
    final media = MediaQuery.of(context);
    final size = media.size;
    final top0 = media.padding.top + margin;
    final bot0 = size.height - media.padding.bottom - margin;
    final menuH =
        itemH * actions.length + (danger == null ? 0 : itemH + dividerH) + 16;
    final left = (from.center.dx - menuW / 2)
        .clamp(margin, math.max(margin, size.width - menuW - margin))
        .toDouble();
    final fitsBelow = from.bottom + gap + menuH <= bot0;
    final fitsAbove = from.top - gap - menuH >= top0;
    final top = fitsBelow
        ? from.bottom + gap
        : fitsAbove
        ? from.top - gap - menuH
        : (from.center.dy - menuH / 2)
              .clamp(top0, math.max(top0, bot0 - menuH))
              .toDouble();
    final align = fitsBelow
        ? Alignment.topCenter
        : fitsAbove
        ? Alignment.bottomCenter
        : Alignment.center;
    final menuCard = _buildLiftMenuCard(
      context,
      actions: actions,
      danger: danger,
    );
    return Stack(
      children: [
        Positioned(
          left: left,
          top: top,
          width: menuW,
          child: AnimatedBuilder(
            animation: anim,
            child: menuCard,
            builder: (_, child) {
              final t = Motion.emphasized.transform(
                anim.value.clamp(0.0, 1.0).toDouble(),
              );
              return Opacity(
                opacity: t,
                child: Transform.scale(
                  scale: .92 + .08 * t,
                  alignment: align,
                  child: child,
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

Widget _buildLiftMenuCard(
  BuildContext context, {
  required List<_LiftAction> actions,
  required _LiftAction? danger,
}) {
  final scheme = context.scheme;
  Widget item(_LiftAction action, {bool isDanger = false}) => InkWell(
    onTap: () => Navigator.of(context).pop(action.value),
    child: SizedBox(
      height: _LiftedThumb._itemH,
      child: Row(
        children: [
          const SizedBox(width: 14),
          Icon(
            action.icon,
            size: 20,
            color: isDanger ? scheme.error : scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              _liftLabel(context.l10n, action.label),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.texts.bodyLarge!.copyWith(
                color: isDanger ? scheme.error : scheme.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 14),
        ],
      ),
    ),
  );

  return Material(
    color: context.raisedFill(scheme.surfaceContainerHigh),
    elevation: 6,
    borderRadius: BorderRadius.circular(14),
    clipBehavior: Clip.antiAlias,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(height: 8),
        for (final a in actions) item(a),
        if (danger != null) ...[
          Divider(
            height: _LiftedThumb._dividerH,
            thickness: 1,
            indent: 14,
            endIndent: 14,
            color: scheme.outlineVariant,
          ),
          item(danger, isDanger: true),
        ],
        const SizedBox(height: 8),
      ],
    ),
  );
}

class _ThumbMenuRoute extends PopupRoute<String> {
  _ThumbMenuRoute({
    required this.from,
    required this.result,
    required this.warm,
    this.actions = imageActions,
    this.danger = (icon: Icons.delete_outline, label: '删除', value: 'delete'),
  });

  /// 缩略图在 overlay 坐标系里的原始矩形 —— 放大从这里长出来,
  /// 「浮起的是这一张」全指望它。
  final Rect from;

  /// 浮起的图。
  final ResultImage? result;

  /// 开层前已读好并解码过的原图;null = 没赶上(读得慢/读失败),
  /// 层里自己去 watch,补上之前先用缩略图垫着。
  final Uint8List? warm;

  /// 菜单项;[danger] 单独隔一条线排在最后,null = 没有这一项。
  final List<_LiftAction> actions;
  final _LiftAction? danger;

  static const List<_LiftAction> imageActions = [
    (icon: Icons.input, label: '导入', value: 'import'),
    (icon: Icons.download, label: '保存', value: 'save'),
    (icon: Icons.ios_share, label: '分享', value: 'share'),
  ];

  @override
  Color? get barrierColor => Colors.black.withValues(alpha: .55);

  @override
  bool get barrierDismissible => true;

  @override
  String? get barrierLabel => l10nNow.closeMenu;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 230);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 150);

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> anim,
    Animation<double> _,
  ) => _LiftedThumb(route: this, anim: anim);
}

int _liftDecodeWidth(BuildContext context) {
  final w = MediaQuery.sizeOf(context).width;
  final dpr = MediaQuery.devicePixelRatioOf(context);
  return (w * dpr).round().clamp(256, 2048);
}

class _LiftedThumb extends ConsumerWidget {
  const _LiftedThumb({required this.route, required this.anim});

  final _ThumbMenuRoute route;
  final Animation<double> anim;

  static const _margin = 16.0;
  static const _gap = 12.0;
  static const _menuW = 200.0;
  static const _itemH = 46.0;
  static const _dividerH = 9.0;

  /// 抬起的图占「可用框」(去掉边距与菜单之后那块)的面积比例。
  static const _fill = .42;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final media = MediaQuery.of(context);
    final size = media.size;
    final top0 = media.padding.top + _margin;
    final bot0 = size.height - media.padding.bottom - _margin;

    // 抬起后按图的**真实长宽比**摊开。
    //
    // 预算给的是**面积**,不是宽度。原先一律取屏宽六成,横图等于被砍了两刀:
    // 宽度先削到六成,高度再按长宽比除一次,最后只有同尺寸竖图的四成大 ——
    // 而它下面那截纵向空间明明空着。改成「什么比例都占可用框的 [_fill]」,
    // 竖图与原先基本同尺寸,横图翻倍,方图也不再偏小。
    //
    // 不铺满是刻意的:铺满就成了看图页,没有「一张卡浮在网格上」的意思,
    // 而这个「浮在网格上」正是指向感的来源。
    final result = route.result;
    final from = route.from;
    final menuH =
        _itemH * route.actions.length +
        (route.danger == null ? 0 : _itemH + _dividerH) +
        16;
    final aspect = result == null
        ? 1.0
        : (result.aspect.isFinite && result.aspect > 0)
        ? result.aspect
        : 1.0; // 老索引里 0 宽/0 高的条目,别把 NaN 送进布局
    final maxW = size.width - _margin * 2;
    final maxH = math.max(80.0, bot0 - top0 - menuH - _gap);
    var pw = math.sqrt(maxW * maxH * _fill * aspect);
    var ph = pw / aspect;
    if (ph > maxH) {
      ph = maxH;
      pw = ph * aspect;
    }
    if (pw > maxW) {
      pw = maxW;
      ph = pw / aspect;
    }

    // 尽量停在原位附近:抬起来的是「刚按的那一张」,不是从屏幕中央蹦出来的
    // 另一张。装不下(菜单要顶到屏幕外)才整体上移。
    final groupH = ph + _gap + menuH;
    final left = (from.center.dx - pw / 2)
        .clamp(_margin, math.max(_margin, size.width - pw - _margin))
        .toDouble();
    final top = (from.center.dy - ph / 2)
        .clamp(top0, math.max(top0, bot0 - groupH))
        .toDouble();
    final menuLeft = left
        .clamp(_margin, math.max(_margin, size.width - _menuW - _margin))
        .toDouble();
    final to = Rect.fromLTWH(left, top, pw, ph);

    // 抬起来本就是为了看清 —— 拿缩略图放大只是把糊的放得更糊,所以用原图。
    // 常态下 warm 已经读好解好(见 _warmFull),第一帧就是清的;只有没赶上
    // 时才落到这个 watch 上,那条路再淡入。
    final full =
        route.warm ??
        (result == null
            ? null
            : ref.watch(galleryImageProvider(result.id)).value);

    final menuFade = FadeTransition(
      opacity: anim.drive(CurveTween(curve: Motion.emphasized)),
      child: _buildLiftMenuCard(
        context,
        actions: route.actions,
        danger: route.danger,
      ),
    );

    return AnimatedBuilder(
      animation: anim,
      child: menuFade,
      builder: (context, menuChild) {
        final t = Motion.emphasized.transform(
          anim.value.clamp(0.0, 1.0).toDouble(),
        );
        final rect = Rect.lerp(from, to, t)!;
        return Stack(
          children: [
            Positioned.fromRect(
              rect: rect,
              child: ClipRRect(
                key: const ValueKey('lift-frame'),
                borderRadius: BorderRadius.circular(14),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    // 原图读盘期间先垫着已经在内存里的缩略图 ——
                    // 长按到抬起之间不该有一格空白。
                    //
                    // 原图到位后必须**让它消失**,不能一直垫着:不透明图看不出
                    // 区别(全被盖住),半透明图会从透明区把这张拉伸的缩略图透
                    // 出来,看着就是背景多了一张模糊的放大图。用淡出而不是
                    // 直接撤掉 —— 与上面那层的淡入同步,慢路径才不会闪一下空白。
                    AnimatedOpacity(
                      opacity: full == null ? 1 : 0,
                      duration: const Duration(milliseconds: 180),
                      child: result == null
                          ? ColoredBox(
                              color: context.scheme.surfaceContainerHighest,
                              child: Icon(
                                Icons.photo_library_outlined,
                                size: 48,
                                color: context.scheme.onSurfaceVariant,
                              ),
                            )
                          : ResultThumb(
                              result: result,
                              width: rect.width,
                              height: rect.height,
                              radius: 14,
                            ),
                    ),
                    // 慢路径(warm 没赶上)才会走到这个切换:淡入而不是
                    // 直接盖上去,免得眼睁睁看着一张糊的跳成清的
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 180),
                      // AnimatedSwitcher 里给的是宽松约束,不撑满的话图会按
                      // 自身比例缩在框里(方形抬起框里的竖图两边就空了)。
                      child: full == null
                          ? const SizedBox.shrink(key: ValueKey('wait'))
                          : SizedBox.expand(
                              key: const ValueKey('full'),
                              child: Image.memory(
                                full,
                                fit: BoxFit.cover,
                                gaplessPlayback: true,
                                cacheWidth: _liftDecodeWidth(context),
                              ),
                            ),
                    ),
                  ],
                ),
              ),
            ),
            Positioned(
              left: menuLeft,
              top: to.bottom + _gap,
              width: _menuW,
              // 从图的下沿卷出来,不是凭空淡入 —— 强调它属于上面那张
              child: ClipRect(
                clipper: _RollOutClip(t),
                child: Align(
                  alignment: Alignment.topCenter,
                  heightFactor: math.max(t, .01),
                  child: menuChild,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 浮起菜单的项名按界面语言显示(菜单表是 const,存的是中文原文)。
String _liftLabel(AppLocalizations l, String label) => switch (label) {
  '全部恢复' => l.restoreAll,
  '设为保存相册' => l.setAsSaveAlbum,
  '移至分组' => l.moveToGroup,
  '重命名' => l.rename,
  '排序' => l.reorderAlbums,
  '清空回收站' => l.emptyTrash,
  '删除相册' => l.deleteAlbum,
  '恢复' => l.restore,
  '彻底删除' => l.deleteForever,
  '取消收藏' => l.unfavorite,
  '收藏' => l.favoriteAction,
  '取消封面' => l.removeCover,
  '设为封面' => l.setAsCover,
  '删除' => l.delete,
  '导入' => l.importLabel,
  '保存' => l.save,
  '分享' => l.share,
  '存入' => l.keepToAlbum,
  _ => label,
};

typedef _AlbumSection = ({
  String? groupId,
  AlbumGroup? group,
  String label,
  List<GalleryGroup> albums,
});

/// 方案 A 相册内页固定吸顶的氛围头委托:顶部封面随滚动平滑收起成常规顶栏,筛选条始终吸顶。
class _AtmosphereSliverDelegate extends SliverPersistentHeaderDelegate {
  const _AtmosphereSliverDelegate({
    required this.topInset,
    required this.filterHeight,
    required this.surface,
    required this.cover,
    required this.title,
    required this.subtitle,
    required this.headerKey,
    required this.topBarBuilder,
    required this.filterRow,
  });

  final double topInset;
  final double filterHeight;
  final Color surface;
  final ResultImage cover;
  final String title;
  final String subtitle;
  final Object headerKey;
  final Widget Function(double t) topBarBuilder;
  final Widget filterRow;

  double get _collapsedCoverH => topInset + 52;
  double get _expandedCoverH => topInset + 148;

  @override
  double get minExtent => _collapsedCoverH + filterHeight;

  @override
  double get maxExtent => _expandedCoverH + filterHeight;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    final span = maxExtent - minExtent;
    final t = span <= 0 ? 1.0 : (shrinkOffset / span).clamp(0.0, 1.0);
    final coverH = (_expandedCoverH - shrinkOffset).clamp(
      _collapsedCoverH,
      _expandedCoverH,
    );
    return Material(
      color: surface,
      child: Column(
        children: [
          SizedBox(
            height: coverH,
            child: AlbumAtmosphereHeader(
              cover: cover,
              title: title,
              subtitle: subtitle,
              collapseT: t,
              topBar: topBarBuilder(t),
            ),
          ),
          SizedBox(
            height: filterHeight,
            child: Align(alignment: Alignment.bottomLeft, child: filterRow),
          ),
        ],
      ),
    );
  }

  @override
  bool shouldRebuild(covariant _AtmosphereSliverDelegate oldDelegate) =>
      oldDelegate.topInset != topInset ||
      oldDelegate.filterHeight != filterHeight ||
      oldDelegate.surface != surface ||
      oldDelegate.cover.id != cover.id ||
      oldDelegate.title != title ||
      oldDelegate.subtitle != subtitle ||
      oldDelegate.headerKey != headerKey;
}

/// 网格页 build 用到的派生数据(见 `_deriveView`)。
typedef _GridView = ({
  List<ResultImage> albumResults,
  List<ResultImage> filtered,
  List<ResultImage> stagedItems,
  int savedCount,
  int keptCount,
  Set<String> visible,
  Map<String, int> deletedAt,
  List<GalleryGroup> groups,
  List<GalleryStackDayGroup> stackDayGroups,
  Map<String, List<String>> stackIdsByLead,
  List<ResultImage> allPhotosCovers,
  int favoritesCount,
  int trashCount,
  List<GalleryGroup> userAlbums,
  List<_AlbumSection> albumSections,
  GalleryGroup? open,
  List<String> order,
});
