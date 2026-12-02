/// Google Vertex AI(2026 起改名 Gemini Enterprise Agent Platform,接口地址没变)的接入:
/// 鉴权方式、凭据 JSON、各模型走哪条路、请求地址。
///
/// 一个 Vertex 接口下 Gemini、Claude、开放模型可以混着存,按模型名分路([vertexRouteOf]):
///   · Gemini:`publishers/google/models/{m}:generateContent`,Gemini 报文;
///   · Claude:`publishers/anthropic/models/{m}:rawPredict`,Claude 报文(模型写在地址里、
///     请求体带 `anthropic_version`);
///   · 别的开放模型(`厂商/模型`,如 `deepseek-ai/deepseek-v3.2-maas`):OpenAI 兼容口
///     `endpoints/openapi/chat/completions`。
///
/// 两种鉴权([VertexAuth]):
///   · API Key:不填项目走快速模式(express,不带项目和区域的全局地址),填了项目走项目地址。
///     官方只让 API Key 调 `generateContent` —— 也就是只能用 Gemini;
///   · 服务账号 JSON:本机签 JWT 换 OAuth 令牌(见 `llm/vertex_auth.dart`),三条路都能走。
///     也认 `gcloud auth application-default login` 生成的用户凭据(refresh token)。
library;

import 'dart:convert';

/// Vertex 的鉴权方式。
enum VertexAuth {
  /// API Key(`x-goog-api-key`)。只能调 Gemini。
  apiKey,

  /// 服务账号 / gcloud 用户凭据 JSON → OAuth 令牌(`Authorization: Bearer`)。
  serviceAccount,
}

/// 一个模型在 Vertex 上走哪条路。
enum VertexRoute {
  /// Google 自家模型(Gemini),Gemini 报文。
  google,

  /// Claude,Claude 报文。
  anthropic,

  /// 其他开放模型(`厂商/模型`),OpenAI 兼容报文。
  openapi,
}

/// 按模型名分路。写成 `google/…`、`anthropic/…` 的(OpenAI 兼容口的叫法)也认得,
/// 走各自的原生接口;别的带斜杠的都是开放模型。
VertexRoute vertexRouteOf(String model) {
  final m = model.trim().toLowerCase();
  if (m.startsWith('google/')) return VertexRoute.google;
  if (m.startsWith('anthropic/')) return VertexRoute.anthropic;
  if (m.contains('/')) return VertexRoute.openapi;
  if (m.startsWith('claude')) return VertexRoute.anthropic;
  return VertexRoute.google;
}

/// 原生接口地址里的模型名:去掉 `google/`、`anthropic/` 前缀。开放模型原样(写在请求体里)。
String vertexModelId(String model) {
  final m = model.trim();
  final lower = m.toLowerCase();
  for (final p in const ['google/', 'anthropic/']) {
    if (lower.startsWith(p)) return m.substring(p.length);
  }
  return m;
}

/// 区域留空按全局算。
const kVertexDefaultLocation = 'global';

/// 区域选单里列的几个。全局最稳(新模型多半先上全局);`us` / `eu` 是多区域。
const kVertexLocations = [
  'global',
  'us',
  'eu',
  'us-central1',
  'us-east5',
  'europe-west1',
  'europe-west4',
  'asia-northeast1',
  'asia-southeast1',
  'asia-east1',
];

/// 区域 → 主机:全局 `aiplatform.googleapis.com`,多区域 `aiplatform.us.rep.googleapis.com`,
/// 单区域 `us-central1-aiplatform.googleapis.com`。
String vertexHost(String location) {
  final l = location.trim().toLowerCase();
  if (l.isEmpty || l == kVertexDefaultLocation) {
    return 'aiplatform.googleapis.com';
  }
  if (l == 'us' || l == 'eu') return 'aiplatform.$l.rep.googleapis.com';
  return '$l-aiplatform.googleapis.com';
}

