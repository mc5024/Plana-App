import '../../../l10n/l10n.dart';
import '../assistant_settings.dart' show ThinkLevel;
import '../domain/agent_event.dart' show AgentFailure;
import 'anthropic_provider.dart' show AnthropicProvider;
import 'http_provider.dart';
import 'llm_provider.dart';

/// 会思考的 Gemini(2.5 起)。只有这些认 `include_thoughts`。
final _geminiThinks = RegExp(r'gemini-(?:2\.5|[3-9])', caseSensitive: false);

/// Gemini 兼容口、通义的思考预算(token)。
int _thinkBudget(ThinkLevel l) => switch (l) {
  ThinkLevel.off => 0,
  ThinkLevel.low => 1024,
  ThinkLevel.high => 16384,
  ThinkLevel.ultra => 24576,
  _ => 8192,
};

/// 走 OpenAI 格式的 Claude(OpenRouter、各家中转)。
final _claudeModel = RegExp(r'claude', caseSensitive: false);

/// Claude 的缓存标记,见 `anthropic_provider.dart`。
const _cache = {'type': 'ephemeral'};

/// 请求被拒时报错原话里出现这些,多半是不认我们加的 `stream_options` / `cache_control`
/// (老中转、严格校验字段的本地推理)。
const _extrasRejected = [
  'stream_options',
  'include_usage',
  'cache_control',
  'unrecognized',
  'unknown field',
  'unknown param',
  'unknown name',
  'extra',
  'additional propert',
  'not permitted',
  'not supported',
  'unsupported',
  'invalid type',
  'expected string',
  'must be a string',
];

/// [host] 是 [domain] 本身或它的子域。
bool _hostIs(String host, String domain) =>
    host == domain || host.endsWith('.$domain');

/// OpenAI 兼容的一条消息(非流式的 `message` / 流式的 `delta`)→ 正文与思考。
///
/// 「OpenAI 兼容」只兼容到正文为止,思考各家各写各的:
///   · `reasoning_content`:DeepSeek、通义、智谱、豆包、Kimi、硅基流动、LM Studio、老版 vLLM;
///     多数中转把 Claude / Gemini 的思考也转成这个
///   · `reasoning`:OpenRouter、Ollama、新版 vLLM
///   · `reasoning_details[]`:OpenRouter 的另一份,有的模型 `reasoning` 空着、
///     思考只在这里(原文 `text` 或摘要 `summary`;加密的那种没字可看)
///   · `content` 是分段数组、思考段 `type: thinking`:Mistral 的推理模型
/// 写在正文里的 `<think>` 那一派(MiniMax、部分本地模型)不在这里,留在正文里由
/// `reply_parser` 切。
LlmText openAiMessage(Map m) {
  final text = StringBuffer();
  final think = StringBuffer();
  final c = m['content'];
  if (c is String) {
    text.write(c);
  } else if (c is List) {
    for (final p in c) {
      if (p is! Map) continue;
      if (p['type'] == 'thinking') {
        think.write(_flatText(p['thinking']));
      } else if (p['text'] is String) {
        text.write(p['text']);
      }
    }
  }
  // reasoning_content 是空串时(有的中转两个字段都带)退到 reasoning
  final rc = m['reasoning_content'];
  final r = rc is String && rc.isNotEmpty ? rc : m['reasoning'];
  if (r is String && r.isNotEmpty) {
    think.write(r);
  } else if (m['reasoning_details'] case final List details) {
    for (final d in details) {
      if (d is! Map) continue;
      final t = d['text'] ?? d['summary'];
      if (t is String) think.write(t);
    }
  }
  return (text: text.toString(), reasoning: think.toString());
}

/// 字符串原样;分段数组(`[{type: text, text}]`)拼起来。
String _flatText(Object? v) => switch (v) {
  final String s => s,
  final List l => [
    for (final p in l)
      if (p is String)
        p
      else if (p is Map && p['text'] is String)
        p['text'] as String,
  ].join(),
  _ => '',
};

/// OpenAI 兼容(`/chat/completions`,`Authorization: Bearer`)。绝大多数中转、本地推理都是这个。
class OpenAiProvider extends HttpLlmProvider {
  OpenAiProvider(super.endpoint);

  @override
  Map<String, String> get authHeaders => {'Authorization': 'Bearer $apiKey'};

