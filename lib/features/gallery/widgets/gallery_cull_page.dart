import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/util/haptics.dart';
import '../../../l10n/l10n.dart';
import '../../generate/widgets/common.dart' show hintSnack, sharedAxisRoute;
import '../albums/album_models.dart';
import '../albums/album_state.dart';
import '../albums/album_ui.dart';
import '../gallery_dates.dart';
import '../gallery_stacks.dart';
import '../gallery_state.dart';
import '../models.dart';
import 'result_badge_chip.dart';
import 'result_thumb.dart';

/// 全屏快筛页:左滑丢弃(移入回收站)、右滑收入相册/留存、上滑收藏,全程支持撤销。
Future<void> showGalleryCullPage(
  BuildContext context, {
  required List<String> imageIds,
  required String title,
  String? targetAlbumId,
}) => Navigator.of(context).push<void>(
  sharedAxisRoute(
    GalleryCullPage(
      imageIds: imageIds,
      title: title,
      targetAlbumId: targetAlbumId,
    ),
  ),
);

enum _CullAction { discard, keep, favorite }

class _CullStep {
  const _CullStep({
    required this.index,
    required this.id,
    required this.action,
    required this.wasStaged,
    this.change,
  });

  final int index;
  final String id;
  final _CullAction action;
  final bool wasStaged;
  final AlbumChange? change;
}

class GalleryCullPage extends ConsumerStatefulWidget {
  const GalleryCullPage({
    super.key,
    required this.imageIds,
    required this.title,
    this.targetAlbumId,
  });

  final List<String> imageIds;
  final String title;
  final String? targetAlbumId;

  @override
  ConsumerState<GalleryCullPage> createState() => _GalleryCullPageState();
}

