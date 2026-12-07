/// 用户自填接口各家格式共用的传输:发请求、收流、非流式回落、拉模型列表、连通测试。
/// 各家只管地址、鉴权头、请求体和响应字段(见 openai / gemini / anthropic 三个实现;
/// Vertex 在这三个上面换地址和鉴权,见 vertex_provider)。
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../../l10n/l10n.dart';
import '../assistant_settings.dart' show ThinkLevel;
import '../custom_endpoint.dart';
import '../domain/agent_event.dart' show AgentFailure;
import '../domain/usage.dart';
import 'anthropic_provider.dart';
import 'gemini_provider.dart';
import 'llm_provider.dart';
import 'openai_provider.dart';
import 'responses_provider.dart';
import 'vertex_provider.dart';

/// 这个接口按它的格式该用哪家实现。
HttpLlmProvider llmProviderFor(CustomEndpoint e) => switch (e.format) {
  AgentApiFormat.openai when e.responses => ResponsesProvider(e),
  AgentApiFormat.openai => OpenAiProvider(e),
  AgentApiFormat.google => GeminiProvider(e),
  AgentApiFormat.anthropic => AnthropicProvider(e),
  AgentApiFormat.vertex => vertexProviderFor(e),
};

/// 两帧之间至少隔这么久。快的模型一秒吐几十个 token,每个都推一帧等于每秒几十次整块重建。
const _frameMs = 60;

const _utf8 = Utf8Decoder(allowMalformed: true);

/// 这些状态码属于客户端请求错误或鉴权失败,外层重试没有意义。
const _nonRetryableStatuses = {400, 401, 402, 403, 404, 422};

bool _validHttpUri(Uri u) =>
    (u.scheme == 'http' || u.scheme == 'https') && u.host.isNotEmpty;

/// 识别通用 `{"error": ...}` 或 `{"type": "error", ...}` 报错对象;无错误返回 null。
String? extractJsonError(Object? body) {
  if (body is! Map) return null;
  final err = body['error'];
  if (err == null) {
    if (body['type'] == 'error') {
      final msg = body['message']?.toString().trim() ?? '';
      return msg.isNotEmpty ? msg : jsonEncode(body);
    }
    return null;
  }
  if (err is String && err.trim().isNotEmpty) return err.trim();
  if (err is Map) {
    final msg = (err['message'] ?? err['detail'] ?? err['error'])
        ?.toString()
        .trim();
    if (msg != null && msg.isNotEmpty) return msg;
    return jsonEncode(err);
  }
  return '$err';
}

abstract class HttpLlmProvider implements LlmProvider {
  HttpLlmProvider(this.endpoint);

  final CustomEndpoint endpoint;

  String get apiKey => endpoint.apiKey.trim();

  @override
  LlmCapabilities get capabilities =>
      const LlmCapabilities(streaming: true, thinking: true);

  /// 对话地址。
  Uri chatUri({required bool stream}) => endpoint.chatUri;

  /// 这家必带的头(鉴权、版本)。对话和拉模型列表都带。
  Map<String, String> get authHeaders;

  /// 发请求前拿鉴权头。多数接口就是 [authHeaders];要先换令牌的(Vertex 服务账号)
  /// 在这里换。失败抛 `AgentFailure`。
  Future<Map<String, String>> authHeadersFor(http.Client client) async =>
      authHeaders;

  /// 请求体。带图的那条消息图在前、字在后,只发图时不塞空的文字段。
  Map<String, dynamic> requestBody(LlmRequest request, {required bool stream});

  /// 思考等级 → 请求体里的字段。[ThinkLevel.auto] 不发档位。
  Map<String, dynamic> thinkFields(ThinkLevel level);

  /// 流式响应的一帧 → 这一帧新增的字。认不出的帧当没字,不抛。
  LlmText parseDelta(Object? frame);

  /// 非流式响应 → 正文。思考摘要不算正文。形状不对返回空串。
  String parseResponse(Object? body);

  /// 非流式响应 → 原生思考。关掉逐字显示时也有思考可看;没有返回空串。
  String parseResponseReasoning(Object? body) => '';

  /// 请求被拒后能不能换一份请求体再发一次;能就返回那份,不能返回 null(照常报错)。
  /// 只重发一次。
  Map<String, dynamic>? retryBody(
    Map<String, dynamic> body,
    int status,
    String error,
  ) => null;

  /// 非流式 ping 的请求体;默认同非流式 [requestBody]。
  Map<String, dynamic> pingRequestBody(LlmRequest request) =>
      requestBody(request, stream: false);

  /// 流式响应一帧里的拒绝文本增量;默认空串。
  String parseRefusalDelta(Object? frame) => '';

  /// 流式响应一帧里的审核拦截或截断异常;正常返回 null。
  AgentFailure? checkStreamIssue(Object? frame) => null;

  /// 非流式响应里的审核拦截、拒绝或截断异常;正常返回 null。
  AgentFailure? checkResponseIssue(Object? body) => null;

  /// 模型列表地址。
  Uri get modelsUri =>
      Uri.tryParse('${endpoint.effectiveBase}/models') ?? Uri();