  /// 模型是 Claude:OpenAI 和多数国产模型按前缀自动缓存,Claude 换了个壳也还是
  /// 不标就不缓存。OpenRouter、LiteLLM、new-api 这些都认 OpenAI 格式分段里的
  /// `cache_control`,原样转给 Claude。
  bool get _claude => _claudeModel.hasMatch(endpoint.model);

  @override
  Map<String, dynamic> requestBody(LlmRequest r, {required bool stream}) {
    final claude = _claude;
    return {
      'model': endpoint.model,
      'messages': [
        {
          'role': 'system',
          'content': claude && r.system.isNotEmpty
              ? [
                  {'type': 'text', 'text': r.system, 'cache_control': _cache},
                ]
              : r.system,
        },
        for (final (i, m) in r.messages.indexed)
          {
            'role': m.role,
            'content': _content(
              m,
              cache: claude && AnthropicProvider.cachePoint(r, i),
            ),
          },
      ],
      if (stream) ...{
        'stream': true,
        // 不要的话流式回复一个字的用量都不报(非流式默认就带)
        'stream_options': {'include_usage': true},
      },
      ..._think(r.think, stream: stream),
    };
  }

  /// 一条消息的 content:有图就分段,图在前字在后。[cache] = 在文字那段挂 Claude
  /// 的缓存标记(只有图没字的不挂:有的中转只认文字段上的标记)。
  static Object _content(LlmMessage m, {required bool cache}) {
    if (m.images.isEmpty && (!cache || m.content.isEmpty)) return m.content;
    return [
      for (final i in m.images)
        {
          'type': 'image_url',
          'image_url': {'url': 'data:${i.mime};base64,${i.data}'},
        },
      if (m.content.isNotEmpty)
        {'type': 'text', 'text': m.content, if (cache) 'cache_control': _cache},
    ];
  }

  /// 我们自己加的 `stream_options` / `cache_control` 被拒了:去掉再发一次,和没加之前
  /// 一模一样 —— 为了看用量、为了省钱把人整个挡在外面不值。
  ///
  /// 只在报错原话像是不认字段时重发([_extrasRejected]),别的错(Key 不对、模型名写错)
  /// 照常报,不白跑一趟。
  @override
  Map<String, dynamic>? retryBody(
    Map<String, dynamic> body,
    int status,
    String error,
  ) {
    if (status != 400 && status != 422) return null;
    final msgs = body['messages'];
    bool marked(Object? m) =>
        m is Map &&
        m['content'] is List &&
        (m['content'] as List).any(
          (p) => p is Map && p.containsKey('cache_control'),
        );
    final hasMarks = msgs is List && msgs.any(marked);
    if (!hasMarks && !body.containsKey('stream_options')) return null;
    final e = error.toLowerCase();
    if (!_extrasRejected.any(e.contains)) return null;
    return {
      for (final k in body.keys)
        if (k != 'stream_options') k: body[k],
      if (msgs is List)
        'messages': [
          for (final m in msgs)
            marked(m) ? {...(m as Map), 'content': _unmark(m['content'])} : m,
        ],
    };
  }

  /// 去掉分段上的缓存标记。本来是纯文字、为了挂标记才拆成一段的,还原成字符串。
  static Object? _unmark(Object? content) {
    if (content is! List) return content;
    final parts = [
      for (final p in content)
        if (p is Map)
          {
            for (final e in p.entries)
              if (e.key != 'cache_control') e.key: e.value,
          }
        else
          p,
    ];
    if (parts case [{'type': 'text', 'text': final String t}]) return t;
    return parts;
  }

  @override
  Map<String, dynamic> thinkFields(ThinkLevel level) =>
      _think(level, stream: true);

