import 'package:flutter/material.dart' show Icons, IconData;

import '../../../l10n/l10n.dart';
import 'agent_tool.dart';
import 'my_library.dart';
import 'tool_context.dart';

const kOcBlock = '[OC 角色]';

/// 使用角色库:用户 OC 库里的角色,按名字 / 别名关键词匹配。开着 OC 占位符时只给模型占位符。
class SearchOcTool extends AgentTool {
  const SearchOcTool();

  @override
  String get name => 'search_oc';

  @override
  String get label => l10nNow.toolSearchOc;

  @override
  IconData get icon => Icons.person_outline;

  @override
  List<ToolParam> get params => const [
    ToolParam('query', 'string', required: true),
  ];

  @override
  List<ToolOption> get options => [
    ToolOption(
      'placeholders',
      () => l10nNow.ocPlaceholder,
      () => l10nNow.ocPlaceholderDesc,
    ),
  ];

  @override
  Future<String> systemNote(ToolContext ctx) async =>
      ctx.settings.ocPlaceholders ? ctx.texts.get('oc_placeholder_mode') : '';

  /// 原话里点到的 OC → [OC 角色] 块。OC 默认只活在点到它的那一轮;开着占位符时同画师串,
  /// 这轮没点到就补账本里记着的。
  @override
  Future<ToolBlock?> prefetch(ToolContext ctx) async {
    final placeholders = ctx.settings.ocPlaceholders;
    if (placeholders) {
      // 库里的 OC 都进映射:优先记中文名,避免本地 OC 折成内部随机 ID
      for (final oc in ctx.ocs) {
        if (oc.zhName.isNotEmpty) ctx.ocPlan.add(oc.zhName, oc.tagGroup);
        if (oc.enName.isNotEmpty &&
            (oc.zhName.isEmpty || !isInternalOcId(oc.enName))) {
          ctx.ocPlan.add(oc.enName, oc.tagGroup);
        }
      }
      for (final e in (ctx.remembered['oc'] ?? const {}).entries) {
        ctx.ocPlan.add(e.key, e.value);
      }
    }
    final hits = matchOcs(ctx.userText, ctx.ocs);
    final shown = placeholders && hits.isEmpty
        ? [
            for (final e in (ctx.remembered['oc'] ?? const {}).entries)
              if (e.key.isNotEmpty && e.value.isNotEmpty) (e.key, e.value),
          ].take(kBlockMax).toList()
        : hits;
    final lines = [
      for (final (name, tags) in shown)
        if (name.isNotEmpty && tags.isNotEmpty)
          '$name → ${placeholders ? ctx.ocPlan.add(name, tags) : tags}',
    ];
    if (lines.isEmpty) return null;
    return ToolBlock(
      [
        kOcBlock,
        if (placeholders) ctx.texts.get('oc_block_note'),
        ...lines,
      ].join('\n'),
      resources: {
        'oc': {for (final (name, tags) in hits) name: tags},
      },
    );
  }

  @override
  Future<ToolOutcome> call(ToolContext ctx, Map<String, dynamic> args) async {
    final placeholders = ctx.settings.ocPlaceholders;
    final found = searchOcs(ctx.ocs, '${args['query'] ?? ''}');
    return ToolOutcome(
      [
        for (final oc in found)
          {
            'name': oc.label,
            'aliases': [
              for (final a in [oc.zhName, ...oc.aliases])
                if (a.isNotEmpty && a != oc.label) a,
            ],
            'tags': placeholders
                ? ctx.ocPlan.add(oc.label, oc.tagGroup)
                : oc.tagGroup,
          },
      ],
      resources: placeholders
          ? {
              'oc': {for (final oc in found) oc.label: oc.tagGroup},
            }
          : const {},
    );
  }
}
