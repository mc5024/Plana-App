/// 「用量与缓存」:这个会话 / 全部会话一共用了多少 token、缓存命中多少、按模型和按会话各多少。
///
/// 数字都是从消息上记着的用量(`AssistantMsg.usage`)现算的,不另存一份:删掉的会话
/// 跟着不算,「从这里重新开始」退回去的也跟着退。
///
///     [ 这个会话 | 全部会话 ]
///     ┌ ⚡ 缓存命中            ┐
///     │ 87%                    │
///     │ 输入 138k 里有 120k 走了缓存
///     │ ▰▰▰▰▰▰▰▰▰▰▰▰▱▱▱        │
///     └ ● 缓存读取 ● 写入 ● 全价┘
///     输入 / 输出 / 请求
///     按模型 …
///     各会话 …(全部会话时)
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_theme.dart';
import '../../core/ui/expressive/expressive.dart';
import '../../l10n/l10n.dart';
import 'application/assistant_controller.dart';
import 'domain/conversation.dart';
import 'domain/usage.dart';
import 'widgets/usage_line.dart';

/// 打开「用量与缓存」。
Future<void> openUsagePage(BuildContext context, {bool all = false}) =>
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => AssistantUsagePage(all: all)),
    );

/// 这几条消息记着的用量汇总。
UsageSummary usageOfMsgs(Iterable<AssistantMsg> msgs) =>
    UsageSummary.of([for (final m in msgs) ?m.usage]);

class AssistantUsagePage extends ConsumerStatefulWidget {
  const AssistantUsagePage({super.key, this.all = false});

  /// 一进来看的是全部会话。
  final bool all;

  @override
  ConsumerState<AssistantUsagePage> createState() => _UsagePageState();
}

