/// 自定义 AI 接口:用户自己填的大模型地址,助手可以不走 Plana 后端直连它。
///
/// **存在加密存储里**,因为条目带 API Key —— 与 NAI 令牌同一条规矩
/// (见 `secure_storage.dart`:读写点一律走共享的那份配置,别自建)。
///
/// 选了它,整轮在本机跑(见 `runtime/direct_runtime.dart`),报文格式见 `llm/`。
library;

import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../core/auth/secure_storage.dart';
import 'vertex.dart';

export 'vertex.dart' show VertexAuth;

const _key = 'assistant_endpoints';

/// 接口的报文格式。各家的鉴权头、请求体、模型列表路径都不一样。
enum AgentApiFormat {
  /// OpenAI 兼容(`/chat/completions`,`Authorization: Bearer`)。
  /// 绝大多数第三方中转、本地推理都是这个。
  openai,

  /// Google Gemini(`/models/{model}:generateContent`,`x-goog-api-key`)。
  google,

  /// Anthropic(`/messages`,`x-api-key` + `anthropic-version`)。
  anthropic,

  /// Google Vertex AI。地址由项目和区域拼出来,不填地址;鉴权是 API Key 或服务账号;
  /// 报文按模型分:Gemini / Claude 走各自的原生格式,别的开放模型走 OpenAI 兼容口
  /// (见 `vertex.dart`)。
  vertex,
}

/// 分段选择器上那几个字。用大家叫得出口的名字(Gemini / Claude),
/// 不用公司名 —— 几段并排放不下「Google Gemini」这种长度。
String agentApiFormatLabel(AgentApiFormat f) => switch (f) {
  AgentApiFormat.openai => 'OpenAI',
  AgentApiFormat.google => 'Gemini',
  AgentApiFormat.anthropic => 'Claude',
  AgentApiFormat.vertex => 'Vertex',
};

/// 各家默认基址。用户留空时用它,省得为官方地址还要查一遍文档。
String agentApiDefaultBase(AgentApiFormat f) => switch (f) {
  AgentApiFormat.openai => 'https://api.openai.com/v1',
  AgentApiFormat.google => 'https://generativelanguage.googleapis.com/v1beta',
  AgentApiFormat.anthropic => 'https://api.anthropic.com/v1',
  AgentApiFormat.vertex => 'https://aiplatform.googleapis.com',
};

/// 各家的对话接口路径。中转服务改路径是常事,所以它可填。
///
/// Gemini 那条**把模型名写在路径里**,所以用 `{model}` 占位,发请求时替换。
String agentApiDefaultPath(AgentApiFormat f) => switch (f) {
  AgentApiFormat.openai => '/chat/completions',
  AgentApiFormat.google => '/models/{model}:generateContent',
  AgentApiFormat.anthropic => '/messages',
  // 按模型和项目拼,见 vertexChatUri
  AgentApiFormat.vertex => '',
};

/// 添加接口时可以直接选的服务:格式和地址都带好。不在表里的走「自定义」自己填。
class EndpointPreset {
  const EndpointPreset(this.label, this.format, this.base, this.keyUrl);

  final String label;
  final AgentApiFormat format;
  final String base;

  /// 创建 API Key 的页面。
  final String keyUrl;

  /// 这个格式的官方服务;选择页分在「官方」一组。
  bool get official => base == agentApiDefaultBase(format);
}

const kEndpointPresets = [
  EndpointPreset(
    'OpenAI',
    AgentApiFormat.openai,
    'https://api.openai.com/v1',
    'https://platform.openai.com/api-keys',
  ),
  EndpointPreset(
    'Gemini',
    AgentApiFormat.google,
    'https://generativelanguage.googleapis.com/v1beta',
    'https://aistudio.google.com/apikey',
  ),
  EndpointPreset(
    'Claude',
    AgentApiFormat.anthropic,
    'https://api.anthropic.com/v1',
    'https://console.anthropic.com/settings/keys',
  ),
  EndpointPreset(
    'Vertex AI',
    AgentApiFormat.vertex,
    'https://aiplatform.googleapis.com',
    'https://console.cloud.google.com/apis/credentials',
  ),
  EndpointPreset(
    'DeepSeek',
    AgentApiFormat.openai,
    'https://api.deepseek.com/v1',
    'https://platform.deepseek.com/api_keys',
  ),
  EndpointPreset(
    'OpenRouter',
    AgentApiFormat.openai,
    'https://openrouter.ai/api/v1',
    'https://openrouter.ai/keys',
  ),
];

