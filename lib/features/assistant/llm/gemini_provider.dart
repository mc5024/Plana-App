import '../../../l10n/l10n.dart';
import '../assistant_settings.dart' show ThinkLevel;
import '../domain/agent_event.dart' show AgentFailure;
import 'http_provider.dart';
import 'llm_provider.dart';

/// Gemini 的思考旋钮按代分两种:2.x 及更早给 token 预算(`thinkingBudget`),
/// 3 及以后给档位(`thinkingLevel`)。发错一种会被 400 拒掉,两种一起发也拒。
enum GeminiThinking { budget, level }

const _blockedFinishReasons = {
  'SAFETY',
  'PROHIBITED_CONTENT',
  'RECITATION',
  'MAX_TOKENS',
  'BLOCKLIST',
  'SPII',
};

/// 按模型名认是哪一种。仅 Gemini 3+ / latest / 代号系列走档位,其余按预算。
GeminiThinking geminiThinkingOf(String model) {
  final m = model.trim().toLowerCase();
  if (RegExp(r'gemini-[12](?:[.\-]|$)').hasMatch(m)) {
    return GeminiThinking.budget;
  }
  if (RegExp(
    r'gemini-(?:[3-9]|\d{2,})(?:[.\-]|$)|gemini-(?:flash|pro)-latest\b|\b(?:argon|carbon|hydrogen)\b',
  ).hasMatch(m)) {
    return GeminiThinking.level;
  }
  return GeminiThinking.budget;
}

/// 2.5 按预算发,但默认就在想。
final _gemini25 = RegExp(r'gemini-2\.5', caseSensitive: false);

/// 只有 Gemini 4 Hydrogen 有 XHIGH。
bool _hasXHigh(String model) => model.toLowerCase().contains('hydrogen');

/// 被拒的报错像是冲着安全设置来的(老模型不认 `OFF`、中转不认这个字段)。
final _safetyError = RegExp(r'safety|threshold|harm', caseSensitive: false);

/// 请求因为 `safetySettings` 被 400 拒掉时换一份再发:带 `OFF` 的换成 `BLOCK_NONE`
/// (都是不拦,老模型只认后者);本来就没有 `OFF` 的整段去掉,按模型默认。
/// 不是这个原因返回 null。对话和出图共用。
Map<String, dynamic>? geminiSafetyRetry(
  Map<String, dynamic> body,
  int status,
  String error,
) {
  final list = body['safetySettings'];
  if (status != 400 || list is! List || !_safetyError.hasMatch(error)) {
    return null;
  }
  final hasOff = list.any((s) => s is Map && s['threshold'] == 'OFF');
  return {
    for (final e in body.entries)
      if (e.key != 'safetySettings') e.key: e.value,
    if (hasOff)
      'safetySettings': [
        for (final s in list)
          s is Map && s['threshold'] == 'OFF'
              ? {...s, 'threshold': 'BLOCK_NONE'}
              : s,
      ],
  };
}

/// Google Gemini(`/models/{model}:generateContent`,`x-goog-api-key`)。
class GeminiProvider extends HttpLlmProvider {
  GeminiProvider(super.endpoint);

  /// 开流要换方法名、还得带 `alt=sse`(不带回的是一个要收完才能解析的大 JSON 数组)。
  /// 只在认得出 `:generateContent` 时替换;中转改过路径的原样用,按非流式回落。
  @override
  Uri chatUri({required bool stream}) {
    if (!stream) return endpoint.chatUri;
    final u = Uri.tryParse(
      '${endpoint.effectiveBase}${endpoint.effectivePath.replaceFirst(':generateContent', ':streamGenerateContent')}',
    );
    if (u == null) return Uri();
    return u.replace(queryParameters: {...u.queryParameters, 'alt': 'sse'});
  }

  @override
  Map<String, String> get authHeaders => {'x-goog-api-key': apiKey};

  @override
  Map<String, dynamic> requestBody(LlmRequest r, {required bool stream}) => {
    'systemInstruction': {
      'parts': [
        {'text': r.system},
      ],
    },
    'contents': [
      for (final m in r.messages)
        {
          // 只认 user / model 两种
          'role': m.role == 'assistant' ? 'model' : 'user',
          'parts': [
            for (final i in m.images)
              {
                'inlineData': {'mimeType': i.mime, 'data': i.data},
              },
            if (m.images.isEmpty || m.content.isNotEmpty) {'text': m.content},
          ],
        },
    ],
    'safetySettings': endpoint.geminiSafetySettings,
    ...thinkFields(r.think),
  };

  @override
  Map<String, dynamic>? retryBody(
    Map<String, dynamic> body,
    int status,
    String error,
  ) => geminiSafetyRetry(body, status, error);

