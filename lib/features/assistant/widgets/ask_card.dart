/// AI 反过来问的那一句:问题 + 几个候选答案,点一下就把它当下一句发出去。
///
/// 选项依次轻轻浮上来(每个晚几十毫秒),点中的那个原地染上主色、打勾,其余淡下去,
/// 之后这张卡就定格成「问过什么、答了什么」。只有最新、还没被回答的那张能点;
/// 回答也可以直接在输入框里打,卡上那行小字提醒这一点。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/util/haptics.dart';
import '../../../l10n/l10n.dart';
import '../application/assistant_controller.dart';
import '../domain/conversation.dart';

class AskCard extends ConsumerStatefulWidget {
  const AskCard({super.key, required this.msg, this.fontSize = 15});

  final AssistantMsg msg;
  final double fontSize;

  @override
  ConsumerState<AskCard> createState() => _AskCardState();
}

class _AskCardState extends ConsumerState<AskCard>
    with SingleTickerProviderStateMixin {
  late final _intro = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 650),
  );

  /// 刚点的那个:回复还没回来时先把它点亮,不让人以为没点上。
  String? _picked;

  @override
  void initState() {
    super.initState();
    // 已经答过的(翻历史、重开 App)直接是定格的样子,不再播进场
    final answered = _answerOf(ref.read(assistantProvider).msgs) != null;
    if (answered) {
      _intro.value = 1;
    } else {
      _intro.forward();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.reduced(context)) _intro.value = 1;
  }

  @override
  void dispose() {
    _intro.dispose();
    super.dispose();
  }

  /// 这一问之后用户说的第一句;还没人答返回 null。
  String? _answerOf(List<AssistantMsg> msgs) {
    final i = msgs.indexWhere((m) => m.id == widget.msg.id);
    if (i < 0) return null;
    for (final m in msgs.skip(i + 1)) {
      if (m.role == MsgRole.user) return m.text.trim();
    }
    return null;
  }

  void _pick(String option) {
    Haptics.selection();
    setState(() => _picked = option);
    ref.read(assistantProvider.notifier).submit(option);
  }

  @override
  Widget build(BuildContext context) {
    final ask = widget.msg.ask!;
    final scheme = context.scheme;
    final msgs = ref.watch(assistantProvider.select((s) => s.msgs));
    final queued = ref.watch(
      assistantProvider.select((s) => s.queue.map((q) => q.text).toList()),
    );
    final answer = _answerOf(msgs) ?? _picked ?? queued.firstOrNull?.trim();
    final open = answer == null && msgs.lastOrNull?.id == widget.msg.id;
    final textStyle = context.texts.bodyMedium!.copyWith(
      fontSize: widget.fontSize,
      height: 1.5,
      fontWeight: FontWeight.w600,
    );

    Animation<double> step(int i) => CurvedAnimation(
      parent: _intro,
      curve: Interval(
        (i * .12).clamp(0, .6),
        (i * .12 + .55).clamp(0, 1),
        curve: Motion.emphasized,
      ),
    );

    Widget rise(int i, Widget child) {
      final a = step(i);
      return FadeTransition(
        opacity: a,
        child: SlideTransition(
          position: a.drive(
            Tween(begin: const Offset(0, .35), end: Offset.zero),
          ),
          child: child,
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        rise(
          0,
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Icon(
                  Icons.help_outline_rounded,
                  size: widget.fontSize + 2,
                  color: scheme.primary,
                ),
              ),
              const SizedBox(width: 7),
              Expanded(child: Text(ask.question, style: textStyle)),
            ],
          ),
        ),
        if (ask.options.isNotEmpty) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final (i, o) in ask.options.indexed)
                rise(
                  i + 1,
                  _Option(
                    label: o,
                    chosen: answer == o,
                    dimmed: answer != null && answer != o,
                    onTap: open ? () => _pick(o) : null,
                  ),
                ),
            ],
          ),
        ],
        AnimatedSize(
          duration: Motion.medium,
          curve: Motion.emphasized,
          alignment: Alignment.topLeft,
          child: open
              ? rise(
                  ask.options.length + 1,
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      context.l10n.askTypeHint,
                      style: context.texts.labelSmall!.copyWith(
                        color: scheme.outline,
                      ),
                    ),
                  ),
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }
}

/// 一个候选答案。点中的染主色打勾,没点中的淡下去。
class _Option extends StatelessWidget {
  const _Option({
    required this.label,
    required this.chosen,
    required this.dimmed,
    this.onTap,
  });

  final String label;
  final bool chosen;
  final bool dimmed;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final fg = chosen ? scheme.onPrimaryContainer : scheme.onSurface;
    return AnimatedOpacity(
      duration: Motion.medium,
      curve: Motion.standard,
      opacity: dimmed ? .42 : 1,
      child: AnimatedContainer(
        duration: Motion.medium,
        curve: Motion.emphasized,
        decoration: BoxDecoration(
          color: chosen ? scheme.primaryContainer : scheme.surface,
          borderRadius: BorderRadius.circular(99),
          border: Border.all(
            color: chosen
                ? scheme.primary.withValues(alpha: .5)
                : scheme.outlineVariant,
          ),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(99),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AnimatedSize(
                    duration: Motion.medium,
                    curve: Motion.snappy,
                    child: chosen
                        ? Padding(
                            padding: const EdgeInsets.only(right: 5),
                            child: Icon(Icons.check, size: 15, color: fg),
                          )
                        : const SizedBox.shrink(),
                  ),
                  Text(
                    label,
                    style: context.texts.labelLarge!.copyWith(
                      color: fg,
                      fontWeight: chosen ? FontWeight.w700 : FontWeight.w500,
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
