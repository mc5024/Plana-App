/// 图库工作流的一次性动画引导(共 2 页):
/// 1) 生成图统一先入暂存相册,左下角可任意切换浏览相册,新图停在胶片条最左;
/// 2) 上滑胶片条里的新图快速存入,存入位置自动跟随当前正在浏览的相册。
library;

import 'dart:async';
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import '../../../core/store/prefs_store.dart';
import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/util/haptics.dart';
import '../../../l10n/l10n.dart';

const kGalleryWorkflowGuideKey = 'gallery_workflow_guide_v6_seen';
const _kStripSwipeHintKey = 'hint_strip_swipe';

bool needsGalleryWorkflowGuide(PrefsStore prefs) =>
    prefs.get(kGalleryWorkflowGuideKey) == null;

void markGalleryWorkflowGuideSeen(PrefsStore prefs) =>
    unawaited(prefs.write(key: kGalleryWorkflowGuideKey, value: '1'));

Future<void> showGalleryWorkflowGuide(
  BuildContext context,
  PrefsStore prefs,
) async {
  markGalleryWorkflowGuideSeen(prefs);
  if (prefs.get(_kStripSwipeHintKey) == null) {
    unawaited(prefs.write(key: _kStripSwipeHintKey, value: '1'));
  }
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (_) => const _GalleryWorkflowGuideSheet(),
  );
}

class _GalleryWorkflowGuideSheet extends StatefulWidget {
  const _GalleryWorkflowGuideSheet();

  @override
  State<_GalleryWorkflowGuideSheet> createState() =>
      _GalleryWorkflowGuideSheetState();
}

