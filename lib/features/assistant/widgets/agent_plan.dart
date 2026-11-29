/// 结果条下面那一块「AI 打算怎么出」:要花点数时的授权卡,以及连续出图的进度条。
///
/// 动效照全局的节奏([Motion]):卡片从下方轻轻浮上来,高度用无回弹弹簧展开;点了之后
/// 原地交叉淡出成一枚小标签,不跳不闪。等待授权时图标缓缓呼吸,告诉人「这里在等你」,
/// 但不抢正文的戏;「减弱动态效果」开着时一律只淡入淡出。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/ui/fade_rise.dart';
import '../../../core/util/haptics.dart';
import '../../../l10n/l10n.dart';
import '../application/assistant_controller.dart';
import '../domain/agent_scope.dart';
import '../domain/conversation.dart';

class AgentPlan extends ConsumerWidget {
  const AgentPlan({super.key, required this.msg});

  final AssistantMsg msg;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final d = msg.draw;
    final progress = ref.watch(
      assistantProvider.select((s) => s.batches[msg.id]),
    );
    final Widget? approval = switch (d?.approval) {
      Approval.pending => _ApprovalCard(
        key: const ValueKey('pending'),
        msg: msg,
      ),
      Approval.approved => _Settled(
        key: const ValueKey('approved'),
        icon: Icons.check_circle_outline,
        label: context.l10n.approvalApproved,
      ),
      Approval.declined => _Settled(
        key: const ValueKey('declined'),
        icon: Icons.savings_outlined,
        label: switch (d?.effectiveSize) {
          (final w, final h) when d!.paidSize => context.l10n.approvalDeclined(
            '$w×$h',
          ),
          _ => context.l10n.approvalDeclinedPlain,
        },
      ),
      _ => null,
    };
    final batch = d != null && (d.isBatch || progress != null)
        ? _BatchBar(msg: msg, draw: d, progress: progress)
        : null;
    return AnimatedSize(
      duration: Motion.medium,
      curve: Motion.emphasized,
      alignment: Alignment.topLeft,
      child: approval == null && batch == null
          ? const SizedBox(width: double.infinity)
          : Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedSwitcher(
                    duration: Motion.slow,
                    reverseDuration: Motion.quick,
                    // 旧卡先淡走,新标签等它差不多走完再浮上来:两样不叠在一起糊成一团
                    switchInCurve: const Interval(
                      .3,
                      1,
                      curve: Motion.emphasized,
                    ),
                    switchOutCurve: Curves.easeIn,
                    transitionBuilder: FadeRise.transition(dy: .12),
                    layoutBuilder: (current, previous) => Stack(
                      alignment: Alignment.topLeft,
                      children: [...previous, ?current],
                    ),
                    child: approval ?? const SizedBox(key: ValueKey('none')),
                  ),
                  if (approval != null && batch != null)
                    const SizedBox(height: 8),
                  ?batch,
                ],
              ),
            ),
    );
  }
}

/// 等用户点头的那张卡。
class _ApprovalCard extends ConsumerWidget {
  const _ApprovalCard({super.key, required this.msg});