  /// `reasoning_effort` 两头都封顶:没有「关」,minimal 是最低;没有「超高」,high 是最高。
  ///
  /// 「OpenAI 兼容」只兼容到正文为止,几家认得出地址的服务商另有自己的思考开关,
  /// 只对它们发(OpenAI 官方见到不认识的字段是 400)。
  /// [stream]:通义的开源模型开着思考时只能流式,非流式带 `enable_thinking: true` 直接 400。
  Map<String, dynamic> _think(ThinkLevel level, {required bool stream}) {
    final host = endpoint.chatUri.host.toLowerCase();
    // Gemini 的 OpenAI 兼容口:思考要在 extra_body 里另开,开了才会把思考
    // 包成 `<thought>` 写进正文;`reasoning_effort` 和预算两个只能给一个
    if (_hostIs(host, 'generativelanguage.googleapis.com')) {
      if (level == ThinkLevel.auto && !_geminiThinks.hasMatch(endpoint.model)) {
        return const {};
      }
      return {
        'extra_body': {
          'google': {
            'thinking_config': {
              if (level != ThinkLevel.auto)
                'thinking_budget': _thinkBudget(level),
              if (level != ThinkLevel.off) 'include_thoughts': true,
            },
          },
        },
      };
    }
    if (level == ThinkLevel.auto) return const {};
    final on = level != ThinkLevel.off;
    return {
      'reasoning_effort': switch (level) {
        ThinkLevel.off => 'minimal',
        ThinkLevel.low => 'low',
        ThinkLevel.high || ThinkLevel.ultra => 'high',
        _ => 'medium',
      },
      // 通义:思考靠 enable_thinking 开关,不认 reasoning_effort
      if (host.startsWith('dashscope') && _hostIs(host, 'aliyuncs.com'))
        if (!on)
          'enable_thinking': false
        else if (stream) ...{
          'enable_thinking': true,
          'thinking_budget': _thinkBudget(level),
        },
      // 智谱 / 豆包:thinking.type 开关
      if (_hostIs(host, 'bigmodel.cn') ||
          _hostIs(host, 'z.ai') ||
          _hostIs(host, 'volces.com'))
        'thinking': {'type': on ? 'enabled' : 'disabled'},
    };
  }

  @override
  String? thinkNote(ThinkLevel level) => switch (level) {
    ThinkLevel.off => l10nNow.thinkNoOffFormat,
    ThinkLevel.ultra => l10nNow.thinkNoUltraFormat,
    _ => null,
  };

  /// `delta` 的正文与思考,见 [openAiMessage]。老式补全接口没有 delta,只有 text。
  @override
  LlmText parseDelta(Object? frame) {
    const none = (text: '', reasoning: '');
    final first = _firstChoice(frame);
    if (first == null) return none;
    final d = first['delta'];
    if (d is! Map) {
      return (
        text: first['text'] is String ? first['text'] as String : '',
        reasoning: '',
      );
    }
    return openAiMessage(d);
  }

  @override
  String parseRefusalDelta(Object? frame) {
    final first = _firstChoice(frame);
    final d = first?['delta'];
    return d is Map && d['refusal'] is String ? d['refusal'] as String : '';
  }

  @override
  AgentFailure? checkStreamIssue(Object? frame) =>
      _finishIssue(_firstChoice(frame));

  @override
  AgentFailure? checkResponseIssue(Object? body) {
    final first = _firstChoice(body);
    if (first == null) return null;
    final msg = first['message'];
    if (msg is Map && msg['refusal'] is String) {
      final ref = (msg['refusal'] as String).trim();
      if (ref.isNotEmpty) return AgentFailure(ref);
    }
    return _finishIssue(first);
  }

  static Map<dynamic, dynamic>? _firstChoice(Object? body) {
    if (body is! Map) return null;
    final choices = body['choices'];
    if (choices is! List || choices.isEmpty) return null;
    final first = choices.first;
    return first is Map ? first : null;
  }

  static AgentFailure? _finishIssue(Map<dynamic, dynamic>? choice) {
    if (choice == null) return null;
    final reason = choice['finish_reason'];
    return switch (reason) {
      'content_filter' => AgentFailure('finish_reason: content_filter'),
      'length' => AgentFailure('finish_reason: length'),
      _ => null,
    };
  }

  /// `choices[0].message` 的正文,老式补全接口是 `choices[0].text`。
  @override
  String parseResponse(Object? body) {
    final first = _firstChoice(body);
    if (first == null) return '';
    final msg = first['message'];
    if (msg is Map) return openAiMessage(msg).text;
    return first['text']?.toString() ?? '';
  }

  @override
  String parseResponseReasoning(Object? body) {
    final msg = _firstChoice(body)?['message'];
    return msg is Map ? openAiMessage(msg).reasoning : '';
  }

  /// `{"data":[{"id":"gpt-4o"}]}`
  @override
  List<String> parseModels(Object? body) =>
      body is Map ? modelIdsOf(body['data']) : const [];
}
