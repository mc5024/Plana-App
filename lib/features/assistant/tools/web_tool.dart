import 'package:flutter/material.dart' show Icons, IconData;

import '../../../l10n/l10n.dart';
import 'agent_tool.dart';
import 'my_library.dart';
import 'tool_context.dart';

/// 网络搜索:查模型不认识的新角色、新作品、梗和设定。
class WebSearchTool extends AgentTool {
  const WebSearchTool();

  @override
  String get name => 'web_search';

  @override
  String get label => l10nNow.toolWebSearch;

  @override
  IconData get icon => Icons.travel_explore;

  @override
  List<ToolParam> get params => const [
    ToolParam('query', 'string', required: true),
    ToolParam('limit', 'integer'),
  ];

  @override
  Future<ToolOutcome> call(ToolContext ctx, Map<String, dynamic> args) async {
    final web = ctx.web;
    if (web == null) {
      return const ToolOutcome({'error': '网络搜索没有配置好，告诉用户去「工具」页设置搜索源'});
    }
    final query = '${args['query'] ?? ''}'.trim();
    if (query.isEmpty) return const ToolOutcome({'error': 'query 不能为空'});
    final r = await web.search(query, limit: intArg(args['limit'], 5));
    return ToolOutcome({
      'source': r.source.label,
      if (r.note.isNotEmpty) 'note': r.note,
      'results': [
        for (final h in r.hits)
          {'title': h.title, 'url': h.url, 'snippet': h.snippet},
      ],
    });
  }
}

/// 读网页:搜索结果里值得细看的那一条、或用户贴来的链接。
class ReadWebpageTool extends AgentTool {
  const ReadWebpageTool();

  @override
  String get name => 'read_webpage';

  @override
  String get label => l10nNow.toolReadWebpage;

  @override
  IconData get icon => Icons.article_outlined;

  @override
  List<ToolParam> get params => const [
    ToolParam('url', 'string', required: true),
  ];

  /// 用户这句话里贴的链接:直接告诉模型可以读。
  static final _link = RegExp(r'https?://[^\s<>"，。]+');

  @override
  Future<ToolBlock?> prefetch(ToolContext ctx) async {
    final links = _link.allMatches(ctx.userText).map((m) => m[0]!).toSet();
    if (links.isEmpty || ctx.web == null) return null;
    return ToolBlock(
      '[用户贴的链接] 需要时用 read_webpage 读：\n${links.take(3).join('\n')}',
    );
  }

  @override
  Future<ToolOutcome> call(ToolContext ctx, Map<String, dynamic> args) async {
    final web = ctx.web;
    if (web == null) {
      return const ToolOutcome({'error': '网络访问没有配置好'});
    }
    final url = '${args['url'] ?? ''}'.trim();
    if (url.isEmpty) return const ToolOutcome({'error': 'url 不能为空'});
    final page = await web.read(url);
    return ToolOutcome({'url': url, 'title': page.title, 'text': page.text});
  }
}