class _GalleryWorkflowGuideSheetState
    extends State<_GalleryWorkflowGuideSheet> {
  static const _stepCount = 2;

  final _pager = PageController();
  int _page = 0;

  @override
  void dispose() {
    _pager.dispose();
    super.dispose();
  }

  void _goTo(int next) {
    final target = next.clamp(0, _stepCount - 1);
    if (target == _page) return;
    Haptics.selection();
    _pager.animateToPage(
      target,
      duration: Motion.medium,
      curve: Motion.emphasized,
    );
  }

  void _close() => Navigator.of(context).pop();

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l = context.l10n;
    final isLast = _page == _stepCount - 1;
    final (title, body) = _page == 0
        ? (l.galleryGuideStep1Title, l.galleryGuideStep1Body)
        : (l.galleryGuideStep2Title, l.galleryGuideStep2Body);

    return Material(
      key: const ValueKey('gallery-workflow-guide'),
      color: scheme.surfaceContainerLow,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      clipBehavior: Clip.antiAlias,
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.88,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(top: 10, bottom: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: scheme.outlineVariant.withValues(alpha: .7),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 10, 12, 6),
                  child: Row(
                    children: [
                      Flexible(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: context.solidFill(scheme.primaryContainer),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Text(
                            l.galleryGuideBadge,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: context.texts.labelSmall!.copyWith(
                              fontWeight: FontWeight.w700,
                              color: context.onSolidFill(
                                scheme.onPrimaryContainer,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${_page + 1} / $_stepCount',
                        style: mono(
                          context,
                          size: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      const Spacer(),
                      if (!isLast)
                        TextButton(
                          key: const ValueKey('gallery-guide-skip'),
                          style: TextButton.styleFrom(
                            minimumSize: const Size(0, 36),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                          ),
                          onPressed: _close,
                          child: Text(l.galleryGuideSkip),
                        )
                      else
                        const SizedBox(height: 36),
                    ],
                  ),
                ),
                SizedBox(
                  height: 274,
                  child: PageView(
                    controller: _pager,
                    onPageChanged: (i) => setState(() => _page = i),
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        child: _Step1AnimStage(active: _page == 0),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        child: _Step2AnimStage(active: _page == 1),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(22, 16, 22, 8),
                  child: AnimatedSwitcher(
                    duration: Motion.fast,
                    child: Column(
                      key: ValueKey(_page),
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.texts.titleMedium!.copyWith(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 6),
                        ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 40),
                          child: Text(
                            body,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: context.texts.bodySmall!.copyWith(
                              fontSize: 13,
                              height: 1.45,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(22, 8, 20, 4),
                  child: Row(
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (var i = 0; i < _stepCount; i++)
                            AnimatedContainer(
                              duration: Motion.fast,
                              curve: Motion.standard,
                              margin: const EdgeInsets.only(right: 6),
                              width: i == _page ? 20 : 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: i == _page
                                    ? scheme.primary
                                    : scheme.outlineVariant.withValues(
                                        alpha: .7,
                                      ),
                                borderRadius: BorderRadius.circular(3),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: AlignmentDirectional.centerEnd,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (_page > 0) ...[
                                  TextButton(
                                    key: const ValueKey('gallery-guide-prev'),
                                    style: TextButton.styleFrom(
                                      minimumSize: const Size(0, 40),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                      ),
                                    ),
                                    onPressed: () => _goTo(_page - 1),
                                    child: Text(l.galleryGuidePrev),
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                FilledButton(
                                  key: const ValueKey('gallery-guide-primary'),
                                  style: FilledButton.styleFrom(
                                    minimumSize: const Size(0, 40),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 18,
                                    ),
                                  ),
                                  onPressed: isLast
                                      ? _close
                                      : () => _goTo(_page + 1),
                                  child: Text(
                                    isLast
                                        ? l.galleryGuideDone
                                        : l.galleryGuideNext,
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
              ],
            ),
          ),
        ),
      ),
    );
  }
}

double _seg(double t, double a, double b, [Curve curve = Curves.easeOutCubic]) {
  if (t <= a) return 0;
  if (t >= b) return 1;
  return curve.transform((t - a) / (b - a));
}

// ---- 示例画作色板与共用视觉件 ----

class _ArtSpec {
  const _ArtSpec(this.a, this.b, this.accent);
  final Color a;
  final Color b;
  final Color accent;
}

const _kNewArts = <_ArtSpec>[
  _ArtSpec(Color(0xFF7B9DFF), Color(0xFFC49BFF), Color(0xFFFFD8A8)),
  _ArtSpec(Color(0xFFFF9A9E), Color(0xFFFAD0C4), Color(0xFFFFF1C1)),
  _ArtSpec(Color(0xFF56CCF2), Color(0xFF2F80ED), Color(0xFFA8EDEA)),
];

const _kAlbumArts = <_ArtSpec>[
  _ArtSpec(Color(0xFFF6D365), Color(0xFFFDA085), Color(0xFFFFF3CC)),
  _ArtSpec(Color(0xFFA1C4FD), Color(0xFFC2E9FB), Color(0xFFFFFFFF)),
  _ArtSpec(Color(0xFFD4FC79), Color(0xFF96E6A1), Color(0xFFF6FFE0)),
];

class _DemoArtwork extends StatelessWidget {
  const _DemoArtwork({
    required this.spec,
    this.radius = 10,
    this.badge,
    this.badgeColor,
    this.badgeFg,
    this.checkBadge = false,
  });

  final _ArtSpec spec;
  final double radius;
  final String? badge;
  final Color? badgeColor;
  final Color? badgeFg;
  final bool checkBadge;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [spec.a, spec.b],
          ),
        ),
        child: Stack(
          fit: StackFit.expand,
          children: [
            Positioned(
              right: -10,
              top: -10,
              child: Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: spec.accent.withValues(alpha: .36),
                ),
              ),
            ),
            Positioned(
              left: -12,
              bottom: -14,
              child: Container(
                width: 54,
                height: 54,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white.withValues(alpha: .16),
                ),
              ),
            ),
            if (badge != null)
              Positioned(
                left: 4,
                bottom: 4,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: badgeColor ?? Colors.black.withValues(alpha: .58),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    badge!,
                    style: TextStyle(
                      fontSize: 9,
                      height: 1.15,
                      fontWeight: FontWeight.w700,
                      color: badgeFg ?? Colors.white,
                    ),
                  ),
                ),
              ),
            if (checkBadge)
              Positioned(
                right: 4,
                top: 4,
                child: Container(
                  width: 16,
                  height: 16,
                  decoration: const BoxDecoration(
                    color: FixedSemantic.ok,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.check_rounded,
                    size: 11,
                    color: Colors.white,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _StageFrame extends StatelessWidget {
  const _StageFrame({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: .55),
          ),
        ),
        child: ClipRRect(borderRadius: BorderRadius.circular(19), child: child),
      ),
    );
  }
}

class _DemoBrowseChip extends StatelessWidget {
  const _DemoBrowseChip({
    super.key,
    required this.icon,
    required this.label,
    this.accent = false,
  });

  final IconData icon;
  final String label;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final fill = context.skin.float
        ? scheme.surfaceContainerLow
        : scheme.surfaceContainerHigh.withValues(alpha: .94);
    final fg = scheme.onSurface;
    return Material(
      color: fill,
      elevation: accent ? 2 : 0.5,
      shadowColor: Colors.black.withValues(alpha: .16),
      shape: StadiumBorder(
        side: BorderSide(
          color: accent
              ? scheme.primary
              : scheme.outlineVariant.withValues(alpha: .6),
          width: accent ? 1.5 : 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 6, 7, 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: accent ? scheme.primary : fg),
            const SizedBox(width: 5),
            Flexible(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 162),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.texts.labelLarge!.copyWith(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: fg,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 2),
            Icon(Icons.keyboard_arrow_down, size: 16, color: fg),
          ],
        ),
      ),
    );
  }
}