/// Vertex 那一家。
final kVertexPreset = kEndpointPresets.firstWhere(
  (p) => p.format == AgentApiFormat.vertex,
);

/// 建服务账号密钥的页面(Vertex 选了服务账号时「获取」去这儿)。
const kVertexServiceAccountUrl =
    'https://console.cloud.google.com/iam-admin/serviceaccounts';

/// 按格式 + 地址认出是哪一家;认不出(中转、自建)返回 null。地址留空的按该格式的官方地址算。
/// Vertex 不填地址,恒为 Vertex。
EndpointPreset? endpointPresetOf(AgentApiFormat format, String baseUrl) {
  if (format == AgentApiFormat.vertex) return kVertexPreset;
  String norm(String u) =>
      u.trim().toLowerCase().replaceAll(RegExp(r'/+$'), '');
  final b = norm(baseUrl.isEmpty ? agentApiDefaultBase(format) : baseUrl);
  for (final p in kEndpointPresets) {
    if (p.format == format && norm(p.base) == b) return p;
  }
  return null;
}

/// 填进来的地址 → 基址:去掉末尾斜杠,连对话路径一起贴进来的把路径切掉
/// (`…/v1/chat/completions` → `…/v1`),不然发请求时路径会拼两遍。
String normalizeEndpointBase(String raw, AgentApiFormat format) {
  var b = raw.trim().replaceAll(RegExp(r'/+$'), '');
  final tail = switch (format) {
    AgentApiFormat.openai => RegExp(
      r'/chat/completions$',
      caseSensitive: false,
    ),
    AgentApiFormat.anthropic => RegExp(r'/messages$', caseSensitive: false),
    AgentApiFormat.google => RegExp(
      r'/models/[^/]+:(?:stream)?generateContent.*$',
      caseSensitive: false,
    ),
    AgentApiFormat.vertex => RegExp(r'/v1(?:beta1)?(?:/.*)?$'),
  };
  b = b.replaceFirst(tail, '');
  // OpenAI 那条还可能是 Responses 的地址
  if (format == AgentApiFormat.openai) {
    b = b.replaceFirst(RegExp(r'/responses$', caseSensitive: false), '');
  }
  return b.replaceAll(RegExp(r'/+$'), '');
}

/// Gemini 安全过滤的四个类别,和 AI Studio「Run safety settings」里那四项一致。
/// 「公民诚信」那项官方已经不建议用了,不给。
enum GeminiHarm {
  harassment('HARM_CATEGORY_HARASSMENT'),
  hate('HARM_CATEGORY_HATE_SPEECH'),
  sexual('HARM_CATEGORY_SEXUALLY_EXPLICIT'),
  dangerous('HARM_CATEGORY_DANGEROUS_CONTENT');

  const GeminiHarm(this.api);

  /// 请求体里的 `category`。
  final String api;
}

/// 拦截阈值,从松到严;滑杆按这个次序排。名字照 AI Studio 的「Off / Block few /
/// Block some / Block most」。`BLOCK_NONE` 不单给一档:和 OFF 效果一样,只在老模型
/// 不认 OFF 时自动换上(见 `geminiSafetyRetry`)。
enum GeminiBlock {
  off('OFF'),
  few('BLOCK_ONLY_HIGH'),
  some('BLOCK_MEDIUM_AND_ABOVE'),
  most('BLOCK_LOW_AND_ABOVE');

  const GeminiBlock(this.api);

