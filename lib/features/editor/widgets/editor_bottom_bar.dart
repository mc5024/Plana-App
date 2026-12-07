import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/theme/editor_theme.dart';
import '../../../core/ui/expressive/thumb_stretch.dart';
import '../../../core/util/haptics.dart';
import '../../generate/widgets/common.dart' show hintSnack, measureText;
import '../data/suggestions.dart' show countOf, formatCount, translationOf;
import '../data/tag_favorites.dart';
import '../editor_state.dart';
import 'completion_bar.dart'
    show DockTagChip, kCompletionRowGap, kCompletionRowH;
import '../../../l10n/l10n.dart';

/// 底栏控件的统一高度:正/负滑块、展开钮、右侧操作胶囊共用一个数。
/// 高度钉死,系统字号放大时各控件不会各长各的。
const double _kBarH = 36;

/// 标红模式的待处理提示。删除仍由页面按完整 tag 执行，
/// 这里只呈现命中数和明确的一键操作。
class PromptBlacklistBar extends StatelessWidget {
  const PromptBlacklistBar({
    super.key,
    required this.count,
    required this.onDeleteAll,
  });

  final int count;
  final VoidCallback onDeleteAll;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Material(
      color: scheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
        child: Row(
          children: [
            Icon(Icons.warning_amber_rounded, size: 20, color: scheme.error),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '发现 $count 个黑名单标签',
                style: context.texts.bodyMedium!.copyWith(
                  color: scheme.onErrorContainer,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            TextButton.icon(
              onPressed: onDeleteAll,
              icon: const Icon(Icons.delete_sweep_outlined, size: 19),
              label: const Text('全部删除'),
              style: TextButton.styleFrom(foregroundColor: scheme.error),
            ),
          ],
        ),
      ),
    );
  }
}

/// 正文里有 SD 写法(开了换行开关时也包括换行)的提示:一键整串转成 NAI。
/// 检测与转换是同一个函数(`convertSdPrompt`),提示条在 = 转换真有改动。
class SdConvertBar extends StatelessWidget {
  const SdConvertBar({
    super.key,
    required this.sdCount,
    required this.newlineCount,
    required this.onConvert,
  });

  final int sdCount;
  final int newlineCount;
  final VoidCallback onConvert;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final label = sdCount > 0 && newlineCount > 0
        ? '检测到 $sdCount 处 SD 写法、$newlineCount 处换行'
        : sdCount > 0
        ? '检测到 $sdCount 处 SD 写法'
        : '检测到 $newlineCount 处换行';
    return Material(
      color: scheme.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
        child: Row(
          children: [
            Icon(Icons.swap_horiz, size: 20, color: scheme.tertiary),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: context.texts.bodyMedium!.copyWith(
                  color: scheme.onTertiaryContainer,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            TextButton.icon(
              onPressed: onConvert,
              icon: const Icon(Icons.auto_fix_high, size: 19),
              label: const Text('一键转为 NAI'),
              style: TextButton.styleFrom(foregroundColor: scheme.tertiary),
            ),
          ],
        ),
      ),
    );
  }
}

/// 编辑器底栏:正/负 tab(左)+ 展开钮(中)+ 显示形态切换、撤销(右)。
/// 左右两条胶囊等宽、同底色、同字号,展开钮落在正中;展开钮在栏上方拉出
/// 收藏托盘。
class EditorBottomBar extends ConsumerWidget {
  const EditorBottomBar({
    super.key,
    required this.onToggleMode,
    required this.chipMode,
    required this.trayOpen,
    this.mergeTop = false,
    this.hideTopEdge = false,
    required this.onToggleTray,
    required this.onInsertFavorite,
  });

  /// 正文形态切换:注音富文本 ⇄ 芯片流。选择记在编辑器设置里。
  final VoidCallback onToggleMode;
  final bool chipMode;

  /// 收藏托盘是否展开。状态放在页面上:返回键要先收托盘。
  final bool trayOpen;

  /// 上方紧贴补全条时去掉顶边分隔线、用同行距衔接,合开时连成三行。
  final bool mergeTop;

  /// 上方紧贴同底色精简栏时隐藏底栏顶边发丝线(收藏托盘展开时仍由托盘自描顶边)。
  final bool hideTopEdge;

  final VoidCallback onToggleTray;

  /// 托盘里点了一枚收藏:插进正文。
  final void Function(String tag) onInsertFavorite;