  /// 3 及以后给档位,并且始终带 `includeThoughts` 让流里有思考摘要可显示;没有「关」,
  /// 落到 LOW;XHIGH 只有 Hydrogen 有。2.x 给预算,「关」是预算 0。
  @override
  Map<String, dynamic> thinkFields(ThinkLevel level) {
    if (geminiThinkingOf(endpoint.model) == GeminiThinking.level) {
      return {
        'generationConfig': {
          'thinkingConfig': {
            'includeThoughts': true,
            if (level != ThinkLevel.auto)
              'thinkingLevel': switch (level) {
                ThinkLevel.medium => 'MEDIUM',
                ThinkLevel.high => 'HIGH',
                ThinkLevel.ultra => _hasXHigh(endpoint.model) ? 'XHIGH' : 'HIGH',
                _ => 'LOW',
              },
          },
        },
      };
    }
    if (level == ThinkLevel.auto) {
      // 2.5 默认在想,不带 includeThoughts 时照想不误,只是一个字都不回
      return _gemini25.hasMatch(endpoint.model)
          ? const {
              'generationConfig': {
                'thinkingConfig': {'includeThoughts': true},
              },
            }
          : const {};
    }
    return {
      'generationConfig': {
        'thinkingConfig': {
          'thinkingBudget': switch (level) {
            ThinkLevel.off => 0,
            ThinkLevel.low => 1024,
            ThinkLevel.high => 16384,
            ThinkLevel.ultra => 24576,
            _ => 8192,
          },
          if (level != ThinkLevel.off) 'includeThoughts': true,
        },
      },
    };
  }

  @override
  String? thinkNote(ThinkLevel level) {
    if (geminiThinkingOf(endpoint.model) != GeminiThinking.level) return null;
    return switch (level) {
      ThinkLevel.off => l10nNow.thinkNoOffModel,
      ThinkLevel.ultra when !_hasXHigh(endpoint.model) =>
        l10nNow.thinkNoUltraModel,
      _ => null,
    };
  }

  @override
  Map<String, dynamic> pingRequestBody(LlmRequest request) {
    final body = requestBody(request, stream: false);
    body.remove('generationConfig');
    return body;
  }

  @override
  AgentFailure? checkStreamIssue(Object? frame) => _checkIssue(frame);

  @override
  AgentFailure? checkResponseIssue(Object? body) => _checkIssue(body);

  static AgentFailure? _checkIssue(Object? body) {
    if (body is! Map) return null;
    final pf = body['promptFeedback'];
    if (pf is Map) {
      final block = pf['blockReason']?.toString().trim() ?? '';
      if (block.isNotEmpty && block != 'BLOCK_REASON_UNSPECIFIED') {
        final msg = pf['blockReasonMessage']?.toString().trim() ?? '';
        return AgentFailure(
          msg.isNotEmpty ? 'promptFeedback: $block ($msg)' : 'promptFeedback: $block',
        );
      }
    }
    final cands = body['candidates'];
    if (cands is List && cands.isNotEmpty) {
      final first = cands.first;
      if (first is Map) {
        final reason = first['finishReason']?.toString().trim() ?? '';
        if (_blockedFinishReasons.contains(reason)) {
          final msg = first['finishMessage']?.toString().trim() ?? '';
          return AgentFailure(
            msg.isNotEmpty ? 'finishReason: $reason ($msg)' : 'finishReason: $reason',
          );
        }
      }
    }
    return null;
  }

  /// `parts[]` 里 `thought` 为真的那几段算思考。
  @override
  LlmText parseDelta(Object? frame) {
    const none = (text: '', reasoning: '');
    final parts = _parts(frame);
    if (parts == null) return none;
    final text = StringBuffer();
    final think = StringBuffer();
    for (final p in parts) {
      if (p is! Map || p['text'] is! String) continue;
      (p['thought'] == true ? think : text).write(p['text']);
    }
    return (text: text.toString(), reasoning: think.toString());
  }

  /// `candidates[0].content.parts[].text` 拼起来,思考摘要不算。
  @override
  String parseResponse(Object? body) {
    final parts = _parts(body);
    if (parts == null) return '';
    return [
      for (final p in parts)
        if (p is Map && p['text'] != null && p['thought'] != true)
          p['text'].toString(),
    ].join();
  }

  /// 非流式整包和流式一帧同一个形状:`thought` 为真的那几段。
  @override
  String parseResponseReasoning(Object? body) => parseDelta(body).reasoning;

  List<dynamic>? _parts(Object? body) {
    if (body is! Map) return null;
    final cands = body['candidates'];
    if (cands is! List || cands.isEmpty) return null;
    final first = cands.first;
    if (first is! Map) return null;
    final content = first['content'];
    final parts = content is Map ? content['parts'] : null;
    return parts is List ? parts : null;
  }

  /// `{"models":[{"name":"models/gemini-3.7-flash"}]}`
  @override
  List<String> parseModels(Object? body) =>
      body is Map ? modelIdsOf(body['models']) : const [];
}