  /// 请求体里的 `threshold`。
  final String api;
}

class CustomEndpoint {
  const CustomEndpoint({
    required this.id,
    required this.name,
    required this.format,
    required this.baseUrl,
    required this.apiKey,
    required this.model,
    this.models = const [],
    this.imageModels = const [],
    this.apiPath = '',
    this.headers = const {},
    this.responses = false,
    this.safety = const {},
    this.vertexAuth = VertexAuth.apiKey,
    this.project = '',
    this.location = '',
    this.credentials = '',
  });

  final String id;

  /// 界面上显示的名字。空的话按地址认出的服务名或主机名。
  final String name;

  final AgentApiFormat format;

  /// 末尾无斜杠。空 = 用 [agentApiDefaultBase]。
  final String baseUrl;

  final String apiKey;

  /// 这一次请求用的模型 id,如 `gpt-5.6-luna` / `gemini-3.7-flash` / `claude-sonnet-4-6`。
  /// 读存档时是 [models] 的第一个,选了别的用 [forModel] 换。
  final String model;

  /// 这个接口下存的全部模型。
  final List<String> models;

  /// 出图模型(「生成图片」用),和对话模型分开存。Claude 格式不出图,恒为空。
  final List<String> imageModels;

  /// 这个接口能不能出图:格式支持、凭据齐了、有出图模型。
  bool get canDraw =>
      format != AgentApiFormat.anthropic &&
      hasCredential &&
      imageModels.isNotEmpty;

  /// 鉴权要的东西填齐了:一般是 API Key;Vertex 选了服务账号的,是一份认得出的凭据 JSON
  /// 加上项目(没填项目就用 JSON 里的)。
  bool get hasCredential => usesServiceAccount
      ? vertexCredential != null && vertexProject.isNotEmpty
      : apiKey.trim().isNotEmpty;

  /// Vertex 的鉴权方式。别的格式恒为 [VertexAuth.apiKey]。
  final VertexAuth vertexAuth;

  /// Vertex 的项目 ID。API Key 留空 = 快速模式;服务账号留空 = 用凭据 JSON 里的。
  final String project;

  /// Vertex 的区域。空 = `global`。
  final String location;

  /// Vertex 的凭据 JSON 原文(服务账号密钥或 gcloud 用户凭据)。别的格式恒为空。
  final String credentials;

  /// 这是个用服务账号的 Vertex 接口。
  bool get usesServiceAccount =>
      format == AgentApiFormat.vertex &&
      vertexAuth == VertexAuth.serviceAccount;

  /// 解析好的凭据;没选服务账号、没导入或认不出为 null。
  VertexCredential? get vertexCredential =>
      usesServiceAccount ? VertexCredential.tryParse(credentials) : null;

  /// 实际用的项目:填了用填的,服务账号没填用 JSON 里的。
  String get vertexProject {
    final p = project.trim();
    if (p.isNotEmpty || !usesServiceAccount) return p;
    return vertexCredential?.projectId ?? '';
  }

  /// 实际用的区域。
  String get vertexLocation =>
      location.trim().isEmpty ? kVertexDefaultLocation : location.trim();

  /// 说 Gemini 报文的格式(Gemini、Vertex):带安全设置、出图能给分辨率和比例。
  /// Vertex 上 Claude 和开放模型不用安全设置,但设置按接口存、按接口显示。
  bool get speaksGemini =>
      format == AgentApiFormat.google || format == AgentApiFormat.vertex;

  /// [models] 为空时(只给了 [model] 的)按 [model] 一个算。
  List<String> get allModels =>
      models.isNotEmpty ? models : [if (model.isNotEmpty) model];

  /// 换成用 [m] 发请求。
  CustomEndpoint forModel(String m) => copyWith(model: m);

  /// 对话接口路径。空 = 用 [agentApiDefaultPath]。`{model}` 会被替换成模型名。
  final String apiPath;

  /// 自定义请求头,对话和拉模型列表都带。
  final Map<String, String> headers;

