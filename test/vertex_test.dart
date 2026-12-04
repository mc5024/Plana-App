// Vertex AI 接口:分路和地址、凭据解析、服务账号签 JWT 换令牌、三条路的请求、
// 模型列表、出图,以及接口表单里的 Vertex 那几行。
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/features/assistant/custom_endpoint.dart';
import 'package:plana_app/features/assistant/domain/agent_event.dart';
import 'package:plana_app/features/assistant/domain/image_gen.dart';
import 'package:plana_app/features/assistant/domain/usage.dart';
import 'package:plana_app/features/assistant/endpoints_page.dart';
import 'package:plana_app/features/assistant/image_gen/image_gen_client.dart';
import 'package:plana_app/features/assistant/image_gen/image_models.dart';
import 'package:plana_app/features/assistant/llm/http_provider.dart';
import 'package:plana_app/features/assistant/llm/llm_provider.dart';
import 'package:plana_app/features/assistant/llm/vertex_auth.dart';
import 'package:plana_app/features/assistant/llm/vertex_provider.dart';
import 'package:plana_app/features/assistant/vertex.dart';

// ── 测试用的 1024 位 RSA 钥(openssl 现生成的,只在这里用)。按分量写,运行时拼成 PEM,
// 免得仓库里躺着一份像真的密钥文件。

BigInt _h(String hex) => BigInt.parse(hex, radix: 16);

final _n = _h(
  'b7e27d05a63793a0dd5445ed23b59df6cdf30e11d20aaad7a65573abf3a76dfb'
  '038385863cf92a737165ffc04e91ce73834af19f0010bd1dc5a85ce6a04cc346'
  '8b65d04c74be4e081a40ac701a14f60bd1b137887a3cd49027a0b0e20f36e7a2'
  'cb303a1f899e1016d7482f6b252e6e425cddac91a345e3b6efbe912da5c8f7bd',
);
final _e = BigInt.from(65537);
final _d = _h(
  '6becf9d613fdb09f0ce886762dac4dff6a574a9db8fadbd4e0626d16b256459d'
  'bb2d3974555b24c846f947c756160be70e5b313f522980e5f579e0b4d7c6d621'
  '14be20f29a74b7abf1832161da4feb7ff13f61ebc96bf384c569c5b2430a0e4e'
  'a5f51b6d4d972c183ac20214695c9acca6df85ce505d70d8ef084a75c35a0a21',
);
final _p = _h(
  'ed60911837a2d24f125a0350283f6c4b0e367898f1174d2248f333523e4a4a25'
  '9b94ed40befb4ad4cf0c1c28723e2cc6240e1619110b8ce624aae667819b7e29',
);
final _q = _h(
  'c64f96fbe27def8ff2232a648b3e1d9c3bd8ce356db02b07063d8d7464161daf'
  'f39c1dc7d48e4cf579dfc25e359fb454422766b9e9acc1e29c4ecdbf6d61b775',
);
final _dp = _h(
  'b2282eddd12be7d226c0de09b41b5dc8bb2310c220f84f10f3556c68468df536'
  '629d94af6a672a13ac4db77877bdc856f1ca8cb54580b8c0263709f417673f79',
);
final _dq = _h(
  'a02c0691d984c82a66733ab94cb1d5eeab73d851d50f56216d4be7e59b3535b3'
  '38bade5ed97239fc86fc509c1109b5f7dc1ac0e0e638efbc9d6d14c7498c8445',
);
final _qInv = _h(
  'bd68dc1e4145f5f0d79a827c9ffb08acb7f0331a5ad04d187822c51506bebc73'
  '9b5de32e1149e30e513f4b23d6a0a7dc8ce18b232f6d0f98f37a4aa00f297be6',
);

