/// 灵感库编辑页「读图填词」的卡片:导进来的图里带着提示词时,浮在提示词输入框
/// 上方。
///
/// 一张图里能用的词往往不止一段(整段 / 分区 / 各个角色),顶上一排切换;
/// 词铺成芯片,点一下把不要的划掉;底下一颗「填入」(输入框里已经有字时是
/// 「替换 / 追加」)。进场时几行依次轻轻浮上来,换段落时芯片区原地淡入、
/// 高度跟着顺滑地变。
library;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/ui/fade_rise.dart';
import '../../../core/util/haptics.dart';
import '../../../l10n/l10n.dart';
import '../../editor/editor_models.dart' show deleteUnits, parseToks;
import '../../generate/prompt_presets.dart' show presetDisplayName;
import '../image_prompt.dart';
import 'prompt_chips.dart';

/// 词条数(空名的残片不算)。
int promptTagCount(String text) =>
    parseToks(text).where((t) => t.name.trim().isNotEmpty).length;

/// 候选在切换条上的名字。
String promptPickLabel(BuildContext context, PromptPick p) => switch (p.kind) {
  PromptPickKind.main => context.l10n.imagePromptWhole,
  PromptPickKind.section =>
    p.name.isNotEmpty ? p.name : context.l10n.sectionN(p.number),
  PromptPickKind.character =>
    p.name.isNotEmpty ? p.name : context.l10n.characterN(p.number),
};

class ImagePromptCard extends StatefulWidget {
  const ImagePromptCard({
    super.key,
    required this.prompt,
    required this.hasExisting,
    required this.onApply,
    required this.onDismiss,
  });

  final ImagePrompt prompt;

  /// 输入框里已经有词:给「替换 / 追加」两颗;空着只给「填入」。
  final bool hasExisting;

  /// 填进去。[negative] 为空 = 负面不动。
  final void Function(String positive, String negative, {required bool append})
  onApply;

  final VoidCallback onDismiss;

  @override
  State<ImagePromptCard> createState() => _ImagePromptCardState();
}