  /// OpenAI 格式走 Responses 报文(`/responses`)而不是 `/chat/completions`。
  /// 别的格式恒为 false。
  ///
  /// OpenAI 官方的推理模型(o 系、GPT-5)**只在这条接口上回思考摘要**。界面上挂在
  /// OpenAI 那段下面当一个开关,不单占一段:对用户来说它还是「OpenAI」。
  final bool responses;

  /// Gemini 格式的安全过滤,只存不是「关闭」的那几项;没存的按关闭发。
  /// 别的格式不用它。
  final Map<GeminiHarm, GeminiBlock> safety;

  /// [h] 这一类现在的阈值。
  GeminiBlock safetyOf(GeminiHarm h) => safety[h] ?? GeminiBlock.off;

  /// 四类都是「关闭」(默认)。
  bool get safetyDefault =>
      GeminiHarm.values.every((h) => safetyOf(h) == GeminiBlock.off);

  /// 请求体里的 `safetySettings`:四类都带上,全关也照发 —— 不发的话老模型和
  /// 有的中转会按它们自己的默认拦。
  List<Map<String, String>> get geminiSafetySettings => [
    for (final h in GeminiHarm.values)
      {'category': h.api, 'threshold': safetyOf(h).api},
  ];

  /// [builtIn] 叠上 [headers]。头名不分大小写,同名的以 [headers] 为准。
  Map<String, String> withHeaders(Map<String, String> builtIn) {
    if (headers.isEmpty) return builtIn;
    final own = {for (final k in headers.keys) k.toLowerCase()};
    return {
      for (final h in builtIn.entries)
        if (!own.contains(h.key.toLowerCase())) h.key: h.value,
      ...headers,
    };
  }

  String get displayName =>
      name.trim().isNotEmpty ? name.trim() : providerLabel;

  /// 地址认得出是哪家就写那家,认不出写主机名。
  String get providerLabel {
    if (endpointPresetOf(format, baseUrl) case final p?) return p.label;
    final host = Uri.tryParse(effectiveBase)?.host ?? '';
    return host.isNotEmpty ? host : effectiveBase;
  }

  String get effectiveBase {
    if (format == AgentApiFormat.vertex) {
      return 'https://${vertexHost(vertexLocation)}';
    }
    final b = baseUrl.trim();
    return (b.isEmpty ? agentApiDefaultBase(format) : b).replaceAll(
      RegExp(r'/+$'),
      '',
    );
  }

  /// 拼在 [effectiveBase] 后面的那一段。开头补斜杠,`{model}` 就地替换。
  String get effectivePath {
    final raw = apiPath.trim().isNotEmpty
        ? apiPath.trim()
        : (responses ? '/responses' : agentApiDefaultPath(format));
    final withSlash = raw.startsWith('/') ? raw : '/$raw';
    return withSlash.replaceAll('{model}', model.trim());
  }

  /// 尝试解析完整的对话接口地址(非流式);地址非法时返回 null。
  /// Vertex 按模型、项目、区域拼(见 [vertexChatUri])。
  Uri? get tryChatUri {
    if (format != AgentApiFormat.vertex) {
      return Uri.tryParse('$effectiveBase$effectivePath');
    }
    try {
      return vertexChatUri(
        model: model,
        // 快速模式只有 API Key 有
        project: vertexProject,
        location: vertexLocation,
        stream: false,
      );
    } on FormatException {
      return null;
    }
  }

  /// 完整的对话接口地址(非流式)。流式地址各家不同,见 `llm/` 下的实现。
  Uri get chatUri => tryChatUri ?? Uri();

  /// 填全了才能用。缺一样就发不出去,列表里置灰。
  bool get usable => hasCredential && model.trim().isNotEmpty;

