/// AI 回复底下那行用量:这一轮花了多少 token、缓存读到多少、哪个模型、等了多久。
///
///     ⚡ 缓存命中 92% · 输入 18.2k · 输出 640 · 12.4 秒  ⌄   ← 折叠
///     Claude Opus 5.5 · 请求 3 次                               ← 展开
///     ▰▰▰▰▰▰▰▰▰▰▰▰▰▰▰▱▱
///     ● 缓存读取 16.8k  ● 写入缓存 1.2k  ● 全价 0.2k
///     输出 640 · 其中思考 210
///     第 1 次 · 输入 6.1k · 缓存命中 97% · 输出 120
///
/// 和查资料那条轨迹([ToolTrail])一个调子:不描边不铺底,是压在气泡底下的一行注解。
/// 接口没报用量的(后端渠道、有的中转)只写模型和用时,展开说一句为什么看不到。
library;

import 'package:flutter/material.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/l10n.dart';
import '../domain/usage.dart';

/// token 数写短:640、1.2k、18.2k、356k、1.2M。
String formatTokens(int n) {
  if (n < 1000) return '$n';
  if (n < 100000) {
    final k = (n / 1000).toStringAsFixed(1);
    return '${k.endsWith('.0') ? k.substring(0, k.length - 2) : k}k';
  }
  if (n < 1000000) return '${(n / 1000).round()}k';
  return '${(n / 1000000).toStringAsFixed(1)}M';
}

/// 0~1 → `92%`;有一点但不到 1% 的写 `<1%`,不写成 0%。
String formatRate(double r) =>
    r > 0 && r < .01 ? '<1%' : '${(r * 100).round()}%';

String _secs(int ms) => (ms / 1000).toStringAsFixed(1);

class UsageLine extends StatefulWidget {
  const UsageLine({super.key, required this.usage, this.onOpenAll});

  final TurnUsage usage;

  /// 展开后最底下「会话用量 ›」:去看这个会话 / 全部会话加起来。null = 不给。
  final VoidCallback? onOpenAll;

  @override
  State<UsageLine> createState() => _UsageLineState();
}

class _UsageLineState extends State<UsageLine> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return AnimatedSize(
      duration: Motion.reduced(context) ? Duration.zero : Motion.fast,
      curve: Motion.standard,
      alignment: Alignment.topLeft,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          _head(context, scheme),
          if (_open)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 2, 0, 4),
              child: _details(context, scheme),
            ),
        ],
      ),
    );
  }

  Widget _head(BuildContext context, ColorScheme scheme) {
    final u = widget.usage;
    final t = u.total;
    final l = context.l10n;
    final base = context.texts.labelMedium!.copyWith(
      color: scheme.onSurfaceVariant,
    );
    final (IconData icon, Color tint) = !u.reported
        ? (Icons.schedule_rounded, scheme.outline)
        : t.cacheRead > 0
        ? (Icons.bolt_rounded, scheme.primary)
        : t.cacheWrite > 0
        ? (Icons.bolt_outlined, scheme.tertiary)
        : (Icons.data_usage_rounded, scheme.outline);
    final parts = <InlineSpan>[
      if (!u.reported) ...[
        if (u.model.isNotEmpty) TextSpan(text: u.model),
      ] else ...[
        TextSpan(
          text: t.cacheRead > 0
              ? l.usageCacheHit(formatRate(t.hitRate))
              : t.cacheWrite > 0
              ? l.usageCacheWritten
              : l.usageCacheMiss,
          style: TextStyle(
            color: t.cacheRead > 0 || t.cacheWrite > 0 ? tint : null,
            fontWeight: t.cacheRead > 0 ? FontWeight.w700 : null,
          ),
        ),
        TextSpan(text: l.usageInput(formatTokens(t.input))),
        TextSpan(text: l.usageOutput(formatTokens(t.output))),
      ],
      if (u.ms > 0) TextSpan(text: l.usageSecs(_secs(u.ms))),
    ];
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => setState(() => _open = !_open),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(2, 5, 6, 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: tint),
              const SizedBox(width: 6),
              Flexible(
                child: Text.rich(
                  TextSpan(children: _dotted(parts)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: base,
                ),
              ),
              const SizedBox(width: 2),
              AnimatedRotation(
                turns: _open ? .5 : 0,
                duration: Motion.fast,
                child: Icon(Icons.expand_more, size: 15, color: scheme.outline),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _details(BuildContext context, ColorScheme scheme) {
    final u = widget.usage;
    final t = u.total;
    final l = context.l10n;
    final small = context.texts.labelSmall!.copyWith(
      color: scheme.onSurfaceVariant,
      height: 1.45,
    );
    final strong = TextStyle(
      color: scheme.onSurface,
      fontWeight: FontWeight.w600,
    );
    final n = u.requests.length;
    final head = <InlineSpan>[
      if (u.model.isNotEmpty) TextSpan(text: u.model, style: strong),
      if (n > 1) TextSpan(text: l.usageRequests(n)),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (head.isNotEmpty)
          Text.rich(TextSpan(children: _dotted(head)), style: small),
        if (!u.reported)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(l.usageNotReported, style: small),
          )
        else ...[
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 6),
            child: CacheBar(usage: t, maxWidth: 260),
          ),
          CacheLegend(usage: t, style: small),
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text.rich(
              TextSpan(
                children: _dotted([
                  TextSpan(text: l.usageOutput(formatTokens(t.output))),
                  if (t.reasoning > 0)
                    TextSpan(text: l.usageThinking(formatTokens(t.reasoning))),
                ]),
              ),
              style: small,
            ),
          ),
          // 一轮请求了好几次(查资料、回灌重写、重掷):每次都是整段再发一遍,
          // 缓存省的主要就在这几次之间,分开列才看得出来
          if (n > 1)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final (i, r) in u.requests.indexed)
                    Text.rich(
                      TextSpan(
                        children: _dotted([
                          TextSpan(text: l.usageRequestN(i + 1), style: strong),
                          if (r == null)
                            TextSpan(text: '—')
                          else ...[
                            TextSpan(text: l.usageInput(formatTokens(r.input))),
                            if (r.cacheRead > 0)
                              TextSpan(
                                text: l.usageCacheHit(formatRate(r.hitRate)),
                                style: TextStyle(color: scheme.primary),
                              ),
                            TextSpan(
                              text: l.usageOutput(formatTokens(r.output)),
                            ),
                          ],
                        ]),
                      ),
                      style: small,
                    ),
                ],
              ),
            ),
        ],
        if (widget.onOpenAll case final open?)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: TextButton(
              onPressed: open,
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: const Size(0, 32),
                visualDensity: VisualDensity.compact,
                textStyle: context.texts.labelMedium,
              ),
              child: Text('${l.usageOpen} ›'),
            ),
          ),
      ],
    );
  }
}