class _GalleryCullPageState extends ConsumerState<GalleryCullPage>
    with SingleTickerProviderStateMixin {
  late final List<String> _queue = List.of(widget.imageIds);
  final List<_CullStep> _history = [];
  late String? _targetAlbumId = () {
    final init =
        widget.targetAlbumId ?? ref.read(gallerySaveTargetProvider).albumId;
    return init == stagingId || init == favoritesId || init == savedId
        ? null
        : init;
  }();
  int _index = 0;
  int _kept = 0;
  int _trashed = 0;
  bool _busy = false;
  Offset _drag = Offset.zero;
  Offset _snapFrom = Offset.zero;
  late final AnimationController _snapCtrl;

  static const _swipeX = 96.0;
  static const _swipeY = 92.0;

  @override
  void initState() {
    super.initState();
    _snapCtrl =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 180),
        )..addListener(() {
          final t = Curves.easeOutCubic.transform(_snapCtrl.value);
          setState(() => _drag = Offset.lerp(_snapFrom, Offset.zero, t)!);
        });
  }

  @override
  void dispose() {
    _snapCtrl.dispose();
    super.dispose();
  }

  List<ResultImage>? _resultsCache;
  Map<String, ResultImage> _byIdCache = const {};

  Map<String, ResultImage> _byIdOf(List<ResultImage> results) {
    if (!identical(_resultsCache, results)) {
      _resultsCache = results;
      _byIdCache = {for (final r in results) r.id: r};
    }
    return _byIdCache;
  }

  int _nextLiveIndex(Map<String, ResultImage> byId, int from) {
    var i = from;
    while (i < _queue.length && !byId.containsKey(_queue[i])) {
      i++;
    }
    return i;
  }

  Future<void> _pickTarget() async {
    final pick = await showAlbumMovePicker(context, includeAll: true);
    if (pick != null && mounted) {
      setState(() => _targetAlbumId = pick.id);
    }
  }

  Future<void> _commit(_CullAction action) async {
    if (_busy || _index >= _queue.length) return;
    if (_snapCtrl.isAnimating) _snapCtrl.stop();
    final byId = _byIdOf(ref.read(galleryProvider).results);
    final at = _nextLiveIndex(byId, _index);
    if (at >= _queue.length) {
      setState(() {
        _drag = Offset.zero;
        _index = _queue.length;
      });
      return;
    }
    final id = _queue[at];
    final cur = byId[id]!;
    setState(() {
      _busy = true;
      _drag = Offset.zero;
    });
    final wasStaged = cur.staged;
    AlbumChange? change;
    try {
      final gallery = ref.read(galleryProvider.notifier);
      final albums = ref.read(albumsProvider.notifier);
      final target =
          _targetAlbumId != null &&
              ref.read(albumsProvider).exists(_targetAlbumId)
          ? _targetAlbumId
          : null;
      switch (action) {
        case _CullAction.discard:
          Haptics.selection();
          gallery.deleteResults([id]);
          _trashed++;
        case _CullAction.keep:
          Haptics.selection();
          if (target != null) {
            change = await albums.organize({id}, {target});
          } else {
            gallery.markKept([id]);
          }
          _kept++;
        case _CullAction.favorite:
          Haptics.medium();
          final targets = <String>{favoritesId, ?target};
          change = await albums.organize({id}, targets);
          _kept++;
      }
      if (!mounted) return;
      _history.add(
        _CullStep(
          index: at,
          id: id,
          action: action,
          wasStaged: wasStaged,
          change: change,
        ),
      );
      setState(() {
        _index = at + 1;
        _busy = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        albumError(context, e);
      }
    }
  }

  Future<void> _undo() async {
    if (_busy || _history.isEmpty) return;
    if (_snapCtrl.isAnimating) _snapCtrl.stop();
    final last = _history.last;
    setState(() {
      _busy = true;
      _drag = Offset.zero;
    });
    try {
      final gallery = ref.read(galleryProvider.notifier);
      final albums = ref.read(albumsProvider.notifier);
      if (last.action == _CullAction.discard) {
        final restored = gallery.restoreTrash([last.id]);
        if (restored > 0) {
          if (last.wasStaged &&
              ref.read(albumsProvider).ofImage(last.id).isEmpty) {
            gallery.setStaged([last.id], true);
          }
          _trashed = math.max(0, _trashed - 1);
        }
      } else {
        if (last.change != null) await albums.undo(last.change!);
        if (last.wasStaged &&
            ref.read(albumsProvider).ofImage(last.id).isEmpty) {
          gallery.setStaged([last.id], true);
        }
        _kept = math.max(0, _kept - 1);
      }
      _history.removeLast();
      if (!mounted) return;
      Haptics.selection();
      setState(() {
        _index = last.index;
        _drag = Offset.zero;
        _busy = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        albumError(context, e);
      }
    }
  }

  void _onPanStart(DragStartDetails _) {
    if (_snapCtrl.isAnimating) _snapCtrl.stop();
  }

  void _onPanUpdate(DragUpdateDetails d) {
    if (_busy) return;
    setState(() => _drag += d.delta);
  }

  void _onPanCancel() {
    if (_busy || _drag == Offset.zero) return;
    _snapFrom = _drag;
    _snapCtrl.forward(from: 0);
  }

  void _onPanEnd(DragEndDetails d) {
    if (_busy) return;
    final vx = d.velocity.pixelsPerSecond.dx;
    final vy = d.velocity.pixelsPerSecond.dy;
    if (_drag.dx <= -_swipeX || vx <= -700) {
      unawaited(_commit(_CullAction.discard));
    } else if (_drag.dx >= _swipeX || vx >= 700) {
      unawaited(_commit(_CullAction.keep));
    } else if (_drag.dy <= -_swipeY && _drag.dy.abs() > _drag.dx.abs() ||
        vy <= -700 && vy.abs() > vx.abs()) {
      unawaited(_commit(_CullAction.favorite));
    } else {
      _snapFrom = _drag;
      _snapCtrl.forward(from: 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l = context.l10n;
    final results = ref.watch(galleryProvider.select((s) => s.results));
    final byId = _byIdOf(results);
    final albumData = ref.watch(albumsProvider);
    final total = _queue.length;

    // 纯计算首个存活下标，不在 build 中直接变异 _index，防止撤销下标错位
    final effectiveIndex = _nextLiveIndex(byId, _index);
    final done = effectiveIndex >= total;
    final current = done ? null : byId[_queue[effectiveIndex]];
    final nextIdx = done ? total : _nextLiveIndex(byId, effectiveIndex + 1);
    final next = nextIdx < total ? byId[_queue[nextIdx]] : null;
    if (next != null) {
      // 预热下一张
      ref.watch(galleryImageProvider(next.id));
    }
    final targetName = albumData.name(
      albumData.exists(_targetAlbumId) ? _targetAlbumId : null,
    );

    return Scaffold(
      backgroundColor: scheme.surface,
      body: SafeArea(
        child: Column(
          children: [
            // 顶栏
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 12, 6),
              child: SizedBox(
                height: 42,
                child: Row(
                  children: [
                    IconButton(
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.arrow_back, size: 22),
                    ),
                    Expanded(
                      child: Row(
                        children: [
                          Flexible(
                            child: Text(
                              widget.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.texts.titleMedium!.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          if (total > 0) ...[
                            const SizedBox(width: 8),
                            Text(
                              '${math.min(effectiveIndex + (done ? 0 : 1), total)}/$total',
                              style: mono(
                                context,
                                size: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    // 存入目标相册胶囊
                    Lifted(
                      radius: BorderRadius.circular(16),
                      child: Material(
                        key: const ValueKey('cull-target-album'),
                        color: context.pageControlFill,
                        shape: const StadiumBorder(),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: _pickTarget,
                          child: SizedBox(
                            height: 32,
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(11, 0, 6, 0),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 132,
                                    ),
                                    child: Text(
                                      l.stageTargetLabel(targetName),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: context.texts.labelMedium!
                                          .copyWith(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            color: scheme.onSurface,
                                          ),
                                    ),
                                  ),
                                  Icon(
                                    Icons.keyboard_arrow_down_rounded,
                                    size: 18,
                                    color: scheme.onSurfaceVariant,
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
              ),
            ),
            if (total > 0)
              LinearProgressIndicator(
                value: _index / total,
                minHeight: 2.5,
                backgroundColor: scheme.surfaceContainerHighest,
              ),
            // 中央卡片区
            Expanded(
              child: total == 0
                  ? Center(
                      child: Text(
                        l.cullEmpty,
                        style: context.texts.bodyMedium!.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    )
                  : done
                  ? _DoneSummary(
                      kept: _kept,
                      trashed: _trashed,
                      canUndo: _history.isNotEmpty,
                      onUndo: _undo,
                      onDone: () => Navigator.of(context).pop(),
                    )
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (next != null)
                            Transform.scale(
                              scale: 0.95,
                              child: Opacity(
                                opacity: 0.55,
                                child: _CullCard(
                                  key: ValueKey(next.id),
                                  result: next,
                                ),
                              ),
                            ),
                          if (current != null)
                            GestureDetector(
                              onPanStart: _onPanStart,
                              onPanUpdate: _onPanUpdate,
                              onPanEnd: _onPanEnd,
                              onPanCancel: _onPanCancel,
                              child: Transform.translate(
                                offset: _drag,
                                child: Transform.rotate(
                                  angle: (_drag.dx / 950).clamp(-0.22, 0.22),
                                  child: _CullCard(
                                    key: ValueKey(current.id),
                                    result: current,
                                    drag: _drag,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
            ),
            // 底部操作按钮区
            if (!done && total > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 14),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    _CullActionBtn(
                      icon: Icons.delete_outline,
                      label: l.cullDiscard,
                      bg: scheme.errorContainer,
                      fg: scheme.onErrorContainer,
                      size: 56,
                      onTap: _busy ? null : () => _commit(_CullAction.discard),
                    ),
                    _CullActionBtn(
                      icon: Icons.undo,
                      label: l.undo,
                      bg: context.pageControlFill,
                      fg: scheme.onSurfaceVariant,
                      size: 46,
                      onTap: _busy || _history.isEmpty ? null : _undo,
                    ),
                    _CullActionBtn(
                      icon: Icons.favorite_border,
                      label: l.favoriteAction,
                      bg: scheme.tertiaryContainer,
                      fg: scheme.onTertiaryContainer,
                      size: 48,
                      onTap: _busy ? null : () => _commit(_CullAction.favorite),
                    ),
                    _CullActionBtn(
                      icon: Icons.check,
                      label: l.cullKeep,
                      bg: scheme.primary,
                      fg: scheme.onPrimary,
                      size: 56,
                      onTap: _busy ? null : () => _commit(_CullAction.keep),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _CullCard extends ConsumerWidget {
  const _CullCard({super.key, required this.result, this.drag = Offset.zero});

  final ResultImage result;
  final Offset drag;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final l = context.l10n;
    final full =
        result.bytes ?? ref.watch(galleryImageProvider(result.id)).value;
    final cacheW =
        (MediaQuery.sizeOf(context).width *
                MediaQuery.devicePixelRatioOf(context))
            .round()
            .clamp(512, 1600);
    final leftRatio = (-drag.dx / 96).clamp(0.0, 1.0);
    final rightRatio = (drag.dx / 96).clamp(0.0, 1.0);
    final upRatio = drag.dy < 0 && drag.dy.abs() > drag.dx.abs()
        ? (-drag.dy / 92).clamp(0.0, 1.0)
        : 0.0;

    return Lifted(
      radius: BorderRadius.circular(22),
      child: Material(
        color: context.raisedFill(scheme.surfaceContainerLow),
        borderRadius: BorderRadius.circular(22),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (full != null)
              Image.memory(
                full,
                fit: BoxFit.contain,
                cacheWidth: cacheW,
                gaplessPlayback: false,
              )
            else
              Center(
                child: ResultThumb(
                  result: result,
                  width: 320,
                  height: 320,
                  radius: 16,
                ),
              ),
            // 底部轻量分辨率/时间信息
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.transparent,
                      Colors.black.withValues(alpha: .52),
                    ],
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 28, 16, 12),
                  child: Row(
                    children: [
                      if (result.badge != ResultBadge.none) ...[
                        ResultBadgeChip(badge: result.badge),
                        const SizedBox(width: 8),
                      ],
                      if (result.width > 0 && result.height > 0)
                        Text(
                          '${result.width} × ${result.height}',
                          style: mono(
                            context,
                            size: 11,
                            color: Colors.white.withValues(alpha: .9),
                          ),
                        ),
                      const Spacer(),
                      if (galleryTimeBadge(result.createdAt) case final t
                          when t.isNotEmpty)
                        Text(
                          t,
                          style: mono(
                            context,
                            size: 11,
                            color: Colors.white.withValues(alpha: .85),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            // 滑动方向语义浮标
            if (leftRatio > 0.15)
              Positioned(
                top: 22,
                right: 22,
                child: Opacity(
                  opacity: leftRatio,
                  child: _SwipeStamp(
                    label: l.cullDiscard,
                    icon: Icons.delete_outline,
                    bg: scheme.error,
                    fg: scheme.onError,
                  ),
                ),
              ),
            if (rightRatio > 0.15)
              Positioned(
                top: 22,
                left: 22,
                child: Opacity(
                  opacity: rightRatio,
                  child: _SwipeStamp(
                    label: l.cullKeep,
                    icon: Icons.check,
                    bg: scheme.primary,
                    fg: scheme.onPrimary,
                  ),
                ),
              ),
            if (upRatio > 0.15)
              Positioned(
                bottom: 56,
                left: 0,
                right: 0,
                child: Center(
                  child: Opacity(
                    opacity: upRatio,
                    child: _SwipeStamp(
                      label: l.favoriteAction,
                      icon: Icons.favorite,
                      bg: scheme.tertiary,
                      fg: scheme.onTertiary,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SwipeStamp extends StatelessWidget {
  const _SwipeStamp({
    required this.label,
    required this.icon,
    required this.bg,
    required this.fg,
  });

  final String label;
  final IconData icon;
  final Color bg;
  final Color fg;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
    decoration: BoxDecoration(
      color: bg,
      borderRadius: BorderRadius.circular(99),
      boxShadow: [
        BoxShadow(
          color: Colors.black.withValues(alpha: .25),
          blurRadius: 12,
          offset: const Offset(0, 4),
        ),
      ],
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 18, color: fg),
        const SizedBox(width: 6),
        Text(
          label,
          style: context.texts.labelLarge!.copyWith(
            color: fg,
            fontWeight: FontWeight.w700,
          ),
        ),
      ],
    ),
  );
}

class _CullActionBtn extends StatelessWidget {
  const _CullActionBtn({
    required this.icon,
    required this.label,
    required this.bg,
    required this.fg,
    required this.size,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color bg;
  final Color fg;
  final double size;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    return Opacity(
      opacity: enabled ? 1 : .42,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Lifted(
            enabled: bg == context.pageControlFill,
            child: Material(
              color: bg,
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: onTap,
                child: SizedBox(
                  width: size,
                  height: size,
                  child: Icon(icon, size: size * .44, color: fg),
                ),
              ),
            ),
          ),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.only(top: 5, left: 4, right: 4),
              child: Text(
                label,
                style: context.texts.labelSmall!.copyWith(
                  color: context.scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DoneSummary extends StatelessWidget {
  const _DoneSummary({
    required this.kept,
    required this.trashed,
    required this.canUndo,
    required this.onUndo,
    required this.onDone,
  });

  final int kept;
  final int trashed;
  final bool canUndo;
  final VoidCallback onUndo;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l = context.l10n;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.check_circle_outline, size: 52, color: scheme.primary),
            const SizedBox(height: 12),
            Text(
              l.cullDoneTitle,
              style: context.texts.titleMedium!.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              l.cullSummary(kept, trashed),
              style: context.texts.bodyMedium!.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 22),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (canUndo) ...[
                  OutlinedButton.icon(
                    onPressed: onUndo,
                    icon: const Icon(Icons.undo, size: 18),
                    label: Text(l.undo),
                  ),
                  const SizedBox(width: 12),
                ],
                FilledButton(onPressed: onDone, child: Text(l.done)),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 演变链 / 连抽堆 检视与选优面板:
/// - 演变链:大图预览 + 底部版本条,默认选终稿,一键「只留此版，清理其余 N 张」。
/// - 连抽堆:双列选优网格,勾选想留的 1~N 张,一键「只留所选，清理其余 N 张」或直接跳快筛。
Future<void> showGalleryStackSheet(
  BuildContext context, {
  required GalleryItemStack stack,
  required void Function(String id) onOpenCanvas,
  String? targetAlbumId,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  builder: (_) => _GalleryStackSheet(
    stack: stack,
    onOpenCanvas: onOpenCanvas,
    targetAlbumId: targetAlbumId,
  ),
);

class _GalleryStackSheet extends ConsumerStatefulWidget {
  const _GalleryStackSheet({
    required this.stack,
    required this.onOpenCanvas,
    this.targetAlbumId,
  });

  final GalleryItemStack stack;
  final void Function(String id) onOpenCanvas;
  final String? targetAlbumId;

  @override
  ConsumerState<_GalleryStackSheet> createState() => _GalleryStackSheetState();
}

class _GalleryStackSheetState extends ConsumerState<_GalleryStackSheet> {
  late final List<String> _itemIds = [for (final r in widget.stack.items) r.id];
  late String _focusedId = widget.stack.lead.id;
  late final Set<String> _keep = {widget.stack.lead.id};
  bool _closing = false;

  bool get _isLineage => widget.stack.kind == StackKind.lineage;

  bool _tryPop() {
    if (_closing || !(ModalRoute.of(context)?.isCurrent ?? false)) return false;
    _closing = true;
    Navigator.of(context).pop();
    return true;
  }

  void _openInCanvas(String id) {
    if (!_tryPop()) return;
    widget.onOpenCanvas(id);
  }

  void _cleanOthers(List<ResultImage> liveItems) {
    final liveIds = {for (final r in liveItems) r.id};
    final keep = _keep.intersection(liveIds);
    if (keep.isEmpty) return;
    final drop = [
      for (final r in liveItems)
        if (!keep.contains(r.id)) r.id,
    ];
    if (drop.isEmpty) return;
    if (!_tryPop()) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final gallery = ref.read(galleryProvider.notifier);
    final stagedBefore = [
      for (final r in liveItems)
        if (keep.contains(r.id) && r.staged) r.id,
    ];
    gallery.markKept(keep);
    gallery.deleteResults(drop);
    hintSnack(
      context,
      context.l10n.cleanedDraftsN(drop.length),
      icon: Icons.cleaning_services_outlined,
      actionLabel: context.l10n.undo,
      onAction: () {
        gallery.restoreTrash(drop);
        final albums = container.read(albumsProvider);
        final revertStaged = [
          for (final id in stagedBefore)
            if (albums.ofImage(id).isEmpty) id,
        ];
        if (revertStaged.isNotEmpty) gallery.setStaged(revertStaged, true);
      },
    );
  }

  Future<void> _openCull(List<ResultImage> liveItems) async {
    final nav = Navigator.of(context);
    final title = _isLineage
        ? context.l10n.lineageTitle
        : context.l10n.burstTitle;
    if (!_tryPop()) return;
    await showGalleryCullPage(
      nav.context,
      imageIds: [for (final r in liveItems) r.id],
      title: title,
      targetAlbumId: widget.targetAlbumId,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l = context.l10n;
    final all = ref.watch(galleryProvider.select((s) => s.results));
    final byId = {for (final r in all) r.id: r};
    final live = [for (final id in _itemIds) ?byId[id]];
    if (live.isEmpty) {
      if (!_closing) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _tryPop();
        });
      }
      return const SizedBox.shrink();
    }
    if (!byId.containsKey(_focusedId)) _focusedId = live.first.id;
    _keep.removeWhere((id) => !byId.containsKey(id));
    final focused = byId[_focusedId]!;
    final dropCount = live.length - _keep.length;
    final title = _isLineage ? l.lineageTitle : l.burstTitle;

    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .88,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 顶栏
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 12, 8),
            child: Row(
              children: [
                Expanded(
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
                        _isLineage
                            ? l.versionsN(live.length)
                            : l.imagesN(live.length),
                        style: context.texts.bodySmall!.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                TextButton.icon(
                  onPressed: () => _openCull(live),
                  icon: const Icon(Icons.swipe_outlined, size: 17),
                  label: Text(l.quickCull),
                ),
              ],
            ),
          ),
          // 内容主体
          if (_isLineage)
            Flexible(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                      child: AspectRatio(
                        aspectRatio: 1,
                        child: _PreviewBox(result: focused),
                      ),
                    ),
                  ),
                  SizedBox(
                    height: 92,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      itemCount: live.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 8),
                      itemBuilder: (context, i) {
                        final r = live[i];
                        final active = r.id == _focusedId;
                        final kept = _keep.contains(r.id);
                        return GestureDetector(
                          onTap: () => setState(() {
                            _focusedId = r.id;
                            if (_keep.length <= 1) {
                              _keep
                                ..clear()
                                ..add(r.id);
                            }
                          }),
                          child: SizedBox(
                            width: 78,
                            child: Column(
                              children: [
                                Expanded(
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      AnimatedContainer(
                                        duration: Motion.fast,
                                        decoration: BoxDecoration(
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                          border: Border.all(
                                            color: active
                                                ? scheme.primary
                                                : Colors.transparent,
                                            width: 2.5,
                                          ),
                                        ),
                                        padding: const EdgeInsets.all(2),
                                        child: ResultThumb(
                                          result: r,
                                          width: 72,
                                          height: 72,
                                          radius: 9,
                                        ),
                                      ),
                                      Positioned(
                                        right: 4,
                                        top: 4,
                                        child: GestureDetector(
                                          onTap: () => setState(() {
                                            if (!_keep.remove(r.id)) {
                                              _keep.add(r.id);
                                            }
                                          }),
                                          child: _CheckDot(picked: kept),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  r.badge.label ?? 'v${live.length - i}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: context.texts.labelSmall!.copyWith(
                                    color: active
                                        ? scheme.primary
                                        : scheme.onSurfaceVariant,
                                    fontWeight: active
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                  ),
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
            )
          else
            Flexible(
              child: GridView.builder(
                shrinkWrap: live.length <= 24,
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 2,
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childAspectRatio: 0.82,
                ),
                itemCount: live.length,
                itemBuilder: (context, i) {
                  final r = live[i];
                  final kept = _keep.contains(r.id);
                  return GestureDetector(
                    onTap: () => setState(() {
                      _focusedId = r.id;
                      if (!_keep.remove(r.id)) _keep.add(r.id);
                    }),
                    onLongPress: () => _openInCanvas(r.id),
                    child: AnimatedContainer(
                      duration: Motion.fast,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: kept ? scheme.primary : Colors.transparent,
                          width: 2.5,
                        ),
                      ),
                      padding: const EdgeInsets.all(2),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          LayoutBuilder(
                            builder: (_, c) => ResultThumb(
                              result: r,
                              width: c.maxWidth,
                              height: c.maxHeight,
                              radius: 11,
                            ),
                          ),
                          Positioned(
                            left: 6,
                            top: 6,
                            child: _CheckDot(picked: kept),
                          ),
                          Positioned(
                            right: 6,
                            bottom: 6,
                            child: Material(
                              color: Colors.black.withValues(alpha: .48),
                              shape: const CircleBorder(),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                onTap: () => _openInCanvas(r.id),
                                child: const SizedBox(
                                  width: 28,
                                  height: 28,
                                  child: Icon(
                                    Icons.open_in_new,
                                    size: 14,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          // 底部操作栏
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              child: Row(
                children: [
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 44),
                    ),
                    onPressed: () => _openInCanvas(focused.id),
                    child: Text(l.viewInCanvas),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 44),
                      ),
                      onPressed: _keep.isNotEmpty && dropCount > 0
                          ? () => _cleanOthers(live)
                          : null,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          _keep.length == 1
                              ? l.keepOnlyThis(dropCount)
                              : l.keepOnlyPicked(dropCount),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PreviewBox extends ConsumerWidget {
  const _PreviewBox({required this.result});

  final ResultImage result;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final full =
        result.bytes ?? ref.watch(galleryImageProvider(result.id)).value;
    final cacheW =
        (MediaQuery.sizeOf(context).width *
                MediaQuery.devicePixelRatioOf(context))
            .round()
            .clamp(512, 1600);
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: ColoredBox(
        color: context.scheme.surfaceContainerHighest,
        child: full != null
            ? Image.memory(
                full,
                fit: BoxFit.contain,
                cacheWidth: cacheW,
                gaplessPlayback: true,
              )
            : Center(
                child: ResultThumb(
                  result: result,
                  width: 260,
                  height: 260,
                  radius: 12,
                ),
              ),
      ),
    );
  }
}

class _CheckDot extends StatelessWidget {
  const _CheckDot({required this.picked});

  final bool picked;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: picked ? scheme.primary : Colors.black.withValues(alpha: .35),
        border: picked
            ? null
            : Border.all(color: Colors.white.withValues(alpha: .9), width: 1.5),
      ),
      child: picked
          ? Icon(Icons.check, size: 14, color: scheme.onPrimary)
          : null,
    );
  }
}