class _DemoDivider extends StatelessWidget {
  const _DemoDivider({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Container(
        width: 2,
        height: 36,
        decoration: BoxDecoration(
          color: context.scheme.outlineVariant.withValues(alpha: .85),
          borderRadius: BorderRadius.circular(1),
        ),
      ),
    );
  }
}

class _TouchDot extends StatelessWidget {
  const _TouchDot({required this.opacity, required this.pressed});

  final double opacity;
  final bool pressed;

  @override
  Widget build(BuildContext context) {
    if (opacity <= 0.01) return const SizedBox.shrink();
    final scheme = context.scheme;
    return Opacity(
      opacity: opacity.clamp(0.0, 1.0),
      child: Container(
        width: pressed ? 24 : 28,
        height: pressed ? 24 : 28,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: scheme.primary.withValues(alpha: pressed ? .36 : .22),
          border: Border.all(
            color: scheme.primary.withValues(alpha: .9),
            width: 2,
          ),
          boxShadow: [
            BoxShadow(
              color: scheme.primary.withValues(alpha: .28),
              blurRadius: 8,
            ),
          ],
        ),
        child: Center(
          child: Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: scheme.primary,
            ),
          ),
        ),
      ),
    );
  }
}

class _DemoBand extends StatelessWidget {
  const _DemoBand({
    super.key,
    required this.icon,
    required this.label,
    required this.active,
    required this.destructive,
    required this.height,
  });

