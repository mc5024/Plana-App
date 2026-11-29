import 'package:flutter/material.dart' show Icons, IconData;

import '../../../l10n/l10n.dart';
import '../domain/agent_result.dart' show AgentAsk;
import 'agent_tool.dart';
import 'tool_context.dart';

/// 反过来问用户一句:拿不准、而且猜错了这张图就白画的时候用。
///
/// 照 pi 的 `terminate`:这个工具不在循环里执行,模型一调它这一轮就收尾,问题连同
/// 选项挂在这条回复上;用户点一个选项(或者自己打字)就是下一轮的提问,上下文完整。
/// 不在一轮里干等:人可能过几个小时才回来,挂着一条没完的请求没有意义。
class AskUserTool extends AgentTool {
  const AskUserTool();

  static const toolName = 'ask_user';

  @override
  String get name => toolName;

  @override
  String get label => l10nNow.toolAskUser;

  @override
  IconData get icon => Icons.forum_outlined;

  @override
  List<ToolParam> get params => const [
    ToolParam('question', 'string', required: true),
    ToolParam('options', 'array'),
  ];

  /// 正常走不到这里:运行时见到它就收尾(见 `LocalAgentRuntime`)。只有问题写空了
  /// 才会落到这儿,告诉模型补上。
  @override
  Future<ToolOutcome> call(ToolContext ctx, Map<String, dynamic> args) async =>
      const ToolOutcome({'error': 'question 不能为空：写清楚要问用户什么'});
}

/// 调用参数 → 提问;问题是空的返回 null。
AgentAsk? askOf(Map<String, dynamic> args) {
  final q = '${args['question'] ?? ''}'.trim();
  if (q.isEmpty) return null;
  final raw = args['options'];
  final list = switch (raw) {
    final List l => [for (final o in l) '${o is Map ? o['label'] ?? '' : o}'],
    final String s => s.split(RegExp(r'[,，/|｜\n]')),
    _ => const <String>[],
  };
  final seen = <String>{};
  final options = [
    for (final o in list.map((e) => e.trim()))
      if (o.isNotEmpty && seen.add(o)) o,
  ].take(AgentAsk.maxOptions).toList();
  return AgentAsk(question: q, options: options);
}
