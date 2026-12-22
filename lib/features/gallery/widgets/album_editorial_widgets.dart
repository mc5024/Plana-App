import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/store/app_stores.dart';
import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../l10n/l10n.dart';
import '../models.dart';
import 'result_thumb.dart';

/// 方案 A 相册首页顶部通栏「全部相册」三图拼画 Hero 卡。
class AllPhotosHeroCard extends StatelessWidget {
  const AllPhotosHeroCard({
    super.key,
    required this.label,
    required this.count,
    required this.covers,
    required this.onTap,
    this.onLongPress,
  });

  final String label;
  final int count;

  /// 最多取前 3 张拼成左主右二画幅;不足时自动退化为双图/单图/空占位。
  final List<ResultImage> covers;
  final VoidCallback? onTap;
  final void Function(Rect from)? onLongPress;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final radius = BorderRadius.circular(22);

    void fireLongPress() {
      final cb = onLongPress;
      if (cb == null) return;
      final box = context.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) return;
      cb(box.localToGlobal(Offset.zero) & box.size);
    }

    return Lifted(
      radius: radius,
      child: Material(
        color: context.raisedFill(scheme.surfaceContainerLow),
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress == null ? null : fireLongPress,
          child: SizedBox(
            height: 176,
            child: Stack(
              fit: StackFit.expand,
              children: [
                _HeroCollage(covers: covers),
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: const [0.3, 1.0],
                      colors: [
                        Colors.transparent,
                        Colors.black.withValues(
                          alpha: covers.isEmpty ? .18 : .76,
                        ),
                      ],
                    ),
                  ),
                ),
                Positioned(
                  left: 16,
                  right: 14,
                  bottom: 13,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.texts.titleLarge!.copyWith(
                                fontSize: 19,
                                fontWeight: FontWeight.w800,
                                color: covers.isEmpty
                                    ? scheme.onSurface
                                    : Colors.white,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              context.l10n.worksN(count),
                              style: context.texts.bodySmall!.copyWith(
                                color: covers.isEmpty
                                    ? scheme.onSurfaceVariant
                                    : Colors.white.withValues(alpha: .84),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: covers.isEmpty
                              ? scheme.surfaceContainerHigh
                              : Colors.black.withValues(alpha: .42),
                          border: covers.isEmpty
                              ? null
                              : Border.all(
                                  color: Colors.white.withValues(alpha: .18),
                                ),
                        ),
                        child: Icon(
                          Icons.chevron_right,
                          size: 18,
                          color: covers.isEmpty
                              ? scheme.onSurfaceVariant
                              : Colors.white,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _HeroCollage extends StatelessWidget {
  const _HeroCollage({required this.covers});

  final List<ResultImage> covers;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    if (covers.isEmpty) {
      return ColoredBox(
        color: scheme.surfaceContainerHighest,
        child: Center(
          child: Icon(
            Icons.photo_library_outlined,
            size: 42,
            color: scheme.onSurfaceVariant.withValues(alpha: .55),
          ),
        ),
      );
    }
    return LayoutBuilder(
      builder: (_, c) {
        final w = c.maxWidth;
        final h = c.maxHeight;
        if (covers.length == 1) {
          return ResultThumb(result: covers[0], width: w, height: h, radius: 0);
        }
        if (covers.length == 2) {
          final half = (w - 2) / 2;
          return Row(
            children: [
              ResultThumb(result: covers[0], width: half, height: h, radius: 0),
              const SizedBox(width: 2),
              ResultThumb(result: covers[1], width: half, height: h, radius: 0),
            ],
          );
        }
        final leftW = (w - 2) * 0.62;
        final rightW = w - 2 - leftW;
        final subH = (h - 2) / 2;
        return Row(
          children: [
            ResultThumb(result: covers[0], width: leftW, height: h, radius: 0),
            const SizedBox(width: 2),
            Column(
              children: [
                ResultThumb(
                  result: covers[1],
                  width: rightW,
                  height: subH,
                  radius: 0,
                ),
                const SizedBox(height: 2),
                ResultThumb(
                  result: covers[2],
                  width: rightW,
                  height: subH,
                  radius: 0,
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

/// 方案 A 双入口轻量药丸条(收藏 + 回收站)。
class QuickFixedRow extends StatelessWidget {
  const QuickFixedRow({
    super.key,
    required this.favoritesLabel,
    required this.favoritesCount,
    required this.onTapFavorites,
    this.onLongPressFavorites,
    this.trashLabel,
    this.trashCount = 0,
    this.onTapTrash,
    this.onLongPressTrash,
  });

  final String favoritesLabel;
  final int favoritesCount;
  final VoidCallback? onTapFavorites;
  final void Function(Rect from)? onLongPressFavorites;

  final String? trashLabel;
  final int trashCount;
  final VoidCallback? onTapTrash;
  final void Function(Rect from)? onLongPressTrash;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Row(
      children: [
        Expanded(
          child: _QuickPill(
            icon: Icons.favorite_border,
            iconBg: scheme.primary.withValues(alpha: .12),
            iconColor: scheme.primary,
            label: favoritesLabel,
            count: favoritesCount,
            onTap: onTapFavorites,
            onLongPress: onLongPressFavorites,
          ),
        ),
        if (trashLabel != null) ...[
          const SizedBox(width: 6),
          Expanded(
            child: _QuickPill(
              icon: Icons.delete_outline,
              iconBg: scheme.surfaceContainerHigh,
              iconColor: scheme.onSurfaceVariant,
              label: trashLabel!,
              count: trashCount,
              onTap: onTapTrash,
              onLongPress: onLongPressTrash,
            ),
          ),
        ],
      ],
    );
  }
}

class _QuickPill extends StatelessWidget {
  const _QuickPill({
    required this.icon,
    required this.iconBg,
    required this.iconColor,
    required this.label,
    this.count,
    this.trailing,
    required this.onTap,
    this.onLongPress,
  });

  final IconData icon;
  final Color iconBg;
  final Color iconColor;
  final String label;
  final int? count;
  final Widget? trailing;
  final VoidCallback? onTap;
  final void Function(Rect from)? onLongPress;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final radius = BorderRadius.circular(16);

    void fireLongPress() {
      final cb = onLongPress;
      if (cb == null) return;
      final box = context.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) return;
      cb(box.localToGlobal(Offset.zero) & box.size);
    }

    return Lifted(
      radius: radius,
      child: Material(
        color: context.raisedFill(scheme.surfaceContainerLow),
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress == null ? null : fireLongPress,
          child: SizedBox(
            height: 52,
            child: Padding(
              padding: EdgeInsets.fromLTRB(12, 0, trailing != null ? 9 : 12, 0),
              child: Row(
                children: [
                  Container(
                    width: 30,
                    height: 30,
                    decoration: BoxDecoration(
                      color: iconBg,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(icon, size: 17, color: iconColor),
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.texts.bodyMedium!.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (trailing != null) ...[
                    const SizedBox(width: 4),
                    trailing!,
                  ] else if (count != null) ...[
                    const SizedBox(width: 6),
                    Text(
                      context.l10n.imagesN(count!),
                      style: context.texts.bodySmall!.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 相册首页第二排双快捷药丸(暂存 + 已保存);暂存有图时以「快筛」按钮替代张数显示。
class StagingSavedRow extends StatelessWidget {
  const StagingSavedRow({
    super.key,
    this.stagingLabel,
    this.stagingCount = 0,
    this.onTapStaging,
    this.onStartCull,
    this.onLongPressStaging,
    required this.savedLabel,
    required this.savedCount,
    required this.onTapSaved,
  });

  final String? stagingLabel;
  final int stagingCount;
  final VoidCallback? onTapStaging;
  final VoidCallback? onStartCull;
  final void Function(Rect from)? onLongPressStaging;

  final String savedLabel;
  final int savedCount;
  final VoidCallback? onTapSaved;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final showCull = stagingCount > 0 && onStartCull != null;
    return Row(
      children: [
        if (stagingLabel != null) ...[
          Expanded(
            child: _QuickPill(
              icon: Icons.inbox_outlined,
              iconBg: scheme.primary.withValues(alpha: .12),
              iconColor: scheme.primary,
              label: stagingLabel!,
              count: showCull ? null : stagingCount,
              trailing: showCull
                  ? IconButton.filledTonal(
                      style: IconButton.styleFrom(
                        fixedSize: const Size(34, 34),
                        minimumSize: const Size(34, 34),
                        padding: EdgeInsets.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      tooltip: context.l10n.quickCull,
                      onPressed: onTapStaging == null ? null : onStartCull,
                      icon: const Icon(Icons.swipe_outlined, size: 18),
                    )
                  : null,
              onTap: onTapStaging,
              onLongPress: onLongPressStaging,
            ),
          ),
          const SizedBox(width: 6),
        ],
        Expanded(
          child: _QuickPill(
            icon: Icons.download_done,
            iconBg: FixedSemantic.ok.withValues(alpha: .14),
            iconColor: FixedSemantic.ok,
            label: savedLabel,
            count: savedCount,
            onTap: onTapSaved,
          ),
        ),
      ],
    );
  }
}

/// 方案 A 竖版海报相册卡:全出血封面 + 底部渐隐叠印标题与张数,横滑卷轴与展开网格共用。
class EditorialPosterCard extends StatelessWidget {
  const EditorialPosterCard({
    super.key,
    required this.label,
    required this.count,
    required this.cover,
    required this.selecting,
    required this.picked,
    required this.onTap,
    this.onLongPress,
  });

  final String label;
  final int count;
  final ResultImage? cover;
  final bool selecting;
  final bool picked;
  final VoidCallback onTap;
  final void Function(Rect from)? onLongPress;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final radius = BorderRadius.circular(18);

    void fireLongPress() {
      final cb = onLongPress;
      if (cb == null) return;
      final box = context.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) return;
      cb(box.localToGlobal(Offset.zero) & box.size);
    }

    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress == null ? null : fireLongPress,
      behavior: HitTestBehavior.opaque,
      child: AnimatedContainer(
        duration: Motion.fast,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: picked ? scheme.primary : Colors.transparent,
            width: 2.5,
          ),
        ),
        padding: EdgeInsets.all(selecting ? 1.5 : 0),
        child: Lifted(
          radius: radius,
          enabled: !picked,
          child: ClipRRect(
            borderRadius: radius,
            child: LayoutBuilder(
              builder: (_, c) => Stack(
                fit: StackFit.expand,
                children: [
                  if (cover == null)
                    ColoredBox(
                      color: scheme.surfaceContainerHighest,
                      child: Center(
                        child: Icon(
                          Icons.photo_library_outlined,
                          size: 36,
                          color: scheme.onSurfaceVariant.withValues(alpha: .55),
                        ),
                      ),
                    )
                  else
                    ResultThumb(
                      result: cover!,
                      width: c.maxWidth,
                      height: c.maxHeight,
                      radius: 0,
                    ),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: const [0.46, 1.0],
                        colors: [
                          Colors.transparent,
                          Colors.black.withValues(
                            alpha: cover == null ? .2 : .8,
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (selecting)
                    Positioned(
                      left: 8,
                      top: 8,
                      child: Container(
                        width: 22,
                        height: 22,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: picked
                              ? scheme.primary
                              : Colors.black.withValues(alpha: .35),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: .9),
                            width: 1.5,
                          ),
                        ),
                        child: picked
                            ? Icon(
                                Icons.check,
                                size: 14,
                                color: scheme.onPrimary,
                              )
                            : null,
                      ),
                    ),
                  Positioned(
                    left: 11,
                    right: 10,
                    bottom: 10,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.texts.bodyMedium!.copyWith(
                            fontWeight: FontWeight.w700,
                            color: cover == null
                                ? scheme.onSurface
                                : Colors.white,
                          ),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          context.l10n.imagesN(count),
                          maxLines: 1,
                          style: context.texts.labelSmall!.copyWith(
                            color: cover == null
                                ? scheme.onSurfaceVariant
                                : Colors.white.withValues(alpha: .82),
                          ),
                        ),
                      ],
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

/// 方案 A 相册内页顶部的可折叠封面氛围沉浸头(与悬浮顶栏、筛选条组成固定 SliverPersistentHeader)。
class AlbumAtmosphereHeader extends ConsumerWidget {
  const AlbumAtmosphereHeader({
    super.key,
    required this.cover,
    required this.title,
    required this.subtitle,
    required this.collapseT,
    required this.topBar,
  });

  final ResultImage cover;
  final String title;
  final String subtitle;

  /// 0 = 完全展开(展示封面与大标题), 1 = 收起到常规顶栏高度。
  final double collapseT;
  final Widget topBar;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final bytes = cover.bytes;
    final ImageProvider image = bytes != null
        ? ResizeImage(MemoryImage(bytes), width: 512)
        : GalleryThumbImage(cover.id, ref.watch(appStoresProvider).gallery);
    final fade = collapseT.clamp(0.0, 1.0);
    final bigTitleOpacity = (1 - collapseT * 2).clamp(0.0, 1.0);
    return ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: scheme.surface),
          if (fade < 0.99) ...[
            Image(
              image: image,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) =>
                  ColoredBox(color: scheme.surfaceContainerHighest),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: const [0.0, 0.45, 0.82, 1.0],
                  colors: [
                    Colors.black.withValues(alpha: .46),
                    Colors.black.withValues(alpha: .16),
                    scheme.surface.withValues(alpha: .88),
                    scheme.surface,
                  ],
                ),
              ),
            ),
            if (fade > 0.01)
              ColoredBox(color: scheme.surface.withValues(alpha: fade)),
          ],
          if (bigTitleOpacity > 0.01)
            Positioned(
              left: 16,
              right: 16,
              bottom: 6,
              child: Opacity(
                opacity: bigTitleOpacity,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.headlineSmall!.copyWith(
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                          color: scheme.onSurface,
                          letterSpacing: -.3,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      subtitle,
                      style: context.texts.bodySmall!.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Positioned(top: 0, left: 0, right: 0, child: topBar),
        ],
      ),
    );
  }
}