  final IconData icon;
  final String label;
  final bool active;
  final bool destructive;
  final double height;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final bg = !active
        ? context.raisedFill(scheme.surfaceContainerHighest)
        : destructive
        ? scheme.errorContainer
        : context.solidFill(scheme.primaryContainer);
    final fg = !active
        ? scheme.onSurfaceVariant
        : destructive
        ? scheme.onErrorContainer
        : context.onSolidFill(scheme.onPrimaryContainer);
    final edge = !active
        ? Colors.transparent
        : destructive
        ? scheme.error
        : scheme.primary;
    return Container(
      height: height,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: edge, width: 1.8),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: active ? .22 : .10),
            blurRadius: active ? 10 : 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 17, color: fg),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.texts.labelLarge!.copyWith(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: fg,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ---- 第 1 页动画: 抽象演示生成图弧线飞入「暂存相册」，下方浏览相册互不打断 ----

class _Step1AnimStage extends StatefulWidget {
  const _Step1AnimStage({required this.active});

  final bool active;

  @override
  State<_Step1AnimStage> createState() => _Step1AnimStageState();
}

class _Step1AnimStageState extends State<_Step1AnimStage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 4800),
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _ctrl.repeat();
  }

  @override
  void didUpdateWidget(_Step1AnimStage old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) {
      _ctrl.repeat();
    } else if (!widget.active && old.active) {
      _ctrl.stop();
      _ctrl.value = 0;
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  /// 单次「生成 → 飞入暂存」的弹跳脉冲(落地时 0 → 1 → 0)。
  double _pulse(double t, double hit) =>
      _seg(t, hit, hit + 0.05) * (1 - _seg(t, hit + 0.05, hit + 0.14));

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l = context.l10n;
    final targetAlbum = l.galleryGuideSample1;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final trayFill = scheme.primary.withValues(alpha: isDark ? .18 : .10);

    return _StageFrame(
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (context, _) {
          final t = _ctrl.value;
          // 飞入 1: 0.08 萌芽, 0.14-0.34 弧线飞入暂存相册, 0.34 落地入槽
          final bloom1 = _seg(t, 0.06, 0.13);
          final fly1 = _seg(t, 0.14, 0.34, Curves.easeInOutCubic);
          final landed1 = t >= 0.34;
          final strip1 = _seg(t, 0.32, 0.44);
          // 飞入 2: 0.44 萌芽, 0.50-0.70 弧线飞入暂存相册, 0.70 落地入槽
          final bloom2 = _seg(t, 0.44, 0.50);
          final fly2 = _seg(t, 0.50, 0.70, Curves.easeInOutCubic);
          final landed2 = t >= 0.70;
          final strip2 = _seg(t, 0.68, 0.80);

          final catchPulse = (_pulse(t, 0.33) + _pulse(t, 0.69)).clamp(
            0.0,
            1.0,
          );
          final plus1Op =
              (_seg(t, 0.33, 0.37) * (1 - _seg(t, 0.42, 0.49))) +
              (_seg(t, 0.69, 0.73) * (1 - _seg(t, 0.80, 0.88)));
          final plus1Lift = t >= 0.69
              ? _seg(t, 0.69, 0.86)
              : _seg(t, 0.33, 0.49);

          final stagingCount = 1 + (landed1 ? 1 : 0) + (landed2 ? 1 : 0);
          final stagedThumbs = <_ArtSpec>[
            if (landed2) _kNewArts[1],
            if (landed1) _kNewArts[0],
            _kNewArts[2],
          ];
          final toastOp = _seg(t, 0.34, 0.42) * (1 - _seg(t, 0.92, 0.98));

          final activeFly = (t >= 0.14 && t < 0.34)
              ? (p: fly1, spec: _kNewArts[0])
              : (t >= 0.50 && t < 0.70)
              ? (p: fly2, spec: _kNewArts[1])
              : null;
          final sourceBloom = (t >= 0.06 && t < 0.16)
              ? (p: bloom1, spec: _kNewArts[0])
              : (t >= 0.44 && t < 0.52)
              ? (p: bloom2, spec: _kNewArts[1])
              : null;

          return Column(
            children: [
              // 上半抽象流程区:左侧「生成」──弧线飞入──▶ 右侧「暂存相册」收纳盒
              Expanded(
                child: LayoutBuilder(
                  builder: (context, cons) {
                    final w = cons.maxWidth;
                    const sidePad = 14.0;
                    const genW = 86.0;
                    const boxW = 132.0;
                    const rowTop = 20.0;
                    final genCenterX = sidePad + genW / 2;
                    final boxCenterX = w - sidePad - boxW / 2;
                    final laneLeft = sidePad + genW + 6;
                    final laneRight = w - sidePad - boxW - 6;

                    return Stack(
                      fit: StackFit.expand,
                      children: [
                        // 左侧「生成」源卡片
                        Positioned(
                          left: sidePad,
                          top: rowTop,
                          width: genW,
                          height: 86,
                          child: Container(
                            key: const ValueKey('guide-step1-gen-node'),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainerLow,
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: sourceBloom != null
                                    ? scheme.primary.withValues(alpha: .75)
                                    : scheme.outlineVariant.withValues(
                                        alpha: .6,
                                      ),
                                width: sourceBloom != null ? 1.5 : 1,
                              ),
                            ),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                SizedBox(
                                  width: 34,
                                  height: 36,
                                  child: sourceBloom != null
                                      ? Transform.scale(
                                          scale: 0.72 + 0.28 * sourceBloom.p,
                                          child: Opacity(
                                            opacity: sourceBloom.p,
                                            child: _DemoArtwork(
                                              spec: sourceBloom.spec,
                                              radius: 7,
                                            ),
                                          ),
                                        )
                                      : Container(
                                          decoration: BoxDecoration(
                                            color: context.solidFill(
                                              scheme.primaryContainer,
                                            ),
                                            borderRadius: BorderRadius.circular(
                                              10,
                                            ),
                                          ),
                                          child: Icon(
                                            Icons.auto_awesome,
                                            size: 18,
                                            color: context.onSolidFill(
                                              scheme.onPrimaryContainer,
                                            ),
                                          ),
                                        ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  l.generate,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: context.texts.labelSmall!.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        // 中间流向虚线与箭头
                        if (laneRight > laneLeft + 12)
                          Positioned(
                            left: laneLeft,
                            right: w - laneRight,
                            top: rowTop + 34,
                            height: 20,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                for (var i = 0; i < 3; i++)
                                  Container(
                                    margin: const EdgeInsets.only(right: 4),
                                    width: 5,
                                    height: 2.5,
                                    decoration: BoxDecoration(
                                      color:
                                          (activeFly != null
                                                  ? scheme.primary
                                                  : scheme.outlineVariant)
                                              .withValues(
                                                alpha: activeFly != null
                                                    ? .85
                                                    : .65,
                                              ),
                                      borderRadius: BorderRadius.circular(2),
                                    ),
                                  ),
                                Icon(
                                  Icons.arrow_forward_rounded,
                                  size: 15,
                                  color: activeFly != null
                                      ? scheme.primary
                                      : scheme.outline,
                                ),
                              ],
                            ),
                          ),
                        // 右侧「暂存相册」收纳盒(落地弹跳 + 实时计数 + 内部缩略图)
                        Positioned(
                          right: sidePad,
                          top: rowTop,
                          width: boxW,
                          height: 86,
                          child: Transform.scale(
                            scale: 1 + 0.055 * catchPulse,
                            child: Container(
                              key: const ValueKey('guide-step1-staging-box'),
                              padding: const EdgeInsets.fromLTRB(9, 8, 9, 8),
                              decoration: BoxDecoration(
                                color: Color.lerp(
                                  scheme.surfaceContainerLow,
                                  context.solidFill(scheme.primaryContainer),
                                  0.28 + 0.45 * catchPulse,
                                ),
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(
                                  color: scheme.primary.withValues(
                                    alpha: 0.45 + 0.55 * catchPulse,
                                  ),
                                  width: 1.2 + 0.8 * catchPulse,
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Icon(
                                        Icons.inbox_rounded,
                                        size: 14,
                                        color: scheme.primary,
                                      ),
                                      const SizedBox(width: 4),
                                      Expanded(
                                        child: Text(
                                          l.stagingAlbumName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: context.texts.labelSmall!
                                              .copyWith(
                                                fontWeight: FontWeight.w700,
                                                color: scheme.onSurface,
                                              ),
                                        ),
                                      ),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 5,
                                          vertical: 1,
                                        ),
                                        decoration: BoxDecoration(
                                          color: scheme.primary,
                                          borderRadius: BorderRadius.circular(
                                            8,
                                          ),
                                        ),
                                        child: Text(
                                          '$stagingCount',
                                          style: TextStyle(
                                            fontSize: 10,
                                            fontWeight: FontWeight.w800,
                                            color: scheme.onPrimary,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const Spacer(),
                                  Row(
                                    children: [
                                      for (
                                        var i = 0;
                                        i < stagedThumbs.length;
                                        i++
                                      )
                                        Padding(
                                          padding: EdgeInsets.only(
                                            right: i == stagedThumbs.length - 1
                                                ? 0
                                                : 4,
                                          ),
                                          child: SizedBox(
                                            width: 32,
                                            height: 38,
                                            child: _DemoArtwork(
                                              spec: stagedThumbs[i],
                                              radius: 6,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        // 落地时的「+1」漂浮角标
                        if (plus1Op > 0.02)
                          Positioned(
                            right: sidePad + 10,
                            top: rowTop - 6 - 14 * plus1Lift,
                            child: Opacity(
                              opacity: plus1Op.clamp(0.0, 1.0),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: FixedSemantic.ok,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: const Text(
                                  '+1',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w800,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        // 正在沿抛物线飞入暂存相册的新图卡片
                        if (activeFly != null)
                          Positioned(
                            left:
                                lerpDouble(
                                  genCenterX,
                                  boxCenterX,
                                  activeFly.p,
                                )! -
                                18,
                            top:
                                rowTop +
                                22 -
                                20 * 4 * activeFly.p * (1 - activeFly.p),
                            child: Transform.scale(
                              scale:
                                  0.88 +
                                  0.22 * (1 - (activeFly.p - 0.5).abs() * 2) -
                                  0.18 * activeFly.p,
                              child: Container(
                                width: 36,
                                height: 42,
                                padding: const EdgeInsets.all(2),
                                decoration: BoxDecoration(
                                  color: scheme.surface,
                                  borderRadius: BorderRadius.circular(9),
                                  border: Border.all(
                                    color: scheme.primary,
                                    width: 1.8,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: scheme.primary.withValues(
                                        alpha: .28,
                                      ),
                                      blurRadius: 10,
                                      offset: const Offset(0, 4),
                                    ),
                                  ],
                                ),
                                child: _DemoArtwork(
                                  spec: activeFly.spec,
                                  radius: 6,
                                ),
                              ),
                            ),
                          ),
                        // 底部一行: 浏览相册胶囊 + 入暂存状态徽标(与底部双区胶片条对齐)
                        Positioned(
                          left: 12,
                          right: 12,
                          bottom: 10,
                          child: Row(
                            children: [
                              _DemoBrowseChip(
                                key: const ValueKey('guide-step1-album-pill'),
                                icon: Icons.photo_album_outlined,
                                label: l.browsingNamed(targetAlbum),
                                accent: true,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Align(
                                  alignment: AlignmentDirectional.centerEnd,
                                  child: Opacity(
                                    opacity: toastOp.clamp(0.0, 1.0),
                                    child: Container(
                                      key: const ValueKey('guide-step1-toast'),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 9,
                                        vertical: 5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: scheme.surfaceContainerHigh
                                            .withValues(alpha: .94),
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                      child: Text(
                                        l.galleryGuideDualLabel(targetAlbum),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: context.texts.labelSmall!
                                            .copyWith(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w700,
                                              color: scheme.onSurfaceVariant,
                                            ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
              // 底部胶片条:新图随落地出现在最左暂存托盘，与正在浏览的相册原图分开
              Container(
                height: 76,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLowest,
                  border: Border(
                    top: BorderSide(
                      color: scheme.outlineVariant.withValues(alpha: .4),
                    ),
                  ),
                ),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: const NeverScrollableScrollPhysics(),
                  child: Row(
                    children: [
                      if (strip1 > 0.01)
                        ClipRect(
                          child: SizedBox(
                            width: (72 + 52 * strip2) * strip1,
                            height: 60,
                            child: OverflowBox(
                              alignment: Alignment.centerLeft,
                              maxWidth: 132,
                              child: Opacity(
                                opacity: strip1,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 5,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: trayFill,
                                        borderRadius: BorderRadius.circular(11),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (strip2 > 0.01)
                                            ClipRect(
                                              child: SizedBox(
                                                width: 52 * strip2,
                                                height: 54,
                                                child: OverflowBox(
                                                  alignment:
                                                      Alignment.centerLeft,
                                                  maxWidth: 52,
                                                  child: Padding(
                                                    padding:
                                                        const EdgeInsets.only(
                                                          right: 6,
                                                        ),
                                                    child: SizedBox(
                                                      width: 46,
                                                      height: 54,
                                                      child: _DemoArtwork(
                                                        spec: _kNewArts[1],
                                                        radius: 7,
                                                        badge: l
                                                            .galleryGuideNewTag,
                                                        badgeColor:
                                                            scheme.primary,
                                                        badgeFg:
                                                            scheme.onPrimary,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          SizedBox(
                                            width: 46,
                                            height: 54,
                                            child: _DemoArtwork(
                                              spec: _kNewArts[0],
                                              radius: 7,
                                              badge: l.galleryGuideNewTag,
                                              badgeColor: scheme.primary,
                                              badgeFg: scheme.onPrimary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const _DemoDivider(
                                      key: ValueKey('guide-step1-divider'),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      for (var i = 0; i < 3; i++)
                        Padding(
                          padding: const EdgeInsets.only(right: 7),
                          child: Container(
                            width: 48,
                            height: 58,
                            padding: const EdgeInsets.all(2),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: i == 0
                                    ? scheme.primary
                                    : Colors.transparent,
                                width: 2,
                              ),
                            ),
                            child: _DemoArtwork(
                              spec: _kAlbumArts[i],
                              radius: 7,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

// ---- 第 2 页动画: 上滑新图存入，旁注「← 存入跟随此相册」 ----

class _Step2AnimStage extends StatefulWidget {
  const _Step2AnimStage({required this.active});

  final bool active;

  @override
  State<_Step2AnimStage> createState() => _Step2AnimStageState();
}

class _Step2AnimStageState extends State<_Step2AnimStage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 4800),
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _ctrl.repeat();
  }

  @override
  void didUpdateWidget(_Step2AnimStage old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) {
      _ctrl.repeat();
    } else if (!widget.active && old.active) {
      _ctrl.stop();
      _ctrl.value = 0;
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l = context.l10n;
    final albumName = l.galleryGuideSample1;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final trayFill = scheme.primary.withValues(alpha: isDark ? .18 : .10);

    return _StageFrame(
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (context, _) {
          final t = _ctrl.value;
          // 0.14-0.22 按下新图; 0.22-0.50 上滑拖至中间「存入到 日常」
          // 0.50-0.62 命中间「松手存入「日常」」并点亮旁注
          // 0.62 起松手存入右侧相册并亮绿标
          final dragP = _seg(t, 0.22, 0.50, Curves.easeInOutCubic);
          final stored = t >= 0.62;
          final dragY = stored ? 0.0 : -86.0 * dragP;
          final bandsOp = _seg(t, 0.20, 0.28) * (1 - _seg(t, 0.60, 0.66));
          final storeHover = !stored && dragP >= 0.65;
          final shareHover = !stored && dragP >= 0.22 && dragP < 0.65;
          final dotOp = _seg(t, 0.10, 0.16) * (1 - _seg(t, 0.60, 0.65));
          final dotPressed = t >= 0.16 && t < 0.62;
          final storedBadgeOp = _seg(t, 0.64, 0.74) * (1 - _seg(t, 0.92, 0.98));
          final trayCollapse = stored ? _seg(t, 0.62, 0.72) : 0.0;
          final followOp = stored ? (1 - trayCollapse) : 1.0;

          return Stack(
            fit: StackFit.expand,
            children: [
              Column(
                children: [
                  Expanded(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        // 背景画布
                        Opacity(
                          opacity: (1 - bandsOp * 0.72).clamp(0.25, 1.0),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(14, 16, 14, 10),
                            child: Center(
                              child: AspectRatio(
                                aspectRatio: 1.25,
                                child: _DemoArtwork(
                                  spec: stored ? _kNewArts[0] : _kAlbumArts[0],
                                  radius: 14,
                                ),
                              ),
                            ),
                          ),
                        ),
                        // 左下「浏览：日常」+「← 存入跟随此相册」标注（与真实左下角入口对齐）
                        Positioned(
                          left: 12,
                          right: 12,
                          bottom: 8,
                          child: Wrap(
                            spacing: 6,
                            runSpacing: 5,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              _DemoBrowseChip(
                                key: const ValueKey('guide-step2-browse'),
                                icon: Icons.photo_album_outlined,
                                label: l.browsingNamed(albumName),
                              ),
                              if (followOp > 0.02)
                                Opacity(
                                  opacity: followOp.clamp(0.0, 1.0),
                                  child: Container(
                                    key: const ValueKey(
                                      'guide-step2-follow-tag',
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: storeHover
                                          ? scheme.primary
                                          : context.solidFill(
                                              scheme.primaryContainer,
                                            ),
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.west_rounded,
                                          size: 12,
                                          color: storeHover
                                              ? scheme.onPrimary
                                              : context.onSolidFill(
                                                  scheme.onPrimaryContainer,
                                                ),
                                        ),
                                        const SizedBox(width: 3),
                                        Flexible(
                                          child: Text(
                                            l.galleryGuideFollowTag,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w700,
                                              color: storeHover
                                                  ? scheme.onPrimary
                                                  : context.onSolidFill(
                                                      scheme.onPrimaryContainer,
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
                        ),
                        // 上滑浮出的三条落点带(位于左下浏览芯片上方，中间存入与浏览相册同色联动)
                        if (bandsOp > 0.01)
                          Positioned(
                            left: 14,
                            right: 14,
                            bottom: 42,
                            child: Opacity(
                              opacity: bandsOp.clamp(0.0, 1.0),
                              child: Transform.translate(
                                offset: Offset(0, (1 - bandsOp) * 14),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    _DemoBand(
                                      icon: Icons.delete_outline,
                                      label: l.dropToDelete,
                                      active: false,
                                      destructive: true,
                                      height: 30,
                                    ),
                                    const SizedBox(height: 5),
                                    _DemoBand(
                                      key: const ValueKey(
                                        'guide-step2-store-band',
                                      ),
                                      icon: storeHover
                                          ? Icons.move_to_inbox
                                          : Icons.move_to_inbox_outlined,
                                      label: storeHover
                                          ? l.releaseToStore(albumName)
                                          : l.dropToStore(albumName),
                                      active: storeHover,
                                      destructive: false,
                                      height: 36,
                                    ),
                                    const SizedBox(height: 5),
                                    _DemoBand(
                                      icon: Icons.ios_share,
                                      label: shareHover
                                          ? l.releaseToShare
                                          : l.dropToShare,
                                      active: shareHover,
                                      destructive: false,
                                      height: 30,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        // 成功存入徽标
                        if (storedBadgeOp > 0.01)
                          Center(
                            child: Opacity(
                              opacity: storedBadgeOp.clamp(0.0, 1.0),
                              child: Transform.scale(
                                scale: 0.9 + 0.1 * storedBadgeOp,
                                child: Container(
                                  key: const ValueKey(
                                    'guide-step2-stored-badge',
                                  ),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 9,
                                  ),
                                  decoration: BoxDecoration(
                                    color: scheme.surface.withValues(
                                      alpha: .95,
                                    ),
                                    borderRadius: BorderRadius.circular(18),
                                    boxShadow: [
                                      BoxShadow(
                                        color: Colors.black.withValues(
                                          alpha: .14,
                                        ),
                                        blurRadius: 14,
                                        offset: const Offset(0, 4),
                                      ),
                                    ],
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(
                                        Icons.check_circle_rounded,
                                        size: 18,
                                        color: FixedSemantic.ok,
                                      ),
                                      const SizedBox(width: 6),
                                      Flexible(
                                        child: Text(
                                          l.galleryGuideStoredBadge(albumName),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: context.texts.labelLarge!
                                              .copyWith(
                                                fontWeight: FontWeight.w700,
                                                color: scheme.onSurface,
                                              ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  // 底部胶片条
                  Container(
                    height: 76,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLowest,
                      border: Border(
                        top: BorderSide(
                          color: scheme.outlineVariant.withValues(alpha: .4),
                        ),
                      ),
                    ),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      physics: const NeverScrollableScrollPhysics(),
                      child: Row(
                        children: [
                          if (trayCollapse < 0.99)
                            ClipRect(
                              child: SizedBox(
                                width: 72 * (1 - trayCollapse),
                                height: 60,
                                child: OverflowBox(
                                  alignment: Alignment.centerLeft,
                                  maxWidth: 72,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Container(
                                        width: 58,
                                        height: 60,
                                        decoration: BoxDecoration(
                                          color: trayFill,
                                          borderRadius: BorderRadius.circular(
                                            11,
                                          ),
                                        ),
                                      ),
                                      const _DemoDivider(),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          if (stored)
                            Padding(
                              padding: const EdgeInsets.only(right: 7),
                              child: Transform.scale(
                                scale: 0.85 + 0.15 * trayCollapse,
                                child: Container(
                                  width: 48,
                                  height: 58,
                                  padding: const EdgeInsets.all(2),
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: FixedSemantic.ok,
                                      width: 2,
                                    ),
                                  ),
                                  child: _DemoArtwork(
                                    spec: _kNewArts[0],
                                    radius: 7,
                                    checkBadge: true,
                                  ),
                                ),
                              ),
                            ),
                          for (var i = 0; i < 3; i++)
                            Padding(
                              padding: const EdgeInsets.only(right: 7),
                              child: SizedBox(
                                width: 46,
                                height: 54,
                                child: _DemoArtwork(
                                  spec: _kAlbumArts[i],
                                  radius: 7,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              if (!stored)
                Positioned(
                  left: 15,
                  bottom: 11,
                  child: Transform.translate(
                    offset: Offset(0, dragY),
                    child: Transform.scale(
                      scale: dotPressed ? 1.08 : 1.0,
                      child: Container(
                        width: 48,
                        height: 54,
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: scheme.primary, width: 2),
                          boxShadow: dotPressed
                              ? [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: .26),
                                    blurRadius: 12,
                                    offset: const Offset(0, 6),
                                  ),
                                ]
                              : null,
                        ),
                        child: _DemoArtwork(
                          spec: _kNewArts[0],
                          radius: 7,
                          badge: l.galleryGuideNewTag,
                          badgeColor: scheme.primary,
                          badgeFg: scheme.onPrimary,
                        ),
                      ),
                    ),
                  ),
                ),
              if (!stored)
                Positioned(
                  left: 25,
                  bottom: 24 - dragY,
                  child: _TouchDot(opacity: dotOp, pressed: dotPressed),
                ),
            ],
          );
        },
      ),
    );
  }
}