  /// 长按收藏 = 移出收藏,提示里可撤销。
  void _removeFavorite(BuildContext context, WidgetRef ref, String tag) {
    Haptics.medium();
    final favs = ref.read(tagFavoritesProvider.notifier);
    final at = favs.remove(tag);
    if (at < 0) return;
    hintSnack(
      context,
      context.l10n.unfavorited(tag),
      icon: Icons.star_outline_rounded,
      actionLabel: context.l10n.undo,
      onAction: () => favs.restore(tag, at),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final (activePositive, canUndo) = ref.watch(
      editorProvider.select((s) => (s.activePositive, s.canUndo)),
    );
    final notifier = ref.read(editorProvider.notifier);
    final favs = ref.watch(tagFavoritesProvider);

    // 浮卡样式下仅在无补全且托盘关闭时描底栏顶边;托盘展开时由托盘自身描顶边,
    // 紧贴补全条(mergeTop)时两侧皆不描线,让补全与收藏连成同一块面板。
    final barEdge = !mergeTop && !hideTopEdge && !trayOpen
        ? context.skin.edge
        : null;
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: barEdge == null
          ? const BoxDecoration()
          : BoxDecoration(border: Border(top: BorderSide(color: barEdge))),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 托盘:贴顶对齐 + 裁切,展开时从底栏后面升上来
          ClipRect(
            child: AnimatedAlign(
              duration: Motion.fast,
              curve: Motion.standard,
              alignment: Alignment.topCenter,
              heightFactor: trayOpen ? 1 : 0,
              child: Material(
                color: context.editorDock,
                shape: mergeTop
                    ? null
                    : Border(top: BorderSide(color: context.editorDockLine)),
                child: Padding(
                  // 底边借用下方底栏顶部 6dp 内边距,与补全条对齐
                  padding: EdgeInsets.only(
                    top: mergeTop ? kCompletionRowGap : 6,
                  ),
                  child: SizedBox(
                    width: double.infinity,
                    height: kCompletionRowH,
                    child: favs.isEmpty
                        ? Center(
                            child: Text(
                              context.l10n.noFavorites,
                              style: context.texts.labelMedium!.copyWith(
                                color: scheme.outline,
                              ),
                            ),
                          )
                        : ListView.separated(
                            scrollDirection: Axis.horizontal,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            itemCount: favs.length,
                            separatorBuilder: (_, _) =>
                                const SizedBox(width: 6),
                            itemBuilder: (context, i) {
                              final tag = favs[i];
                              final cnt = countOf(tag);
                              return DockTagChip(
                                icon: Icons.star_rounded,
                                iconColor: scheme.primary,
                                iconSize: 12,
                                title: tag,
                                count: cnt != null ? formatCount(cnt) : null,
                                subtitle: translationOf(tag),
                                onTap: () => onInsertFavorite(tag),
                                onLongPress: () =>
                                    _removeFavorite(context, ref, tag),
                              );
                            },
                          ),
                  ),
                ),
              ),
            ),
          ),
          Material(
            color: context.raisedFill(scheme.surface),
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: _PosNegToggle(
                        positive: activePositive,
                        onChanged: notifier.setActivePositive,
                      ),
                    ),
                    const SizedBox(width: 12),
                    _TrayButton(open: trayOpen, onTap: onToggleTray),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Material(
                        color: scheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(_kBarH / 2),
                        clipBehavior: Clip.antiAlias,
                        child: SizedBox(
                          height: _kBarH,
                          child: Row(
                            children: [
                              // 文案/图标报的是**切过去**的那一头(和 web 那颗
                              // Grid/AlignLeft 同款语义),所以不做选中高亮 ——
                              // 高亮加文案会互相打架。
                              Expanded(
                                child: _GroupAction(
                                  icon: chipMode
                                      ? Icons.notes_rounded
                                      : Icons.grid_view_rounded,
                                  label: chipMode
                                      ? context.l10n.modeText
                                      : context.l10n.modeChips,
                                  enabled: true,
                                  onTap: onToggleMode,
                                ),
                              ),
                              SizedBox(
                                width: 1,
                                height: 16,
                                child: ColoredBox(color: scheme.outlineVariant),
                              ),
                              Expanded(
                                child: _GroupAction(
                                  icon: Icons.undo,
                                  label: context.l10n.undo,
                                  enabled: canUndo,
                                  onTap: notifier.undo,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 展开钮:圆形,展开时 + 转成 ×。
class _TrayButton extends StatelessWidget {
  const _TrayButton({required this.open, required this.onTap});

  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Tooltip(
      message: open ? context.l10n.collapse : context.l10n.expand,
      child: Material(
        color: open ? context.selectedFill : scheme.surfaceContainerHighest,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox.square(
            dimension: _kBarH,
            child: AnimatedRotation(
              turns: open ? 1 / 8 : 0,
              duration: Motion.fast,
              curve: Motion.standard,
              child: Icon(
                Icons.add_rounded,
                size: 22,
                color: open ? context.onSelectedFill : scheme.onSurface,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 右侧胶囊里的一颗操作钮:图标 + 文案,禁用置灰(形态切换 / 撤销共用)。
/// 图标与字号同左侧滑块的分段;放不下时整体缩小。
class _GroupAction extends StatelessWidget {
  const _GroupAction({
    required this.icon,
    required this.label,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final fg = enabled ? scheme.onSurface : scheme.outlineVariant;
    return InkWell(
      onTap: enabled ? onTap : null,
      child: SizedBox(
        height: _kBarH,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 14, color: fg),
                const SizedBox(width: 5),
                Text(
                  label,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: fg,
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

/// 正面 / 负面 切换 —— 滑块分段:激活段填充语义色(正面金 / 负面红)并滑动过渡。
/// 宽度由底栏分配,两段各占一半。
class _PosNegToggle extends StatelessWidget {
  const _PosNegToggle({required this.positive, required this.onChanged});

  final bool positive;
  final ValueChanged<bool> onChanged;

  static const double _h = _kBarH;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final thumbColor = positive ? scheme.primary : scheme.error;
    final onThumb = positive ? scheme.onPrimary : scheme.onError;

    final l = context.l10n;
    return LayoutBuilder(
      builder: (context, c) {
        // 两段都放得下「图标 + 粗体文案」才带图标
        final room = (c.maxWidth - 6) / 2 - 8 - 19;
        const bold = TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700);
        final icons = [
          l.positiveShort,
          l.negativeShort,
        ].every((t) => measureText(context, t, bold) <= room);
        return _box(context, thumbColor, onThumb, icons);
      },
    );
  }

  Widget _box(
    BuildContext context,
    Color thumbColor,
    Color onThumb,
    bool icons,
  ) {
    final scheme = context.scheme;
    return Container(
      height: _h,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(_h / 2),
      ),
      child: Stack(
        children: [
          // 滑块:填充当前语义色,左右滑动。M3 Expressive:位置走空间弹簧,
          // 走在两段之间时略微拉长、到位缩回(和其它滑块分段同一个手感)
          Positioned.fill(
            child: TweenAnimationBuilder<double>(
              tween: Tween(end: positive ? 0 : 1),
              duration: Motion.reduced(context) ? Duration.zero : Motion.medium,
              curve: Motion.spatial,
              builder: (context, t, thumb) => LayoutBuilder(
                builder: (context, c) {
                  final segW = c.maxWidth / 2;
                  final stretch = segW * .22 * thumbStretch(t.clamp(0.0, 1.0));
                  return Stack(
                    children: [
                      Positioned(
                        left: t * segW - stretch / 2,
                        width: segW + stretch,
                        top: 0,
                        bottom: 0,
                        child: thumb!,
                      ),
                    ],
                  );
                },
              ),
              child: AnimatedContainer(
                duration: Motion.medium,
                curve: Motion.standard,
                decoration: BoxDecoration(
                  color: thumbColor,
                  borderRadius: BorderRadius.circular((_h - 6) / 2),
                ),
              ),
            ),
          ),
          Row(
            children: [
              Expanded(
                child: _seg(
                  context.l10n.positiveShort,
                  icons ? Icons.check : null,
                  active: positive,
                  onThumb: onThumb,
                  onTap: () => onChanged(true),
                ),
              ),
              Expanded(
                child: _seg(
                  context.l10n.negativeShort,
                  icons ? Icons.block : null,
                  active: !positive,
                  onThumb: onThumb,
                  onTap: () => onChanged(false),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _seg(
    String label,
    IconData? icon, {
    required bool active,
    required Color onThumb,
    required VoidCallback onTap,
  }) {
    return _SegLabel(
      label: label,
      icon: icon,
      active: active,
      onThumb: onThumb,
      height: _h - 6,
      onTap: onTap,
    );
  }
}

class _SegLabel extends StatelessWidget {
  const _SegLabel({
    required this.label,
    required this.icon,
    required this.active,
    required this.onThumb,
    required this.height,
    required this.onTap,
  });

  final String label;
  final IconData? icon;
  final bool active;
  final Color onThumb;
  final double height;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final fg = active ? onThumb : scheme.onSurfaceVariant;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: height,
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 14, color: fg),
                const SizedBox(width: 5),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