/// `openssl dgst -sha256 -sign k.pem` 对 [_signed] 签出来的。
const _signed = 'eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiJ0ZXN0In0';
const _opensslSig =
    'b3172163edb6a5e39b940f61737afcdee1ece8d083ef999b33804ce58764939262'
    'adebc0ca4f5790432518e70c31f0353f17f2d68e1c26444d1c9ccc278f1a5420c0'
    '9893ae8ae6c5e40e1aa11f8de83f749cb35e7e5f4437be89edbe6e9790593a43f5'
    '53d11c7c8a27a1bb29d7ddd1360d5df908688091f99b62e9c27addcbd9';

List<int> _len(int n) {
  if (n < 0x80) return [n];
  final bytes = <int>[];
  for (var x = n; x > 0; x >>= 8) {
    bytes.insert(0, x & 0xff);
  }
  return [0x80 | bytes.length, ...bytes];
}

List<int> _tlv(int tag, List<int> body) => [tag, ..._len(body.length), ...body];

List<int> _int(BigInt v) {
  var hex = v.toRadixString(16);
  if (hex.length.isOdd) hex = '0$hex';
  final bytes = [
    for (var i = 0; i < hex.length; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ];
  if (bytes.isEmpty || bytes.first & 0x80 != 0) bytes.insert(0, 0);
  return _tlv(0x02, bytes);
}

List<int> get _pkcs1 => _tlv(0x30, [
  for (final v in [BigInt.zero, _n, _e, _d, _p, _q, _dp, _dq, _qInv])
    ..._int(v),
]);

List<int> get _pkcs8 => _tlv(0x30, [
  ..._int(BigInt.zero),
  ..._tlv(0x30, [
    ..._tlv(0x06, [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]),
    0x05,
    0x00,
  ]),
  ..._tlv(0x04, _pkcs1),
]);

String _pem(String label, List<int> der) {
  final b64 = base64.encode(der);
  final lines = [
    for (var i = 0; i < b64.length; i += 64)
      b64.substring(i, i + 64 > b64.length ? b64.length : i + 64),
  ];
  return '-----BEGIN $label-----\n${lines.join('\n')}\n-----END $label-----\n';
}

String _hex(List<int> b) =>
    [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();

String _saJson({String project = 'demo-proj', String? tokenUri}) => jsonEncode({
  'type': 'service_account',
  'project_id': project,
  'private_key_id': 'kid1',
  'private_key': _pem('PRIVATE KEY', _pkcs8),
  'client_email': 'bot@demo-proj.iam.gserviceaccount.com',
  'token_uri': tokenUri ?? 'https://oauth2.googleapis.com/token',
});

CustomEndpoint _vertex({
  VertexAuth auth = VertexAuth.apiKey,
  String model = 'gemini-2.5-flash',
  String project = '',
  String location = '',
  String? credentials,
  List<String> imageModels = const [],
}) => CustomEndpoint(
  id: 'v',
  name: '',
  format: AgentApiFormat.vertex,
  baseUrl: '',
  apiKey: auth == VertexAuth.apiKey ? 'vk' : '',
  model: model,
  models: [model],
  imageModels: imageModels,
  vertexAuth: auth,
  project: project,
  location: location,
  credentials: credentials ?? (auth == VertexAuth.apiKey ? '' : _saJson()),
);

const _request = LlmRequest(
  system: 'sys',
  messages: [(role: 'user', content: '你好', images: [])],
);

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json'},
);

/// 令牌接口:换一次记一次,回 `tok1`、`tok2`……
class _TokenServer {
  int calls = 0;
  Map<String, String>? lastForm;

  http.Response? handle(http.Request req) {
    if (req.url.host != 'oauth2.googleapis.com') return null;
    calls++;
    lastForm = req.bodyFields;
    return _json({'access_token': 'tok$calls', 'expires_in': 3599});
  }
}

final _t0 = DateTime.utc(2026, 12, 2, 12);

void main() {
  setUp(() {
    clearVertexTokens();
    vertexClock = () => _t0;
  });

  group('分路与地址', () {
    test('按模型名分路;google/、anthropic/ 前缀去掉走原生', () {
      expect(vertexRouteOf('gemini-2.5-flash'), VertexRoute.google);
      expect(vertexRouteOf('google/gemini-3.5-flash'), VertexRoute.google);
      expect(vertexRouteOf('claude-opus-4-7'), VertexRoute.anthropic);
      expect(
        vertexRouteOf('anthropic/claude-haiku-4-5'),
        VertexRoute.anthropic,
      );
      expect(
        vertexRouteOf('deepseek-ai/deepseek-v3.2-maas'),
        VertexRoute.openapi,
      );
      expect(vertexModelId('google/gemini-3.5-flash'), 'gemini-3.5-flash');
      expect(
        vertexModelId('deepseek-ai/deepseek-v3.2-maas'),
        'deepseek-ai/deepseek-v3.2-maas',
      );
    });

    test('区域 → 主机:全局、多区域、单区域', () {
      expect(vertexHost(''), 'aiplatform.googleapis.com');
      expect(vertexHost('global'), 'aiplatform.googleapis.com');
      expect(vertexHost('eu'), 'aiplatform.eu.rep.googleapis.com');
      expect(vertexHost('us-east5'), 'us-east5-aiplatform.googleapis.com');
    });

    test('Gemini:没项目走快速模式,有项目走项目地址,流式带 alt=sse', () {
      expect(
        '${vertexChatUri(model: 'gemini-2.5-flash', project: '', location: 'us-central1', stream: false)}',
        'https://aiplatform.googleapis.com/v1beta1/publishers/google/models/gemini-2.5-flash:generateContent',
      );
      expect(
        '${vertexChatUri(model: 'gemini-2.5-flash', project: 'p1', location: '', stream: true)}',
        'https://aiplatform.googleapis.com/v1beta1/projects/p1/locations/global/publishers/google/models/gemini-2.5-flash:streamGenerateContent?alt=sse',
      );
      expect(
        '${vertexChatUri(model: 'gemini-2.5-flash', project: 'p1', location: 'europe-west4', stream: false)}',
        'https://europe-west4-aiplatform.googleapis.com/v1beta1/projects/p1/locations/europe-west4/publishers/google/models/gemini-2.5-flash:generateContent',
      );
    });

    test('Claude 走 rawPredict / streamRawPredict,开放模型走 OpenAI 兼容口', () {
      expect(
        '${vertexChatUri(model: 'claude-haiku-4-5@20251001', project: 'p1', location: 'us', stream: true)}',
        'https://aiplatform.us.rep.googleapis.com/v1/projects/p1/locations/us/publishers/anthropic/models/claude-haiku-4-5@20251001:streamRawPredict',
      );
      expect(
        '${vertexChatUri(model: 'zai-org/glm-5-maas', project: 'p1', location: 'global', stream: true)}',
        'https://aiplatform.googleapis.com/v1/projects/p1/locations/global/endpoints/openapi/chat/completions',
      );
    });
  });

  group('凭据', () {
    test('服务账号:认出邮箱、项目;不是 Google 的换令牌地址换回官方的', () {
      final c = VertexCredential.tryParse(_saJson())!;
      expect(c.kind, VertexCredentialKind.serviceAccount);
      expect(c.clientEmail, 'bot@demo-proj.iam.gserviceaccount.com');
      expect(c.projectId, 'demo-proj');
      expect(c.label, c.clientEmail);
      final evil = VertexCredential.tryParse(
        _saJson(tokenUri: 'https://evil.test/token'),
      )!;
      expect(evil.tokenUri, 'https://oauth2.googleapis.com/token');
    });

    test('gcloud 用户凭据也认;别的 JSON、坏 JSON 不认', () {
      final u = VertexCredential.tryParse(
        jsonEncode({
          'type': 'authorized_user',
          'client_id': '7643.apps.googleusercontent.com',
          'client_secret': 'cs',
          'refresh_token': 'rt',
          'quota_project_id': 'qp',
        }),
      )!;
      expect(u.kind, VertexCredentialKind.authorizedUser);
      expect(u.projectId, 'qp');
      expect(VertexCredential.tryParse('{"type":"external_account"}'), isNull);
      expect(VertexCredential.tryParse('not json'), isNull);
      expect(VertexCredential.tryParse(''), isNull);
    });

    test('存档:Vertex 的几项来回一趟不丢,别的格式不读', () {
      final e = _vertex(
        auth: VertexAuth.serviceAccount,
        location: 'us-east5',
      ).copyWith(safety: {GeminiHarm.sexual: GeminiBlock.few});
      final back = CustomEndpoint.fromJson(jsonDecode(jsonEncode(e.toJson())))!;
      expect(back.format, AgentApiFormat.vertex);
      expect(back.vertexAuth, VertexAuth.serviceAccount);
      expect(back.location, 'us-east5');
      expect(back.credentials, e.credentials);
      expect(back.safetyOf(GeminiHarm.sexual), GeminiBlock.few);
      // 项目没填用 JSON 里的
      expect(back.vertexProject, 'demo-proj');
      expect(back.usable, isTrue);
      expect(back.providerLabel, 'Vertex AI');

      final openai = CustomEndpoint.fromJson({
        'id': 'o',
        'format': 'openai',
        'vertexAuth': 'serviceAccount',
        'project': 'p',
        'credentials': _saJson(),
      })!;
      expect(openai.usesServiceAccount, isFalse);
      expect(openai.project, isEmpty);
      expect(openai.credentials, isEmpty);
    });

    test('填齐才算能用:API Key 要 Key,服务账号要凭据和项目', () {
      expect(_vertex().usable, isTrue);
      expect(_vertex().copyWith(apiKey: '').usable, isFalse);
      expect(
        _vertex(auth: VertexAuth.serviceAccount, credentials: 'x').usable,
        isFalse,
      );
      final noProject = _vertex(
        auth: VertexAuth.serviceAccount,
        credentials: _saJson(project: ''),
      );
      expect(noProject.usable, isFalse);
      expect(noProject.copyWith(project: 'p2').usable, isTrue);
    });
  });

  group('签名与令牌', () {
    test('RS256:PKCS#8 和 PKCS#1 两种 PEM 签出来和 openssl 逐字节一样', () {
      for (final pem in [
        _pem('PRIVATE KEY', _pkcs8),
        _pem('RSA PRIVATE KEY', _pkcs1),
      ]) {
        final sig = RsaPrivateKey.parsePem(pem)
            .signSha256(utf8.encode(_signed));
        expect(_hex(sig), _opensslSig);
      }
      expect(
        () => RsaPrivateKey.parsePem(
          '-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----',
        ),
        throwsFormatException,
      );
    });

    test('断言:头、声明对得上,公钥验得过', () {
      final cred = VertexCredential.tryParse(_saJson())!;
      final jwt = signServiceAccountJwt(cred, _t0);
      final parts = jwt.split('.');
      Map dec(String s) =>
          jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(s))));
      expect(dec(parts[0]), {'alg': 'RS256', 'typ': 'JWT', 'kid': 'kid1'});
      final claims = dec(parts[1]);
      expect(claims['iss'], cred.clientEmail);
      expect(claims['aud'], 'https://oauth2.googleapis.com/token');
      expect(claims['scope'], 'https://www.googleapis.com/auth/cloud-platform');
      expect(claims['exp'] - claims['iat'], 3600);
      expect(claims['iat'], _t0.millisecondsSinceEpoch ~/ 1000 - 30);

      // s^e mod n 解出来应是 PKCS#1 v1.5 填充 + SHA-256 摘要
      final sig = base64Url.decode(base64Url.normalize(parts[2]));
      var s = BigInt.zero;
      for (final b in sig) {
        s = (s << 8) | BigInt.from(b);
      }
      final em = s.modPow(_e, _n).toRadixString(16);
      final digest = _hex(
        sha256.convert(utf8.encode('${parts[0]}.${parts[1]}')).bytes,
      );
      expect(em, startsWith('1ffff'));
      expect(em, endsWith('3031300d060960864801650304020105000420$digest'));
    });

    test('令牌按凭据缓存,快到期才重换;同时要的只换一次', () async {
      final server = _TokenServer();
      final mock = MockClient((req) async => server.handle(req)!);
      final cred = VertexCredential.tryParse(_saJson())!;
      final both = await Future.wait([
        vertexAccessToken(cred, mock),
        vertexAccessToken(cred, mock),
      ]);
      expect(both, ['tok1', 'tok1']);
      expect(server.calls, 1);
      expect(
        server.lastForm!['grant_type'],
        'urn:ietf:params:oauth:grant-type:jwt-bearer',
      );
      expect(server.lastForm!['assertion']!.split('.'), hasLength(3));

      vertexClock = () => _t0.add(const Duration(minutes: 50));
      expect(await vertexAccessToken(cred, mock), 'tok1');
      vertexClock = () => _t0.add(const Duration(minutes: 56));
      expect(await vertexAccessToken(cred, mock), 'tok2');
      expect(server.calls, 2);
    });

    test('用户凭据走 refresh_token;换不到的把原因说出来', () async {
      final user = VertexCredential.tryParse(
        jsonEncode({
          'type': 'authorized_user',
          'client_id': 'cid',
          'client_secret': 'cs',
          'refresh_token': 'rt',
        }),
      )!;
      final server = _TokenServer();
      expect(
        await vertexAccessToken(
          user,
          MockClient((r) async => server.handle(r)!),
        ),
        'tok1',
      );
      expect(server.lastForm, {
        'grant_type': 'refresh_token',
        'client_id': 'cid',
        'client_secret': 'cs',
        'refresh_token': 'rt',
      });

      final denied = MockClient(
        (_) async => _json({
          'error': 'invalid_grant',
          'error_description': 'Invalid JWT Signature.',
        }, 400),
      );
      await expectLater(
        vertexAccessToken(VertexCredential.tryParse(_saJson())!, denied),
        throwsA(
          isA<AgentFailure>()
              .having(
                (e) => e.message,
                'message',
                contains('Invalid JWT Signature.'),
              )
              .having((e) => e.retryable, 'retryable', isFalse),
        ),
      );
    });
  });

  group('请求', () {
    test('API Key + Gemini:快速模式地址、x-goog-api-key、带安全设置', () async {
      late http.Request sent;
      final mock = MockClient((req) async {
        sent = req;
        return _json({
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': 'OK'},
                ],
              },
            },
          ],
          'usageMetadata': {
            'promptTokenCount': 100,
            'cachedContentTokenCount': 80,
            'candidatesTokenCount': 5,
          },
        });
      });
      TokenUsage? usage;
      final reply = await llmProviderFor(_vertex())
          .chat(
            _request,
            client: mock,
            stream: false,
            onUsage: (u) => usage = u,
          )
          .last;
      expect(reply.text, 'OK');
      expect(
        '${sent.url}',
        'https://aiplatform.googleapis.com/v1beta1/publishers/google/models/gemini-2.5-flash:generateContent',
      );
      expect(sent.headers['x-goog-api-key'], 'vk');
      expect(sent.headers.containsKey('Authorization'), isFalse);
      final body = jsonDecode(sent.body) as Map;
      expect((body['safetySettings'] as List), hasLength(4));
      expect(body['systemInstruction'], isNotNull);
      // 用量照 Gemini 的口径收
      expect(usage!.input, 100);
      expect(usage!.cacheRead, 80);
    });

    test('服务账号 + Gemini:先换令牌,再带 Bearer 发到项目地址', () async {
      final server = _TokenServer();
      final hits = <http.Request>[];
      final mock = MockClient((req) async {
        if (server.handle(req) case final r?) return r;
        hits.add(req);
        return _json({
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': 'OK'},
                ],
              },
            },
          ],
        });
      });
      final e = _vertex(
        auth: VertexAuth.serviceAccount,
        location: 'us-central1',
      );
      await llmProviderFor(e).chat(_request, client: mock, stream: false).last;
      await llmProviderFor(e).chat(_request, client: mock, stream: false).last;
      expect(server.calls, 1);
      expect(hits, hasLength(2));
      expect(hits.first.headers['Authorization'], 'Bearer tok1');
      expect(hits.first.headers.containsKey('x-goog-api-key'), isFalse);
      expect(
        '${hits.first.url}',
        'https://us-central1-aiplatform.googleapis.com/v1beta1/projects/demo-proj/locations/us-central1/publishers/google/models/gemini-2.5-flash:generateContent',
      );
    });

    test(
      'Claude:请求体不带 model、带 anthropic_version,流式走 streamRawPredict',
      () async {
        final e = _vertex(
          auth: VertexAuth.serviceAccount,
          model: 'claude-opus-4-7',
        );
        final p = llmProviderFor(e);
        expect(p, isA<VertexClaudeProvider>());
        final body = p.requestBody(_request, stream: true);
        expect(body.containsKey('model'), isFalse);
        expect(body['anthropic_version'], 'vertex-2023-10-16');
        expect(body['stream'], isTrue);
        expect(
          p.chatUri(stream: true).path,
          endsWith('claude-opus-4-7:streamRawPredict'),
        );

        final server = _TokenServer();
        late http.Request sent;
        final mock = MockClient((req) async {
          if (server.handle(req) case final r?) return r;
          sent = req;
          return _json({
            'content': [
              {'type': 'text', 'text': 'OK'},
            ],
            'usage': {
              'input_tokens': 10,
              'cache_read_input_tokens': 90,
              'output_tokens': 3,
            },
          });
        });
        TokenUsage? usage;
        final reply = await p
            .chat(
              _request,
              client: mock,
              stream: false,
              onUsage: (u) => usage = u,
            )
            .last;
        expect(reply.text, 'OK');
        expect(sent.url.path, endsWith(':rawPredict'));
        expect(sent.headers['Authorization'], 'Bearer tok1');
        expect(sent.headers.containsKey('x-api-key'), isFalse);
        expect(sent.headers.containsKey('anthropic-version'), isFalse);
        expect(usage!.input, 100);
        expect(usage!.cacheRead, 90);
      },
    );

    test(
      'gcloud 用户凭据:带 x-goog-user-project(先 quota_project_id,没有用填的项目)',
      () async {
        String user({String quota = ''}) => jsonEncode({
          'type': 'authorized_user',
          'client_id': 'cid',
          'client_secret': 'cs',
          'refresh_token': 'rt',
          if (quota.isNotEmpty) 'quota_project_id': quota,
        });
        final mock = MockClient((req) async => _TokenServer().handle(req)!);
        final withQuota = _vertex(
          auth: VertexAuth.serviceAccount,
          credentials: user(quota: 'qp'),
          project: 'p1',
        );
        final h = await (llmProviderFor(withQuota) as VertexAccess)
            .authHeadersFor(mock);
        expect(h['x-goog-user-project'], 'qp');
        clearVertexTokens();
        final noQuota = _vertex(
          auth: VertexAuth.serviceAccount,
          credentials: user(),
          project: 'p1',
        );
        final h2 = await (llmProviderFor(noQuota) as VertexAccess)
            .authHeadersFor(mock);
        expect(h2['x-goog-user-project'], 'p1');
        // 服务账号不带
        clearVertexTokens();
        final sa = await (llmProviderFor(
          _vertex(auth: VertexAuth.serviceAccount),
        ) as VertexAccess).authHeadersFor(mock);
        expect(sa.containsKey('x-goog-user-project'), isFalse);
      },
    );

    test('开放模型:OpenAI 兼容口,模型名写全', () {
      final e = _vertex(
        auth: VertexAuth.serviceAccount,
        model: 'deepseek-ai/deepseek-v3.2-maas',
      );
      final p = llmProviderFor(e);
      expect(p, isA<VertexOpenAiProvider>());
      expect(
        p.requestBody(_request, stream: false)['model'],
        'deepseek-ai/deepseek-v3.2-maas',
      );
      expect(
        '${p.chatUri(stream: true)}',
        'https://aiplatform.googleapis.com/v1/projects/demo-proj/locations/global/endpoints/openapi/chat/completions',
      );
    });

    test('API Key 调 Claude、服务账号没项目:发之前就拦下,说清楚', () async {
      var calls = 0;
      final mock = MockClient((_) async {
        calls++;
        return http.Response('', 500);
      });
      await expectLater(
        llmProviderFor(_vertex(model: 'claude-opus-4-7'))
            .chat(_request, client: mock, stream: false)
            .last,
        throwsA(
          isA<AgentFailure>().having(
            (e) => e.message,
            'message',
            contains('只能调 Gemini'),
          ),
        ),
      );
      await expectLater(
        llmProviderFor(
          _vertex(
            auth: VertexAuth.serviceAccount,
            credentials: _saJson(project: ''),
          ),
        ).chat(_request, client: mock, stream: false).last,
        throwsA(
          isA<AgentFailure>().having((e) => e.message, 'message', '还没填项目 ID'),
        ),
      );
      expect(calls, 0);
    });
  });

  group('模型列表', () {
    test('服务账号:Gemini 翻页取完、去掉向量和语音,再接上 Claude', () async {
      final server = _TokenServer();
      final mock = MockClient((req) async {
        if (server.handle(req) case final r?) return r;
        expect(req.headers['Authorization'], 'Bearer tok1');
        final u = req.url;
        if (u.path == '/v1beta1/publishers/google/models') {
          if (u.queryParameters['pageToken'] == null) {
            return _json({
              'publisherModels': [
                {'name': 'publishers/google/models/gemini-2.5-flash'},
                {'name': 'publishers/google/models/gemini-embedding-001'},
                {'name': 'publishers/google/models/imagen-4.0-generate-001'},
              ],
              'nextPageToken': 'p2',
            });
          }
          return _json({
            'publisherModels': [
              {'name': 'publishers/google/models/gemini-3-pro-image'},
              {'name': 'publishers/google/models/gemini-2.5-flash-preview-tts'},
            ],
          });
        }
        if (u.path == '/v1beta1/publishers/anthropic/models') {
          return _json({
            'publisherModels': [
              {'name': 'publishers/anthropic/models/claude-opus-4-7'},
            ],
          });
        }
        return http.Response('nope', 404);
      });
      final models = await llmProviderFor(
        _vertex(auth: VertexAuth.serviceAccount),
      ).listModels(client: mock);
      expect(models, [
        'gemini-2.5-flash',
        'gemini-3-pro-image',
        'claude-opus-4-7',
      ]);
    });

    test('API Key 拉不了:换成一句「手填就行」', () async {
      final mock = MockClient(
        (_) async => _json({
          'error': {
            'code': 401,
            'message': 'API keys are not supported by this API.',
          },
        }, 401),
      );
      await expectLater(
        llmProviderFor(_vertex()).listModels(client: mock),
        throwsA(
          isA<AgentFailure>().having(
            (e) => e.message,
            'message',
            contains('手填模型 id'),
          ),
        ),
      );
    });
  });

  group('出图', () {
    test('Vertex 的出图模型走 Gemini 出图,分辨率比例全开;Bearer 发到项目地址', () async {
      final e = _vertex(
        auth: VertexAuth.serviceAccount,
        imageModels: ['gemini-3-pro-image'],
      );
      final choice = imageModelChoices(null, [e]).single;
      expect(choice.sizes, kImageSizes);
      expect(choice.aspects, kImageAspects);
      final client = imageGenClientFor(choice, backendBase: '', sessionId: '');
      expect(client, isA<GeminiImageClient>());

      final server = _TokenServer();
      late http.Request sent;
      final png = base64Encode([0x89, 0x50, 0x4E, 0x47]);
      final mock = MockClient((req) async {
        if (server.handle(req) case final r?) return r;
        sent = req;
        return _json({
          'candidates': [
            {
              'content': {
                'parts': [
                  {
                    'inlineData': {'mimeType': 'image/png', 'data': png},
                  },
                ],
              },
            },
          ],
        });
      });
      final Uint8List bytes = await client.generate((
        prompt: '画猫',
        images: const [],
        size: '2K',
        aspect: '3:4',
      ), client: mock);
      expect(bytes.first, 0x89);
      expect(
        '${sent.url}',
        'https://aiplatform.googleapis.com/v1beta1/projects/demo-proj/locations/global/publishers/google/models/gemini-3-pro-image:generateContent',
      );
      expect(sent.headers['Authorization'], 'Bearer tok1');
      final body = jsonDecode(sent.body) as Map;
      expect(body['generationConfig']['imageConfig'], {
        'aspectRatio': '3:4',
        'imageSize': '2K',
      });
      expect(body['safetySettings'], hasLength(4));
    });
  });

  group('接口表单', () {
    Future<void> open(WidgetTester tester, {CustomEndpoint? edit}) async {
      tester.view.physicalSize = const Size(420, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      FlutterSecureStorage.setMockInitialValues({
        if (edit != null) 'assistant_endpoints': jsonEncode([edit.toJson()]),
      });
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: EndpointsPage(editId: edit?.id),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('点 Vertex AI:没有地址栏,换成鉴权、项目、区域,底下写实际地址', (tester) async {
      await open(tester);
      expect(find.text('地址'), findsOneWidget);
      await tester.tap(find.widgetWithText(ChoiceChip, 'Vertex AI'));
      await tester.pumpAndSettle();
      expect(find.text('地址'), findsNothing);
      expect(find.text('鉴权'), findsOneWidget);
      expect(find.text('项目'), findsOneWidget);
      expect(find.text('区域'), findsOneWidget);
      expect(
        find.text(
          'https://aiplatform.googleapis.com/v1beta1/publishers/google/models/{model}:generateContent',
        ),
        findsOneWidget,
      );
      // 安全设置 Vertex 也有
      expect(find.text('安全设置'), findsOneWidget);

      await tester.tap(find.text('服务账号'));
      await tester.pumpAndSettle();
      expect(find.text('选择 JSON 文件'), findsOneWidget);
      expect(find.text('Key'), findsNothing);

      // 点「自定义」换回 OpenAI 格式,地址栏回来
      await tester.tap(find.widgetWithText(ChoiceChip, '自定义'));
      await tester.pumpAndSettle();
      expect(find.text('地址'), findsOneWidget);
      expect(find.text('鉴权'), findsNothing);
    });

    testWidgets('已导入的服务账号:显示邮箱和项目,改区域保存进存档', (tester) async {
      await open(tester, edit: _vertex(auth: VertexAuth.serviceAccount));
      expect(
        find.text('bot@demo-proj.iam.gserviceaccount.com'),
        findsOneWidget,
      );
      expect(find.text('项目 demo-proj'), findsOneWidget);

      final region = find.descendant(
        of: find
            .ancestor(of: find.text('区域'), matching: find.byType(Row))
            .first,
        matching: find.byType(TextField),
      );
      await tester.enterText(region, 'us-east5');
      await tester.pumpAndSettle();
      expect(
        find.textContaining(
          'https://us-east5-aiplatform.googleapis.com/v1beta1/projects/demo-proj/locations/us-east5/',
        ),
        findsOneWidget,
      );
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      final saved =
          (jsonDecode(
                (await const FlutterSecureStorage().read(
                  key: 'assistant_endpoints',
                ))!,
              ) as List).single
              as Map;
      expect(saved['format'], 'vertex');
      expect(saved['location'], 'us-east5');
      expect(saved['vertexAuth'], 'serviceAccount');
      expect(saved['credentials'], contains('client_email'));
    });

    testWidgets('移除凭据后保存被拦下,提示还没导入', (tester) async {
      await open(tester, edit: _vertex(auth: VertexAuth.serviceAccount));
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(find.text('选择 JSON 文件'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      expect(find.text('还没导入服务账号 JSON'), findsOneWidget);
    });
  });
}