  CustomEndpoint copyWith({
    String? name,
    AgentApiFormat? format,
    String? baseUrl,
    String? apiKey,
    String? model,
    List<String>? models,
    List<String>? imageModels,
    String? apiPath,
    Map<String, String>? headers,
    bool? responses,
    Map<GeminiHarm, GeminiBlock>? safety,
    VertexAuth? vertexAuth,
    String? project,
    String? location,
    String? credentials,
  }) => CustomEndpoint(
    id: id,
    name: name ?? this.name,
    format: format ?? this.format,
    baseUrl: baseUrl ?? this.baseUrl,
    apiKey: apiKey ?? this.apiKey,
    model: model ?? this.model,
    models: models ?? this.models,
    imageModels: imageModels ?? this.imageModels,
    apiPath: apiPath ?? this.apiPath,
    headers: headers ?? this.headers,
    responses: responses ?? this.responses,
    safety: safety ?? this.safety,
    vertexAuth: vertexAuth ?? this.vertexAuth,
    project: project ?? this.project,
    location: location ?? this.location,
    credentials: credentials ?? this.credentials,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'format': format.name,
    'baseUrl': baseUrl,
    'apiKey': apiKey,
    'model': allModels.firstOrNull ?? '',
    'models': allModels,
    if (imageModels.isNotEmpty) 'imageModels': imageModels,
    if (apiPath.isNotEmpty) 'apiPath': apiPath,
    if (headers.isNotEmpty) 'headers': headers,
    if (responses && format == AgentApiFormat.openai) 'responses': true,
    if (speaksGemini && !safetyDefault)
      'safety': {
        for (final h in GeminiHarm.values)
          if (safetyOf(h) != GeminiBlock.off) h.name: safetyOf(h).name,
      },
    if (format == AgentApiFormat.vertex) ...{
      'vertexAuth': vertexAuth.name,
      if (project.trim().isNotEmpty) 'project': project.trim(),
      if (location.trim().isNotEmpty) 'location': location.trim(),
      if (credentials.trim().isNotEmpty) 'credentials': credentials.trim(),
    },
  };

  static CustomEndpoint? fromJson(Object? e) {
    if (e is! Map) return null;
    final id = e['id']?.toString() ?? '';
    if (id.isEmpty) return null;
    final single = e['model']?.toString() ?? '';
    final models = switch (e['models']) {
      final List l => [
        for (final m in l)
          if ('$m'.trim().isNotEmpty) '$m'.trim(),
      ],
      _ => [if (single.isNotEmpty) single],
    };
    // iOS 版早先把 Responses 存成单独一种格式
    final legacyResponses = e['format'] == 'responses';
    final format =
        AgentApiFormat.values.asNameMap()[e['format']] ?? AgentApiFormat.openai;
    return CustomEndpoint(
      id: id,
      name: e['name']?.toString() ?? '',
      format: format,
      baseUrl: e['baseUrl']?.toString() ?? '',
      apiKey: e['apiKey']?.toString() ?? '',
      model: models.firstOrNull ?? '',
      models: models,
      imageModels: [
        if (e['imageModels'] case final List l)
          for (final m in l)
            if ('$m'.trim().isNotEmpty) '$m'.trim(),
      ],
      apiPath: e['apiPath']?.toString() ?? '',
      headers: switch (e['headers']) {
        final Map h => {
          for (final x in h.entries)
            if ('${x.key}'.isNotEmpty) '${x.key}': x.value?.toString() ?? '',
        },
        _ => const {},
      },
      responses:
          format == AgentApiFormat.openai &&
          (legacyResponses || e['responses'] == true),
      safety: switch (e['safety']) {
        final Map m
            when format == AgentApiFormat.google ||
                format == AgentApiFormat.vertex =>
          {
            for (final x in m.entries)
              if (GeminiHarm.values.asNameMap()[x.key] case final h?)
                if (GeminiBlock.values.asNameMap()[x.value] case final b?)
                  if (b != GeminiBlock.off) h: b,
          },
        _ => const {},
      },
      vertexAuth: format == AgentApiFormat.vertex
          ? VertexAuth.values.asNameMap()[e['vertexAuth']] ?? VertexAuth.apiKey
          : VertexAuth.apiKey,
      project: format == AgentApiFormat.vertex
          ? e['project']?.toString() ?? ''
          : '',
      location: format == AgentApiFormat.vertex
          ? e['location']?.toString() ?? ''
          : '',
      credentials: format == AgentApiFormat.vertex
          ? e['credentials']?.toString() ?? ''
          : '',
    );
  }
}