  /// 模型列表响应 → 模型 id,去重、排序。形状不对返回空表。
  List<String> parseModels(Object? body);

  /// [parseModels] 共用的取法:每项取 `id`(没有取 `name`),去掉 `models/` 前缀。
  List<String> modelIdsOf(Object? list) {
    if (list is! List) return const [];
    final out = <String>[];
    for (final m in list) {
      if (m is! Map) continue;
      final id = (m['id'] ?? m['name'])?.toString().trim() ?? '';
      if (id.isEmpty) continue;
      final bare = id.startsWith('models/') ? id.substring(7) : id;
      if (bare.isNotEmpty && !out.contains(bare)) out.add(bare);
    }
    out.sort();
    return out;
  }

  @override
  Stream<LlmText> chat(
    LlmRequest request, {
    required http.Client client,
    bool stream = true,
    Duration? timeout,
    void Function(TokenUsage usage)? onUsage,
  }) => _chatWithBody(
    request,
    client: client,
    stream: stream,
    timeout: timeout,
    onUsage: onUsage,
  );

  /// [body] 给了就用它代替 [requestBody](ping 发最短的那份)。
  Stream<LlmText> _chatWithBody(
    LlmRequest request, {
    required http.Client client,
    required bool stream,
    Duration? timeout,
    Map<String, dynamic>? body,
    void Function(TokenUsage usage)? onUsage,
  }) async* {
    final uri = chatUri(stream: stream);
    if (!_validHttpUri(uri)) {
      throw AgentFailure(l10nNow.urlMustHttp, retryable: false);
    }
    final first = body ?? requestBody(request, stream: stream);
    final auth = await authHeadersFor(client);
    http.Request requestOf(Map<String, dynamic> body) =>
        http.Request('POST', uri)
          ..followRedirects = false
          ..headers.addAll(
            endpoint.withHeaders({
              'Content-Type': 'application/json',
              'Accept': stream ? 'text/event-stream' : 'application/json',
              ...auth,
            }),
          )
          ..bodyBytes = utf8.encode(jsonEncode(body));

    final noReply = AgentFailure(
      l10nNow.modelNoReplyIn('${timeout?.inSeconds}'),
    );
    Future<T> limited<T>(Future<T> f) async {
      if (timeout == null) return f;
      try {
        return await f.timeout(timeout);
      } on TimeoutException {
        throw noReply;
      }
    }

    Future<String> readAll(http.StreamedResponse r) async {
      try {
        return _utf8.convert(await limited(r.stream.toBytes()));
      } on AgentFailure {
        rethrow;
      } catch (e) {
        throw AgentFailure('$e');
      }
    }

    Future<http.StreamedResponse> send(Map<String, dynamic> body) async {
      try {
        return await limited(client.send(requestOf(body)));
      } on AgentFailure {
        rethrow;
      } catch (e) {
        throw AgentFailure('$e');
      }
    }

    var resp = await send(first);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      final err = await readAll(resp);
      final again = retryBody(first, resp.statusCode, err);
      if (again == null) {
        throw AgentFailure.http(
          resp.statusCode,
          err,
          retryable: !_nonRetryableStatuses.contains(resp.statusCode),
        );
      }
      resp = await send(again);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw AgentFailure.http(
          resp.statusCode,
          await readAll(resp),
          retryable: !_nonRetryableStatuses.contains(resp.statusCode),
        );
      }
    }
    final Stream<String> lines;
    if (stream &&
        (resp.headers['content-type'] ?? '').toLowerCase().contains(
          'event-stream',
        )) {
      final all = resp.stream.transform(_utf8).transform(const LineSplitter());
      lines = timeout == null
          ? all
          : all.timeout(timeout, onTimeout: (sink) => sink.addError(noReply));
    } else {
      // 没开流,或者中转不认流式:收完整段按非流式解析
      final raw = await readAll(resp);
      final j = _tryJson(raw);
      if (extractJsonError(j) case final err?) {
        throw AgentFailure(err);
      }
      if (checkResponseIssue(j) case final issue?) {
        throw issue;
      }
      final text = parseResponse(j);
      if (text.isNotEmpty || !stream || !raw.contains('data:')) {
        if (TokenUsage.of(j) case final u?) onUsage?.call(u);
        yield (text: text, reasoning: parseResponseReasoning(j));
        return;
      }
      // 类型写着 json、身子却是一串 SSE 帧:按帧收,只是整段一起到
      lines = Stream.fromIterable(const LineSplitter().convert(raw));
    }

    final text = StringBuffer();
    final reasoning = StringBuffer();
    TokenUsage? usage;
    final refusal = StringBuffer();
    final dataBuf = StringBuffer();
    AgentFailure? streamIssue;
    var lastFrame = 0;

    bool processPayload(String data) {
      if (data.isEmpty || data == '[DONE]') return false;
      final frame = _tryJson(data);
      // Claude / Responses 的报错是流中间的一帧,不是 HTTP 状态码
      if (frame is Map &&
          (frame['type'] == 'error' || frame['type'] == 'response.failed')) {
        throw AgentFailure(data);
      }
      // 用量多半单独一帧(OpenAI 兼容最后那帧 choices 是空的),不带字也得看
      // 每收到一份就报一次:流半路断了,开头那帧报的输入也不丢
      if (TokenUsage.of(frame) case final u?) {
        final merged = usage?.merge(u) ?? u;
        usage = merged;
        onUsage?.call(merged);
      }
      if (extractJsonError(frame) case final err?) {
        throw AgentFailure(err);
      }
      final ref = parseRefusalDelta(frame);
      if (ref.isNotEmpty) refusal.write(ref);
      streamIssue ??= checkStreamIssue(frame);
      final d = parseDelta(frame);
      if (d.text.isEmpty && d.reasoning.isEmpty) return false;
      text.write(d.text);
      reasoning.write(d.reasoning);
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - lastFrame < _frameMs) return false;
      lastFrame = now;
      return true;
    }

    bool flushData() {
      if (dataBuf.isEmpty) return false;
      final raw = dataBuf.toString();
      dataBuf.clear();
      return processPayload(raw);
    }

    try {
      await for (final line in lines) {
        if (line.isEmpty) {
          if (flushData()) {
            yield (text: text.toString(), reasoning: reasoning.toString());
          }
          continue;
        }
        // `event:` 行与 `:` 心跳不看:三家的 data 自带类型
        if (!line.startsWith('data:')) continue;
        final part = line.substring(5).trim();
        if (part == '[DONE]') {
          if (flushData()) {
            yield (text: text.toString(), reasoning: reasoning.toString());
          }
          break;
        }
        if (part.isEmpty) continue;
        if (dataBuf.isNotEmpty) {
          final current = dataBuf.toString();
          if (current.startsWith('{') && _tryJson(current) != null) {
            if (flushData()) {
              yield (text: text.toString(), reasoning: reasoning.toString());
            }
          } else {
            dataBuf.write('\n');
          }
        }
        dataBuf.write(part);
        final candidate = dataBuf.toString();
        if (candidate.startsWith('{') && _tryJson(candidate) != null) {
          if (flushData()) {
            yield (text: text.toString(), reasoning: reasoning.toString());
          }
        }
      }
    } on AgentFailure {
      rethrow;
    } catch (e) {
      throw AgentFailure('$e');
    }
    flushData();
    final refused = refusal.toString().trim();
    if (refused.isNotEmpty) throw AgentFailure(refused);
    if (streamIssue != null) throw streamIssue!;
    // 收尾补一帧:最后几个字多半还卡在上面那道攒帧里
    yield (text: text.toString(), reasoning: reasoning.toString());
  }

  /// 拉模型列表。失败抛 [AgentFailure],内容是原始错误。
  Future<List<String>> listModels({http.Client? client}) async {
    final uri = modelsUri;
    if (!_validHttpUri(uri)) {
      throw AgentFailure(l10nNow.urlMustHttp, retryable: false);
    }
    final own = client == null;
    final c = client ?? http.Client();
    try {
      final req = http.Request('GET', uri)
        ..followRedirects = false
        ..headers['Accept'] = 'application/json';
      final http.StreamedResponse resp;
      final List<int> bytes;
      try {
        resp = await c
            .send(
              req
                ..headers.addAll(endpoint.withHeaders(await authHeadersFor(c))),
            )
            .timeout(const Duration(seconds: 20));
        bytes = await resp.stream.toBytes().timeout(
          const Duration(seconds: 20),
        );
      } on AgentFailure {
        rethrow;
      } catch (e) {
        throw AgentFailure('$e');
      }
      final body = _utf8.convert(bytes);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw AgentFailure.http(
          resp.statusCode,
          body,
          retryable: !_nonRetryableStatuses.contains(resp.statusCode),
        );
      }
      final decoded = _tryJson(body);
      if (extractJsonError(decoded) case final err?) {
        throw AgentFailure(err);
      }
      final out = parseModels(decoded);
      if (out.isEmpty) throw AgentFailure(l10nNow.epNoModels);
      return out;
    } finally {
      if (own) c.close();
    }
  }

  /// 发一条最短的对话,确认地址、Key、模型、格式对得上。成功返回用时;
  /// 失败抛 [AgentFailure]。等两分钟为止。
  Future<Duration> ping({http.Client? client}) async {
    final own = client == null;
    final c = client ?? http.Client();
    final sw = Stopwatch()..start();
    try {
      const req = LlmRequest(
        system: 'Reply with the single word OK.',
        messages: [(role: 'user', content: 'ping', images: [])],
      );
      final reply = await _chatWithBody(
        req,
        client: c,
        stream: false,
        timeout: const Duration(seconds: 120),
        body: pingRequestBody(req),
      ).last;
      if (reply.text.trim().isEmpty) {
        throw AgentFailure(l10nNow.replyUnreadable);
      }
      return sw.elapsed;
    } finally {
      if (own) c.close();
    }
  }
}

Object? _tryJson(String s) {
  try {
    return jsonDecode(s);
  } catch (_) {
    return null;
  }
}