/// 对话地址。[project] 为空 = 快速模式(只有 Gemini 有,不带项目和区域)。
///
/// Gemini 走 `v1beta1`(官方 SDK 也是,思考档位、出图尺寸这些新字段先到这里);
/// Claude 和 OpenAI 兼容口照官方文档走 `v1`。
Uri vertexChatUri({
  required String model,
  required String project,
  required String location,
  required bool stream,
}) {
  final loc = location.trim().isEmpty
      ? kVertexDefaultLocation
      : location.trim().toLowerCase();
  final p = project.trim();
  final host = vertexHost(loc);
  final id = vertexModelId(model);
  final parent = 'projects/$p/locations/$loc';
  switch (vertexRouteOf(model)) {
    case VertexRoute.google:
      final method = stream ? 'streamGenerateContent' : 'generateContent';
      final path = p.isEmpty
          ? 'https://aiplatform.googleapis.com/v1beta1/publishers/google/models/$id:$method'
          : 'https://$host/v1beta1/$parent/publishers/google/models/$id:$method';
      return Uri.parse(stream ? '$path?alt=sse' : path);
    case VertexRoute.anthropic:
      final method = stream ? 'streamRawPredict' : 'rawPredict';
      return Uri.parse(
        'https://$host/v1/$parent/publishers/anthropic/models/$id:$method',
      );
    case VertexRoute.openapi:
      return Uri.parse(
        'https://$host/v1/$parent/endpoints/openapi/chat/completions',
      );
  }
}

/// 凭据 JSON 的两种:服务账号密钥、gcloud 登录生成的用户凭据。
enum VertexCredentialKind { serviceAccount, authorizedUser }

/// 用户导入的凭据 JSON,解析出换令牌要的几项。认不出返回 null。
class VertexCredential {
  const VertexCredential._({
    required this.kind,
    required this.raw,
    this.clientEmail = '',
    this.privateKey = '',
    this.privateKeyId = '',
    this.projectId = '',
    this.tokenUri = _defaultTokenUri,
    this.clientId = '',
    this.clientSecret = '',
    this.refreshToken = '',
  });

  static const _defaultTokenUri = 'https://oauth2.googleapis.com/token';

  final VertexCredentialKind kind;

  /// 原文。存档存它,令牌缓存也按它分。
  final String raw;

  /// 服务账号的邮箱(`xxx@项目.iam.gserviceaccount.com`)。
  final String clientEmail;

  /// PEM 私钥。
  final String privateKey;
  final String privateKeyId;

  /// 服务账号所在的项目;用户凭据可能带 `quota_project_id`。
  final String projectId;

  /// 换令牌的地址。只认 Google 自己的,防止导入的 JSON 把签好的断言发到别处。
  final String tokenUri;

  // 用户凭据(authorized_user)那三项
  final String clientId;
  final String clientSecret;
  final String refreshToken;

  /// 界面上认这份凭据用的那一行:服务账号写邮箱,用户凭据写 client id 的开头。
  String get label => switch (kind) {
    VertexCredentialKind.serviceAccount => clientEmail,
    VertexCredentialKind.authorizedUser =>
      'gcloud · ${clientId.split('.').first}',
  };

  static String? _lastRaw;
  static VertexCredential? _last;

  /// 解析。界面每次重建都要问「凭据齐不齐」,同一份原文只解析一次。
  static VertexCredential? tryParse(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    if (text == _lastRaw) return _last;
    final parsed = _parse(text);
    _lastRaw = text;
    _last = parsed;
    return parsed;
  }

  static VertexCredential? _parse(String text) {
    final Map j;
    try {
      final d = jsonDecode(text);
      if (d is! Map) return null;
      j = d;
    } catch (_) {
      return null;
    }
    String s(String k) => j[k] is String ? (j[k] as String).trim() : '';
    final type = s('type');
    if ((type.isEmpty || type == 'service_account') &&
        s('client_email').isNotEmpty &&
        s('private_key').contains('PRIVATE KEY')) {
      final uri = s('token_uri');
      return VertexCredential._(
        kind: VertexCredentialKind.serviceAccount,
        raw: text,
        clientEmail: s('client_email'),
        // 有的复制方式会把换行变成字面的 \n
        privateKey: s('private_key').replaceAll(r'\n', '\n'),
        privateKeyId: s('private_key_id'),
        projectId: s('project_id'),
        tokenUri: _googleTokenUri(uri) ? uri : _defaultTokenUri,
      );
    }
    if (type == 'authorized_user' &&
        s('client_id').isNotEmpty &&
        s('client_secret').isNotEmpty &&
        s('refresh_token').isNotEmpty) {
      return VertexCredential._(
        kind: VertexCredentialKind.authorizedUser,
        raw: text,
        clientId: s('client_id'),
        clientSecret: s('client_secret'),
        refreshToken: s('refresh_token'),
        projectId: s('quota_project_id'),
      );
    }
    return null;
  }

  static bool _googleTokenUri(String uri) {
    final u = Uri.tryParse(uri);
    return u != null &&
        u.scheme == 'https' &&
        (u.host == 'oauth2.googleapis.com' ||
            u.host == 'accounts.google.com' ||
            u.host == 'www.googleapis.com');
  }
}