class _ImagePromptCardState extends State<ImagePromptCard>
    with SingleTickerProviderStateMixin {
  late final _intro = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 620),
  )..forward();

  late int _pick = widget.prompt.preferred.clamp(
    0,
    widget.prompt.picks.length - 1,
  );

  /// 划掉的词(`parseToks` 下标),换段落时清空。
  final Set<int> _off = {};

  late bool _withNegative = _current.negative.isNotEmpty;

  /// 芯片区展开成全部(默认只露三行左右)。
  bool _expanded = false;

  /// 芯片区收起时有没有被截掉的(由滚动度量告知)。
  bool _overflows = false;

  static const _clampHeight = 124.0;

  PromptPick get _current => widget.prompt.picks[_pick];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.reduced(context)) _intro.value = 1;
  }

  /// 进场时几行依次浮上来(每行晚 0.1)。
  late final List<CurvedAnimation> _steps = [
    for (var i = 0; i < 5; i++)
      CurvedAnimation(
        parent: _intro,
        curve: Interval(
          (i * .1).clamp(0, .5).toDouble(),
          (i * .1 + .55).clamp(0, 1).toDouble(),
          curve: Motion.emphasized,
        ),
      ),
  ];

  @override
  void dispose() {
    for (final a in _steps) {
      a.dispose();
    }
    _intro.dispose();
    super.dispose();
  }

  void _select(int i) {
    if (i == _pick) return;
    Haptics.selection();
    setState(() {
      _pick = i;
      _off.clear();
      _withNegative = _current.negative.isNotEmpty;
      _expanded = false;
      _overflows = false;
    });
  }

  void _toggle(int i) =>
      setState(() => _off.contains(i) ? _off.remove(i) : _off.add(i));

  /// 度量通知一般在帧后的微任务里到;万一撞上布局阶段就挪到帧后再改。
  void _setOverflows(bool v) {
    if (v == _overflows) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (mounted && v != _overflows) setState(() => _overflows = v);
      });
    } else {
      setState(() => _overflows = v);
    }
  }

  String get _positive => _off.isEmpty
      ? _current.positive
      : deleteUnits(_current.positive, const {}, _off).$1.trim();

  int get _keptCount => promptTagCount(_current.positive) - _off.length;

  void _apply({required bool append}) {
    final pos = _positive;
    if (pos.isEmpty) return;
    widget.onApply(
      pos,
      _withNegative ? _current.negative : '',
      append: append,
    );
  }

  Widget _rise(int i, Widget child) => FadeRise(
    animation: _steps[i.clamp(0, _steps.length - 1)],
    dy: .25,
    child: child,
  );

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final picks = widget.prompt.picks;
    final reduced = Motion.reduced(context);
    var row = 0;
    return Container(
      decoration: BoxDecoration(
        color: Color.alphaBlend(
          scheme.primary.withValues(alpha: .06),
          scheme.surfaceContainerLow,
        ),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.primary.withValues(alpha: .28)),
      ),
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _rise(row++, _header(scheme)),
          if (picks.length > 1) ...[
            const SizedBox(height: 6),
            _rise(row++, _pickBar(scheme)),
          ],
          const SizedBox(height: 10),
          _rise(
            row++,
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: AnimatedSize(
                duration: reduced ? Duration.zero : Motion.medium,
                curve: Motion.emphasized,
                alignment: Alignment.topCenter,
                child: AnimatedSwitcher(
                  duration: Motion.fast,
                  switchInCurve: Motion.standard,
                  switchOutCurve: Curves.easeIn,
                  transitionBuilder: FadeRise.transition(dy: .04),
                  layoutBuilder: (current, previous) => Stack(
                    alignment: Alignment.topLeft,
                    children: [...previous, ?current],
                  ),
                  child: KeyedSubtree(
                    key: ValueKey(_pick),
                    child: _chips(scheme),
                  ),
                ),
              ),
            ),
          ),
          _rise(row++, _notes(scheme)),
          _rise(row++, _actions(scheme)),
        ],
      ),
    );
  }

  Widget _header(ColorScheme scheme) {
    final origin = switch (widget.prompt.origin) {
      ImagePromptOrigin.novelai => 'NovelAI',
      ImagePromptOrigin.stableDiffusion => 'Stable Diffusion',
      ImagePromptOrigin.comfyui => 'ComfyUI',
      ImagePromptOrigin.history => context.l10n.imagePromptFromHistory,
    };
    return Row(
      children: [
        Icon(Icons.auto_awesome, size: 15, color: scheme.primary),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            context.l10n.imagePromptFound,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: context.texts.labelLarge!.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        const SizedBox(width: 6),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
          decoration: BoxDecoration(
            color: scheme.primary.withValues(alpha: .12),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            origin,
            style: context.texts.labelSmall!.copyWith(
              fontSize: 10,
              color: scheme.primary,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        const Spacer(),
        IconButton(
          tooltip: context.l10n.close,
          visualDensity: VisualDensity.compact,
          iconSize: 18,
          color: scheme.onSurfaceVariant,
          onPressed: widget.onDismiss,
          icon: const Icon(Icons.close),
        ),
      ],
    );
  }

  /// 段落切换:整段 / 分区 / 角色,一排横滑的小胶囊。
  Widget _pickBar(ColorScheme scheme) => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    padding: const EdgeInsets.only(right: 6),
    child: Row(
      children: [
        for (final (i, p) in widget.prompt.picks.indexed)
          Padding(
            padding: EdgeInsets.only(left: i == 0 ? 0 : 6),
            child: _PickPill(
              label: promptPickLabel(context, p),
              artist: p.artist,
              character: p.kind == PromptPickKind.character,
              selected: i == _pick,
              onTap: () => _select(i),
            ),
          ),
      ],
    ),
  );

  /// 芯片区:收起时露三行左右,底边淡出;截掉了才给「展开全部」。
  Widget _chips(ColorScheme scheme) {
    final total = promptTagCount(_current.positive);
    final clamp = !_expanded;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        TweenAnimationBuilder<double>(
          tween: Tween(end: clamp && _overflows ? 1 : 0),
          duration: Motion.fast,
          builder: (context, fade, child) => fade == 0
              ? child!
              : ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: (r) => LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black,
                      Colors.black,
                      Colors.black.withValues(alpha: 1 - fade),
                    ],
                    stops: [
                      0,
                      r.height <= 0
                          ? 0
                          : (1 - 30 / r.height).clamp(0.0, 1.0).toDouble(),
                      1,
                    ],
                  ).createShader(r),
                  child: child,
                ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: clamp ? _clampHeight : double.infinity,
            ),
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: (n) {
                if (clamp) _setOverflows(n.metrics.maxScrollExtent > .5);
                return true;
              },
              child: SingleChildScrollView(
                physics: const NeverScrollableScrollPhysics(),
                child: SizedBox(
                  width: double.infinity,
                  child: PromptChips.single(
                    _current.positive,
                    off: _off,
                    onToggle: _toggle,
                  ),
                ),
              ),
            ),
          ),
        ),
        if (_overflows || _expanded)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 4),
                textStyle: context.texts.labelMedium!.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              onPressed: () => setState(() => _expanded = !_expanded),
              icon: AnimatedRotation(
                turns: _expanded ? .5 : 0,
                duration: Motion.fast,
                curve: Motion.standard,
                child: const Icon(Icons.expand_more, size: 17),
              ),
              label: Text(
                _expanded
                    ? context.l10n.collapse
                    : context.l10n.imagePromptShowAll(total),
              ),
            ),
          ),
      ],
    );
  }

  /// 一行小字:怎么用 + 读的时候顺手做了什么(剥预设 / 转写法)。
  Widget _notes(ColorScheme scheme) {
    final p = widget.prompt;
    final parts = [
      context.l10n.imagePromptTapHint,
      if (p.preset != null && _current.kind == PromptPickKind.main)
        context.l10n.imagePromptPresetStripped(
          presetDisplayName(context.l10n, p.preset!),
        ),
      if (p.converted) context.l10n.imagePromptConverted,
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 6, 6, 0),
      child: Text(
        parts.join(' · '),
        style: context.texts.labelSmall!.copyWith(
          color: scheme.onSurfaceVariant,
          height: 1.4,
        ),
      ),
    );
  }

  Widget _actions(ColorScheme scheme) {
    final neg = _current.negative;
    final n = _keptCount;
    final enabled = n > 0;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedSize(
            duration: Motion.reduced(context) ? Duration.zero : Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.topLeft,
            child: neg.isEmpty
                ? const SizedBox(width: double.infinity, height: 10)
                : Padding(
                    padding: const EdgeInsets.only(top: 6, bottom: 4),
                    child: _NegativeToggle(
                      label: context.l10n.imagePromptWithNegative(
                        promptTagCount(neg),
                      ),
                      on: _withNegative,
                      onTap: () {
                        Haptics.selection();
                        setState(() => _withNegative = !_withNegative);
                      },
                    ),
                  ),
          ),
          if (widget.hasExisting)
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: enabled ? () => _apply(append: true) : null,
                    icon: const Icon(Icons.add, size: 16),
                    label: Text(context.l10n.imagePromptAppend),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: enabled ? () => _apply(append: false) : null,
                    icon: const Icon(Icons.swap_horiz, size: 16),
                    label: Text(context.l10n.replace),
                  ),
                ),
              ],
            )
          else
            FilledButton.icon(
              onPressed: enabled ? () => _apply(append: false) : null,
              icon: const Icon(Icons.south, size: 16),
              label: AnimatedSwitcher(
                duration: Motion.fast,
                transitionBuilder: (child, a) =>
                    FadeTransition(opacity: a, child: child),
                child: Text(
                  context.l10n.imagePromptFillN(n),
                  key: ValueKey(n),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 段落切换条上的一颗。选中的染主色,左边带个小图标(画风 / 角色)。
class _PickPill extends StatelessWidget {
  const _PickPill({
    required this.label,
    required this.selected,
    required this.onTap,
    this.artist = false,
    this.character = false,
  });

  final String label;
  final bool selected;
  final bool artist;
  final bool character;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final bg = selected
        ? context.solidFill(scheme.primaryContainer)
        : scheme.surfaceContainerHigh;
    final fg = selected
        ? context.onSolidFill(scheme.onPrimaryContainer)
        : scheme.onSurfaceVariant;
    final icon = artist
        ? Icons.palette_outlined
        : character
        ? Icons.person_outline
        : null;
    return AnimatedContainer(
      duration: Motion.fast,
      curve: Motion.standard,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(99),
        border: Border.all(
          color: selected
              ? scheme.primary.withValues(alpha: .45)
              : scheme.outlineVariant.withValues(alpha: .6),
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(99),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 13, color: fg),
                  const SizedBox(width: 4),
                ],
                AnimatedDefaultTextStyle(
                  duration: Motion.fast,
                  style: context.texts.labelMedium!.copyWith(
                    color: fg,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                  child: Text(label),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 「连负面一起」:一行小开关,勾的那一下图标原地缩放换色。
class _NegativeToggle extends StatelessWidget {
  const _NegativeToggle({
    required this.label,
    required this.on,
    required this.onTap,
  });

  final String label;
  final bool on;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Align(
      alignment: Alignment.centerLeft,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedSwitcher(
                duration: Motion.fast,
                switchInCurve: Motion.snappy,
                transitionBuilder: (child, a) => ScaleTransition(
                  scale: Tween(begin: .6, end: 1.0).animate(a),
                  child: FadeTransition(opacity: a, child: child),
                ),
                child: Icon(
                  on ? Icons.check_circle : Icons.radio_button_unchecked,
                  key: ValueKey(on),
                  size: 17,
                  color: on ? scheme.primary : scheme.outline,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: context.texts.labelMedium!.copyWith(
                  color: on ? scheme.onSurface : scheme.onSurfaceVariant,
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

/// 填完之后卡片缩成的一行:「已从图里填入 N 个词」+ 撤销。
class ImagePromptFilledRow extends StatelessWidget {
  const ImagePromptFilledRow({
    super.key,
    required this.count,
    required this.onUndo,
    required this.onDismiss,
  });

  final int count;
  final VoidCallback onUndo;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      decoration: BoxDecoration(
        color: Color.alphaBlend(
          scheme.primary.withValues(alpha: .06),
          scheme.surfaceContainerLow,
        ),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.primary.withValues(alpha: .2)),
      ),
      padding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
      child: Row(
        children: [
          Icon(Icons.check_circle, size: 16, color: scheme.primary),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              context.l10n.imagePromptFilled(count),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.texts.labelMedium!.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          TextButton(
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
            onPressed: onUndo,
            child: Text(context.l10n.undo),
          ),
          IconButton(
            tooltip: context.l10n.close,
            visualDensity: VisualDensity.compact,
            iconSize: 17,
            color: scheme.onSurfaceVariant,
            onPressed: onDismiss,
            icon: const Icon(Icons.close),
          ),
        ],
      ),
    );
  }
}