  final AssistantMsg msg;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final l = context.l10n;
    final d = msg.draw!;
    final n = ref.read(assistantProvider.notifier);
    // 照「允许」之后的样子算:这张卡问的就是它
    final cost = n.planCost(d.copyWith(approval: Approval.approved));
    final lines = [
      if (d.paidSize) l.approvalSize('${d.width}×${d.height}'),
      if (d.isBatch) l.approvalBatch(d.total),
    ];
    void pick(bool allow) {
      Haptics.selection();
      n.decide(msg.id, allow: allow);
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      decoration: BoxDecoration(
        color: scheme.primaryContainer.withValues(alpha: .38),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.primary.withValues(alpha: .22)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              _Breathing(
                child: Icon(
                  Icons.auto_awesome,
                  size: 16,
                  color: scheme.primary,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l.approvalTitle,
                  style: context.texts.labelLarge!.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (cost > 0)
                Text(
                  l.approvalCost(cost),
                  style: context.texts.labelMedium!.copyWith(
                    color: scheme.primary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          for (final t in lines)
            Padding(
              padding: const EdgeInsets.only(left: 24, top: 2),
              child: Text(
                t,
                style: context.texts.bodySmall!.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => pick(false),
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 34),
                  foregroundColor: scheme.onSurfaceVariant,
                ),
                child: Text(l.approvalFree),
              ),
              const SizedBox(width: 6),
              FilledButton(
                onPressed: () => pick(true),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                ),
                child: Text(l.approvalAllow),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 点过之后留下的那枚小标签。
class _Settled extends StatelessWidget {
  const _Settled({super.key, required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final color = context.scheme.outline;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 13, color: color),
        const SizedBox(width: 5),
        Text(label, style: context.texts.labelSmall!.copyWith(color: color)),
      ],
    );
  }
}

/// 连续出图:没开始时是一颗「连续生成 N 张」,跑起来是一条缓缓推进的进度条。
class _BatchBar extends ConsumerWidget {
  const _BatchBar({required this.msg, required this.draw, this.progress});

  final AssistantMsg msg;
  final DrawProposal draw;
  final BatchProgress? progress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final l = context.l10n;
    final n = ref.read(assistantProvider.notifier);
    final p = progress;
    final frames = draw.frames.length;
    final Widget body = p == null
        ? Row(
            key: const ValueKey('idle'),
            children: [
              Icon(Icons.burst_mode_outlined, size: 16, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  frames > 1
                      ? l.agentBatchFrames(frames, draw.count)
                      : l.approvalBatch(draw.total),
                  style: context.texts.labelMedium!.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              FilledButton.tonal(
                // 等授权时先别让人绕过去:点了卡上的「允许 / 只用免费的」再说
                onPressed: draw.approval.waiting
                    ? null
                    : () {
                        Haptics.selection();
                        n.runBatch(msg.id);
                      },
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                ),
                child: Text(l.agentBatchRun(draw.total)),
              ),
            ],
          )
        : Column(
            key: const ValueKey('running'),
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: AnimatedSwitcher(
                      duration: Motion.fast,
                      transitionBuilder: FadeRise.transition(dy: .25),
                      layoutBuilder: (current, previous) => Stack(
                        alignment: Alignment.centerLeft,
                        children: [...previous, ?current],
                      ),
                      child: Text(
                        p.stopping
                            ? l.agentBatchStopping
                            : l.agentBatchProgress(
                                (p.done + 1).clamp(1, p.total),
                                p.total,
                              ),
                        key: ValueKey('${p.stopping}:${p.done}'),
                        style: context.texts.labelMedium!.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
                  AnimatedOpacity(
                    duration: Motion.fast,
                    opacity: p.stopping ? .4 : 1,
                    child: TextButton(
                      onPressed: p.stopping
                          ? null
                          : () {
                              Haptics.selection();
                              n.stopBatch(msg.id);
                            },
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 30),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                        foregroundColor: scheme.onSurfaceVariant,
                      ),
                      child: Text(l.agentBatchStop),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              // 每出完一张,进度条顺着弹簧曲线滑到新位置,不一格一格地跳
              TweenAnimationBuilder<double>(
                tween: Tween(end: p.total == 0 ? 0 : p.done / p.total),
                duration: Motion.slow,
                curve: Motion.emphasized,
                builder: (context, v, _) => ClipRRect(
                  borderRadius: BorderRadius.circular(99),
                  child: LinearProgressIndicator(
                    value: v,
                    minHeight: 4,
                    backgroundColor: scheme.surfaceContainerHighest,
                  ),
                ),
              ),
            ],
          );
    return AnimatedSwitcher(
      duration: Motion.medium,
      reverseDuration: Motion.quick,
      switchInCurve: Motion.emphasized,
      transitionBuilder: FadeRise.transition(dy: .15),
      layoutBuilder: (current, previous) => Stack(
        alignment: Alignment.topLeft,
        children: [...previous, ?current],
      ),
      child: body,
    );
  }
}

/// 缓慢的明暗呼吸,一次 1.8 秒。减弱动态效果时不动。
class _Breathing extends StatefulWidget {
  const _Breathing({required this.child});

  final Widget child;

  @override
  State<_Breathing> createState() => _BreathingState();
}

class _BreathingState extends State<_Breathing>
    with SingleTickerProviderStateMixin {
  late final _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.reduced(context)) {
      _c.value = 1;
      _c.stop();
    } else if (!_c.isAnimating) {
      _c.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _c.drive(
      Tween(begin: .45, end: 1.0).chain(CurveTween(curve: Curves.easeInOut)),
    ),
    child: widget.child,
  );
}