/// [CacheBar] 的图例:缓存读取 · 写入缓存 · 全价,是 0 的那段不列。
class CacheLegend extends StatelessWidget {
  const CacheLegend({super.key, required this.usage, required this.style});

  final TokenUsage usage;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l = context.l10n;
    final u = usage;
    return Wrap(
      spacing: 12,
      runSpacing: 2,
      children: [
        if (u.cacheRead > 0)
          _item(scheme.primary, l.usageCacheRead(formatTokens(u.cacheRead))),
        if (u.cacheWrite > 0)
          _item(scheme.tertiary, l.usageCacheWrite(formatTokens(u.cacheWrite))),
        if (u.fresh > 0)
          _item(scheme.outlineVariant, l.usageFresh(formatTokens(u.fresh))),
      ],
    );
  }

  Widget _item(Color color, String label) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 6,
        height: 6,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
      const SizedBox(width: 5),
      Text(label, style: style),
    ],
  );
}

/// 几段之间插「 · 」。
List<InlineSpan> _dotted(List<InlineSpan> parts) => [
  for (final (i, p) in parts.indexed) ...[
    if (i > 0) const TextSpan(text: ' · '),
    p,
  ],
];

/// 输入的构成:缓存读的、写进缓存的、全价的,按比例排成一根细条。出现时从左往右长出来。
class CacheBar extends StatelessWidget {
  const CacheBar({
    super.key,
    required this.usage,
    this.maxWidth = double.infinity,
    this.height = 6,
  });

  final TokenUsage usage;
  final double maxWidth;
  final double height;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final total = usage.input;
    final segs = [
      (usage.cacheRead, scheme.primary),
      (usage.cacheWrite, scheme.tertiary),
      (usage.fresh, scheme.outlineVariant),
    ].where((s) => s.$1 > 0).toList();
    if (total <= 0 || segs.isEmpty) return const SizedBox.shrink();
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: 1),
        duration: Motion.reduced(context) ? Duration.zero : Motion.slow,
        curve: Motion.emphasized,
        builder: (context, v, child) => Align(
          alignment: Alignment.centerLeft,
          widthFactor: 1,
          child: FractionallySizedBox(
            widthFactor: v.clamp(0.0, 1.0),
            child: child,
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(height / 2),
          child: SizedBox(
            height: height,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, (n, c)) in segs.indexed) ...[
                  if (i > 0) const SizedBox(width: 2),
                  Expanded(
                    flex: (n * 1000 / total).round().clamp(1, 1000),
                    child: ColoredBox(color: c),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
