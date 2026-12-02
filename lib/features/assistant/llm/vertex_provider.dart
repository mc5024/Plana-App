/// Vertex AI:在 Gemini / Claude / OpenAI 三家的实现上换地址和鉴权,报文照旧。
/// 哪个模型走哪家见 `vertex.dart` 的 [vertexRouteOf]。
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../../l10n/l10n.dart';
import '../custom_endpoint.dart';
import '../domain/agent_event.dart' show AgentFailure;
import '../vertex.dart';
import 'anthropic_provider.dart';
import 'gemini_provider.dart';
import 'http_provider.dart';
import 'llm_provider.dart';
import 'openai_provider.dart';
import 'vertex_auth.dart';

/// 按模型挑实现。
HttpLlmProvider vertexProviderFor(CustomEndpoint e) =>
    switch (vertexRouteOf(e.model)) {
      VertexRoute.google => VertexGeminiProvider(e),
      VertexRoute.anthropic => VertexClaudeProvider(e),
      VertexRoute.openapi => VertexOpenAiProvider(e),
    };

/// 三家共用的那层:地址按项目和区域拼,鉴权是 API Key 或服务账号令牌,模型列表另取。
mixin VertexAccess on HttpLlmProvider {
  VertexRoute get route;

  @override
  Uri chatUri({required bool stream}) => vertexChatUri(
    model: endpoint.model,
    project: endpoint.vertexProject,
    location: endpoint.vertexLocation,
    stream: stream,
  );

  @override
  Map<String, String> get authHeaders =>
      endpoint.usesServiceAccount ? const {} : {'x-goog-api-key': apiKey};

  /// 填得不够的在这里就拦下,给一句说得清的话 —— 不然发出去回的是一整段 403 英文。
  @override
  Future<Map<String, String>> authHeadersFor(http.Client client) async {
    final sa = endpoint.usesServiceAccount;
    // 官方只让 API Key 调 generateContent:Claude 和开放模型只能用服务账号
    if (route != VertexRoute.google && !sa) {
      throw AgentFailure(l10nNow.vertexKeyOnlyGemini, retryable: false);
    }
    if (!sa) return authHeaders;
    final cred = endpoint.vertexCredential;
    if (cred == null) {
      throw AgentFailure(l10nNow.vertexNoCredential, retryable: false);
    }
    if (endpoint.vertexProject.isEmpty) {
      throw AgentFailure(l10nNow.vertexNoProject, retryable: false);
    }
    return {
      'Authorization': 'Bearer ${await vertexAccessToken(cred, client)}',
      // gcloud 用户凭据不自带项目:配额算到哪个项目要明说(Google 自家的库也按
      // quota_project_id 带这个头),不然不含项目的请求(拉模型列表)会被拒。
      // 服务账号的配额就算在它自己的项目上,不用带
      if (cred.kind == VertexCredentialKind.authorizedUser)
        'x-goog-user-project': cred.projectId.isNotEmpty
            ? cred.projectId
            : endpoint.vertexProject,
    };
  }

  @override
  Future<List<String>> listModels({http.Client? client}) =>
      listVertexModels(endpoint, client: client);
}

/// Gemini on Vertex:报文、思考、安全设置全和 Gemini 格式一样。
class VertexGeminiProvider extends GeminiProvider with VertexAccess {
  VertexGeminiProvider(super.endpoint);

  @override
  VertexRoute get route => VertexRoute.google;
}

/// Claude on Vertex:模型写在地址里、请求体不带 `model`,版本写进请求体
/// (`anthropic_version`)而不是请求头;流式换成 `:streamRawPredict`,请求体照样带 `stream`。
/// 缓存标记、思考都和 Claude 格式一样。
class VertexClaudeProvider extends AnthropicProvider with VertexAccess {
  VertexClaudeProvider(super.endpoint);

  @override
  VertexRoute get route => VertexRoute.anthropic;

  @override
  Map<String, dynamic> requestBody(LlmRequest r, {required bool stream}) {
    final body = super.requestBody(r, stream: stream)..remove('model');
    return {'anthropic_version': 'vertex-2023-10-16', ...body};
  }
}

/// 开放模型(DeepSeek、Qwen、Llama、GLM、gpt-oss……)走 Vertex 的 OpenAI 兼容口,
/// 模型名写全(`厂商/模型`)。
class VertexOpenAiProvider extends OpenAiProvider with VertexAccess {
  VertexOpenAiProvider(super.endpoint);

  @override
  VertexRoute get route => VertexRoute.openapi;
}

/// 拉 Vertex 的模型列表:Model Garden 里 Google 的 Gemini(全局地址只列 Gemini)、
/// 用服务账号时再加上 Claude。去掉向量、语音、实时这些对话和出图都用不上的。
///
/// 官方只让 API Key 调 generateContent,拉列表多半被拒:那种拒绝换成一句「手填就行」。
Future<List<String>> listVertexModels(
  CustomEndpoint e, {
  http.Client? client,
}) async {
  final own = client == null;
  final c = client ?? http.Client();
  try {
    final headers = e.withHeaders(
      await VertexGeminiProvider(e).authHeadersFor(c),
    );
    final List<String> gemini;
    try {
      gemini = [
        for (final m in await _listPublisher(c, 'google', headers))
          if (m.startsWith('gemini') &&
              !RegExp(r'embedding|tts|live|audio').hasMatch(m))
            m,
      ];
    } on AgentFailure catch (err) {
      final s = err.status;
      if (!e.usesServiceAccount && s != null && s >= 400 && s < 500) {
        throw AgentFailure(l10nNow.vertexKeyNoList, status: s);
      }
      rethrow;
    }
    var claude = const <String>[];
    if (e.usesServiceAccount) {
      try {
        claude = [
          for (final m in await _listPublisher(c, 'anthropic', headers))
            if (m.startsWith('claude')) m,
        ];
      } catch (_) {
        // Claude 那份拿不到不碍事,Gemini 照给
      }
    }
    final out = [...gemini..sort(), ...claude..sort()];
    if (out.isEmpty) throw AgentFailure(l10nNow.epNoModels);
    return out;
  } finally {
    if (own) c.close();
  }
}

/// 一家的模型,翻页取完(最多 10 页)。名字取最后一段:
/// `publishers/google/models/gemini-2.5-flash` → `gemini-2.5-flash`。
Future<List<String>> _listPublisher(
  http.Client c,
  String publisher,
  Map<String, String> headers,
) async {
  final out = <String>[];
  String? page;
  for (var i = 0; i < 10; i++) {
    final uri = Uri.https(
      'aiplatform.googleapis.com',
      '/v1beta1/publishers/$publisher/models',
      {'pageSize': '100', 'pageToken': ?page},
    );
    final http.Response resp;
    try {
      resp = await c
          .get(uri, headers: headers)
          .timeout(const Duration(seconds: 20));
    } catch (e) {
      throw AgentFailure('$e');
    }
    final body = utf8.decode(resp.bodyBytes);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw AgentFailure.http(resp.statusCode, body);
    }
    Object? j;
    try {
      j = jsonDecode(body);
    } catch (_) {}
    if (j is! Map) break;
    for (final m
        in j['publisherModels'] is List
            ? j['publisherModels'] as List
            : const []) {
      final name = m is Map ? '${m['name'] ?? ''}' : '';
      final id = name.split('/').last.trim();
      if (id.isNotEmpty && !out.contains(id)) out.add(id);
    }
    final next = j['nextPageToken'];
    if (next is! String || next.isEmpty) break;
    page = next;
  }
  return out;
}