class _UsagePageState extends ConsumerState<AssistantUsagePage> {
  late bool _all = widget.all;

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(assistantProvider);
    final l = context.l10n;
    final current = usageOfMsgs(st.msgs);
    final archived = [
      for (final s in st.sessions)
        if (usageOfMsgs(s.msgs) case final u when !u.isEmpty) (s, u),
    ];
    final s = _all
        ? usageOfMsgs([...st.msgs, for (final a in st.sessions) ...a.msgs])
        : current;
    return Scaffold(
      appBar: AppBar(title: Text(l.usageTitle)),
      body: SafeArea(
        top: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
          children: [
            ButtonGroup<bool>(
              segments: [
                ButtonSegment(value: false, label: Text(l.usageThisChat)),
                ButtonSegment(value: true, label: Text(l.usageAllChats)),
              ],
              selected: {_all},
              onSelectionChanged: (v) => setState(() => _all = v.first),
              showSelectedIcon: false,
              expandedInsets: EdgeInsets.zero,
            ),
            const SizedBox(height: 16),
            // 切范围时整块淡换,不一格格跳
            AnimatedSwitcher(
              duration: Motion.reduced(context) ? Duration.zero : Motion.medium,
              switchInCurve: Motion.standard,
              switchOutCurve: Motion.standard,
              layoutBuilder: (cur, prev) => Stack(
                alignment: Alignment.topCenter,
                children: [...prev, ?cur],
              ),
              child: KeyedSubtree(
                key: ValueKey(_all),
                child: s.isEmpty
                    ? const _Empty()
                    : _Body(
                        summary: s,
                        chats: _all
                            ? [
                                if (!current.isEmpty)
                                  (l.usageCurrentChat, null, current),
                                for (final (a, u) in archived)
                                  (a.title, a.at, u),
                              ]
                            : const [],
                      ),
              ),
            ),
            if (_all) ...[
              const SizedBox(height: 14),
              Text(
                l.usageScopeNote,
                style: context.texts.bodySmall!.copyWith(
                  color: context.scheme.outline,
                  height: 1.6,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 一个会话在「各会话」里的一行:标题、时间(当前那段是 null)、用量。
typedef _Chat = (String title, int? at, UsageSummary usage);

class _Body extends StatelessWidget {
  const _Body({required this.summary, required this.chats});

  final UsageSummary summary;
  final List<_Chat> chats;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final s = summary;
    final t = s.total;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Hero(usage: t),
        const SizedBox(height: 10),
        ListGroup(
          children: [
            _Stat(l.usageInputLabel, formatTokens(t.input)),
            _Stat(
              l.usageOutputLabel,
              [
                formatTokens(t.output),
                if (t.reasoning > 0) l.usageThinking(formatTokens(t.reasoning)),
              ].join(' · '),
            ),
            _Stat(
              l.usageRequestsLabel,
              '${l.usageTimesN(s.requests + s.unreported)} · '
              '${l.turnsN(s.turns)}',
            ),
            if (s.unreported > 0)
              _Stat(l.usageUnreportedLabel, l.usageTimesN(s.unreported)),
          ],
        ),
        _section(context, l.usageByModel),
        ListGroup(
          children: [
            for (final m in s.models)
              _Row(
                title: m.model.isEmpty ? l.usageUnknownModel : m.model,
                usage: m.usage,
                extra: l.usageTimesN(m.requests + m.unreported),
                reported: m.requests > 0,
              ),
          ],
        ),
        if (chats.isNotEmpty) ...[
          _section(context, l.usageByChat),
          ListGroup(
            children: [
              for (final (title, at, u) in chats)
                _Row(
                  title: title,
                  usage: u.total,
                  extra: [
                    if (at != null) relativeWhen(at),
                    l.turnsN(u.turns),
                  ].join(' · '),
                  reported: u.requests > 0,
                  current: at == null,
                ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _section(BuildContext context, String title) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 22, 4, 8),
    child: Text(
      title,
      style: context.texts.titleSmall!.emphasized.copyWith(
        color: context.scheme.onSurfaceVariant,
      ),
    ),
  );
}

/// 头上那块:命中率的大字、一句话、构成条和图例。
class _Hero extends StatelessWidget {
  const _Hero({required this.usage});

  final TokenUsage usage;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l = context.l10n;
    final t = usage;
    final hit = t.cacheRead > 0;
    final small = context.texts.labelSmall!.copyWith(
      color: scheme.onSurfaceVariant,
      height: 1.45,
    );
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
      decoration: BoxDecoration(
        color: hit ? scheme.primaryContainer : scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(Corners.extraLarge),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              // 卡片本身就是 primaryContainer,形状再用它就隐身了:命中时反过来用实心主色
              ShapeIcon(
                hit ? Icons.bolt_rounded : Icons.data_usage_rounded,
                size: 32,
                color: hit ? scheme.primary : null,
                iconColor: hit ? scheme.onPrimary : null,
              ),
              const SizedBox(width: 10),
              Text(
                l.usageHitLabel,
                style: context.texts.titleSmall!.emphasized.copyWith(
                  color: hit
                      ? scheme.onPrimaryContainer
                      : scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          // 数字跟着范围切换滚过去,不是一下子换掉
          TweenAnimationBuilder<double>(
            tween: Tween(end: t.hitRate),
            duration: Motion.reduced(context) ? Duration.zero : Motion.slow,
            curve: Motion.emphasized,
            builder: (context, v, _) => Text(
              formatRate(v),
              style: context.texts.displayMedium!.emphasized.copyWith(
                color: hit ? scheme.onPrimaryContainer : scheme.outline,
                height: 1.1,
              ),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            l.usageHitSub(formatTokens(t.input), formatTokens(t.cacheRead)),
            style: context.texts.bodySmall!.copyWith(
              color: hit ? scheme.onPrimaryContainer : scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),
          CacheBar(usage: t, height: 8),
          const SizedBox(height: 8),
          CacheLegend(
            usage: t,
            style: small.copyWith(
              color: hit ? scheme.onPrimaryContainer : null,
            ),
          ),
        ],
      ),
    );
  }
}

/// 「输入 / 输出 / 请求」那几行:左边名目、右边数字。
class _Stat extends StatelessWidget {
  const _Stat(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 13, 16, 13),
    child: Row(
      children: [
        Text(label, style: context.texts.bodyMedium),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.end,
            style: context.texts.bodyMedium!.copyWith(
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    ),
  );
}

/// 按模型 / 按会话的一行:名字 + 命中率,下面一行输入输出,再一根细条。
class _Row extends StatelessWidget {
  const _Row({
    required this.title,
    required this.usage,
    required this.extra,
    required this.reported,
    this.current = false,
  });

  final String title;
  final TokenUsage usage;

  /// 副行末尾:请求次数 / 时间和轮数。
  final String extra;

  /// 有没有哪次报了用量;一次都没有的只写副行。
  final bool reported;

  /// 当前这段对话:标题加粗着色。
  final bool current;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l = context.l10n;
    final u = usage;
    final sub = context.texts.labelSmall!.copyWith(
      color: scheme.onSurfaceVariant,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.texts.bodyMedium!.copyWith(
                    fontWeight: FontWeight.w600,
                    color: current ? scheme.primary : null,
                  ),
                ),
              ),
              if (reported) ...[
                const SizedBox(width: 10),
                Text(
                  formatRate(u.hitRate),
                  style: context.texts.labelLarge!.copyWith(
                    color: u.cacheRead > 0 ? scheme.primary : scheme.outline,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 3),
          Text(
            [
              if (reported) ...[
                l.usageInput(formatTokens(u.input)),
                l.usageOutput(formatTokens(u.output)),
              ] else
                l.usageUnreportedLabel,
              extra,
            ].join(' · '),
            style: sub,
          ),
          if (reported && u.input > 0) ...[
            const SizedBox(height: 8),
            CacheBar(usage: u, height: 4),
          ],
        ],
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty();

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 40, 24, 24),
      child: Column(
        children: [
          const EmptyArt(Icons.data_usage_rounded),
          const SizedBox(height: 18),
          Text(l.usageEmptyTitle, style: context.texts.titleMedium!.emphasized),
          const SizedBox(height: 6),
          Text(
            l.usageEmptyBody,
            textAlign: TextAlign.center,
            style: context.texts.bodySmall!.copyWith(
              color: context.scheme.onSurfaceVariant,
              height: 1.6,
            ),
          ),
        ],
      ),
    );
  }
}