final _headerName = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");
final _headerValue = RegExp(r'^[\x20-\x7E\t]*$');

/// 「名称: 值」一行一条 → 请求头。空行跳过,同名(不分大小写)后写的为准。
/// [bad] 是第一条不合格的行号(从 1 起),全合格为 null。
({Map<String, String> headers, int? bad}) parseHeaderLines(String text) {
  final out = <String, String>{};
  final lines = text.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    if (line.isEmpty) continue;
    final at = line.indexOf(':');
    final name = at < 0 ? '' : line.substring(0, at).trim();
    final value = at < 0 ? '' : line.substring(at + 1).trim();
    if (!_headerName.hasMatch(name) || !_headerValue.hasMatch(value)) {
      return (headers: out, bad: i + 1);
    }
    out.removeWhere((k, _) => k.toLowerCase() == name.toLowerCase());
    out[name] = value;
  }
  return (headers: out, bad: null);
}

/// [parseHeaderLines] 的反向。
String formatHeaderLines(Map<String, String> headers) =>
    [for (final h in headers.entries) '${h.key}: ${h.value}'].join('\n');

final customEndpointsProvider =
    AsyncNotifierProvider<CustomEndpointsNotifier, List<CustomEndpoint>>(
      CustomEndpointsNotifier.new,
      retry: (_, _) => null,
    );

class CustomEndpointsNotifier extends AsyncNotifier<List<CustomEndpoint>> {
  // 必须用共享的 secureStorageProvider,不能自建一个:两者当前配置相同,
  // 但一旦给共享那个加上 AndroidOptions(resetOnError 等),自建的这份会是
  // **唯一没跟上的**,而且编译器和 lint 都不会提醒。
  FlutterSecureStorage get _storage => ref.read(secureStorageProvider);

  var _seq = 0;
  Future<void> _opChain = Future.value();

  String newId() => 'ep${DateTime.now().microsecondsSinceEpoch}_${_seq++}';

  @override
  Future<List<CustomEndpoint>> build() async {
    final raw = await _storage.read(key: _key);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final j = jsonDecode(raw);
      if (j is! List) return const [];
      return [for (final e in j) ?CustomEndpoint.fromJson(e)];
    } on FormatException {
      return const [];
    }
  }

  Future<void> _enqueue(
    List<CustomEndpoint> Function(List<CustomEndpoint> current) mutate,
  ) {
    final op = _opChain.catchError((Object _, StackTrace _) {}).then((_) async {
      if (state.isLoading || state.hasError) {
        await future;
      }
      final current = state.requireValue;
      final next = mutate(current);
      if (identical(next, current)) return;
      await _storage.write(
        key: _key,
        value: jsonEncode([for (final e in next) e.toJson()]),
      );
      state = AsyncData(next);
    });
    _opChain = op.catchError((Object _, StackTrace _) {});
    return op;
  }

  /// 新增或就地替换(按 id)。
  Future<void> put(CustomEndpoint e) => _enqueue((current) {
    final list = [...current];
    final i = list.indexWhere((x) => x.id == e.id);
    if (i < 0) {
      list.add(e);
    } else {
      list[i] = e;
    }
    return list;
  });

  Future<void> remove(String id) => _enqueue(
    (current) => [
      for (final e in current)
        if (e.id != id) e,
    ],
  );

  /// [to] 按 `onReorderItem` 语义,已经是移除 [from] 之后的位置。
  Future<void> reorder(int from, int to) => _enqueue((current) {
    if (from == to || from < 0 || from >= current.length) return current;
    if (to < 0 || to >= current.length) return current;
    final list = [...current];
    list.insert(to, list.removeAt(from));
    return list;
  });
}
