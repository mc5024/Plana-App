import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;

import 'package:plana_app/core/auth/secure_storage.dart';
import 'package:plana_app/core/net/gen_abort.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/util/image_ops.dart';
import 'package:plana_app/features/assistant/agent_model.dart';
import 'package:plana_app/features/assistant/assistant_settings.dart';
import 'package:plana_app/features/assistant/custom_endpoint.dart';
import 'package:plana_app/features/assistant/domain/agent_event.dart';
import 'package:plana_app/features/assistant/domain/conversation.dart';
import 'package:plana_app/features/assistant/domain/turn_request.dart';
import 'package:plana_app/features/assistant/domain/usage.dart';
import 'package:plana_app/features/assistant/endpoints_page.dart';
import 'package:plana_app/features/assistant/image_gen/image_gen_client.dart';
import 'package:plana_app/features/assistant/image_gen/image_models.dart';
import 'package:plana_app/features/assistant/llm/anthropic_provider.dart';
import 'package:plana_app/features/assistant/llm/gemini_provider.dart';
import 'package:plana_app/features/assistant/llm/llm_image.dart';
import 'package:plana_app/features/assistant/llm/llm_provider.dart';
import 'package:plana_app/features/assistant/llm/openai_provider.dart';
import 'package:plana_app/features/assistant/llm/plana_channel_provider.dart';
import 'package:plana_app/features/assistant/presets/default_rules.dart';
import 'package:plana_app/features/assistant/presets/preset_rule.dart';
import 'package:plana_app/features/assistant/presets/rules_file.dart';
import 'package:plana_app/features/assistant/presets/rules_library.dart';
import 'package:plana_app/features/assistant/prompt_diff.dart';
import 'package:plana_app/features/assistant/protocol/fenced_protocol.dart';
import 'package:plana_app/features/assistant/protocol/reply_parser.dart';
import 'package:plana_app/features/assistant/runtime/local_runtime.dart';
import 'package:plana_app/features/assistant/runtime/placeholders.dart';
import 'package:plana_app/features/assistant/runtime/prompt_assets.dart';
import 'package:plana_app/features/assistant/runtime/refusal.dart';
import 'package:plana_app/features/assistant/tools/artist_tool.dart';
import 'package:plana_app/features/assistant/tools/my_library.dart';
import 'package:plana_app/features/assistant/tools/oc_tool.dart';
import 'package:plana_app/features/assistant/tools/offline_tags.dart';
import 'package:plana_app/features/assistant/tools/tag_tool.dart';
import 'package:plana_app/features/assistant/tools/tool_context.dart';
import 'package:plana_app/features/assistant/tools/tool_settings.dart';
import 'package:plana_app/features/editor/data/tag_index.dart';
import 'package:plana_app/features/generate/models.dart';
import 'package:plana_app/l10n/app_localizations.dart';

Directory _tempRoot(String prefix) {
  final root = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() async {
    for (var i = 0; i < 10; i++) {
      try {
        if (root.existsSync()) root.deleteSync(recursive: true);
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });
  return root;
}

PromptTexts _texts() =>
    PromptTexts.parse(File('assets/prompts/texts.yaml').readAsStringSync());

CustomEndpoint _ep(
  AgentApiFormat f, {
  String id = 'ep1',
  String baseUrl = 'https://llm.test/v1',
  String apiKey = 'k',
  String model = 'm',
  List<String> models = const [],
  List<String> imageModels = const [],
}) => CustomEndpoint(
  id: id,
  name: '',
  format: f,
  baseUrl: baseUrl,
  apiKey: apiKey,
  model: model,
  models: models,
  imageModels: imageModels,
);

class _MemorySecureStorage extends FlutterSecureStorage {
  _MemorySecureStorage({
    Map<String, String>? initial,
    this.readError,
    this.readGate,
  }) : data = Map<String, String>.of(initial ?? const {});

  final Map<String, String> data;
  Object? readError;
  Object? writeError;
  Completer<void>? readGate;
  int writeCount = 0;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (readGate != null) await readGate!.future;
    if (readError != null) throw readError!;
    return data[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    writeCount++;
    if (writeError != null) throw writeError!;
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
  }
}

class _CapturingProvider implements LlmProvider {
  _CapturingProvider(this.handler);

  final Stream<LlmText> Function(
    LlmRequest req,
    http.Client client,
    bool stream,
    Duration? timeout,
  )
  handler;

  @override
  LlmCapabilities get capabilities =>
      const LlmCapabilities(streaming: true, thinking: true);

  @override
  String? thinkNote(ThinkLevel level) => null;

  @override
  Stream<LlmText> chat(
    LlmRequest request, {
    required http.Client client,
    void Function(TokenUsage)? onUsage,
    bool stream = true,
    Duration? timeout,
  }) => handler(request, client, stream, timeout);
}

class _FakeTagLookup implements TagLookup {
  int? lastCategory;

  @override
  Future<List<TagRecord>> roleCandidates(String text, {int limit = 5}) async =>
      const [];

  @override
  Future<List<TagRecord>> characters({
    String query = '',
    String origin = '',
    int limit = 10,
  }) async => const [];

  @override
  Future<List<TagRecord>> tags(
    String query, {
    int? category,
    int limit = 10,
  }) async {
    lastCategory = category;
    return const [];
  }
}

class _FakeOnlineWiki implements OnlineTags {
  _FakeOnlineWiki(this.wikis);

  final Map<String, String> wikis;
  final queried = <String>[];

  @override
  Future<List<SemanticHit>> characters(String query, {int limit = 10}) async =>
      const [];

  @override
  Future<String?> wiki(String tag) async {
    queried.add(tag);
    return wikis[tag];
  }

  @override
  Future<List<String>?> filterRoles(String userText, List<String> tags) async =>
      null;
}

class _FixedPref extends AssistantModelPrefNotifier {
  _FixedPref(this.initial);
  final String initial;

  @override
  Future<String> build() async => initial;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('1. YAML 安全、RulesLibrary 写链与默认规则缓存', () {
    test('YAML 自环引用报 FormatException 不栈溢出', () {
      const cyclic = 'a: &a\n  - *a\n';
      expect(() => decodeRulesFile(cyclic), throwsFormatException);
    });

    test('YAML Billion Laughs 节点爆炸受节点预算拦截', () {
      const bomb = '''
a: &a ["x", "x", "x", "x", "x", "x", "x", "x", "x", "x"]
b: &b [*a, *a, *a, *a, *a, *a, *a, *a, *a, *a]
c: &c [*b, *b, *b, *b, *b, *b, *b, *b, *b, *b]
d: &d [*c, *c, *c, *c, *c, *c, *c, *c, *c, *c]
e: &e [*d, *d, *d, *d, *d, *d, *d, *d, *d, *d]
sections: *e
''';
      expect(() => decodeRulesFile(bomb), throwsFormatException);
    });

    test('YAML 递归深度超过 32 层被拒绝', () {
      final deep = '${'[' * 40}1${']' * 40}';
      expect(() => decodeRulesFile(deep), throwsFormatException);
    });

    test('超过 5 MiB 的输入文本或字节被拒绝', () async {
      final huge = 'a' * (5 * 1024 * 1024 + 16);
      expect(() => decodeRulesFile(huge), throwsFormatException);
      await expectLater(
        decodeRulesBytesAsync(Uint8List(5 * 1024 * 1024 + 16)),
        throwsFormatException,
      );
    });

    test('RulesLibraryNotifier 写前等待加载且单次写盘失败不毒化后续保存', () async {
      final root = _tempRoot('plana_rules_chain');
      final stores = await AppStores.open(rootOverride: root);
      // 预写入已有预设
      stores.rulesFile.parent.createSync(recursive: true);
      stores.rulesFile.writeAsStringSync(
        jsonEncode(
          const RulesLibrary(
            presets: [
              RulesPreset(
                id: 'old1',
                name: '已有预设',
                author: '',
                models: {RulesFamily.nai5},
                rules: [PresetRule(name: 'role', content: 'R0')],
              ),
            ],
          ).toJson(),
        ),
      );
      final c = ProviderContainer(
        overrides: [appStoresProvider.overrideWithValue(stores)],
      );
      addTearDown(c.dispose);

      // 未先 await future 直接 add: 不能覆写掉 old1
      final n = c.read(rulesLibraryProvider.notifier);
      final id2 = await n.add(
        name: '新预设',
        author: '',
        models: {RulesFamily.nai5},
        rules: const [PresetRule(name: 'role', content: 'R1')],
      );
      expect(
        c.read(rulesLibraryProvider).value!.presets.map((p) => p.id),
        ['old1', id2],
      );

      // 制造一次写盘失败:把 .tmp 路径占成目录
      final blocker = Directory('${stores.rulesFile.path}.tmp')..createSync();
      await expectLater(
        n.add(
          name: '会失败',
          author: '',
          models: {RulesFamily.nai5},
          rules: const [PresetRule(name: 'role', content: 'R2')],
        ),
        throwsA(isA<FileSystemException>()),
      );
      blocker.deleteSync();

      // 后续写盘应恢复正常(写链未被毒化)
      final id3 = await n.add(
        name: '恢复后',
        author: '',
        models: {RulesFamily.nai5},
        rules: const [PresetRule(name: 'role', content: 'R3')],
      );
      expect(
        c.read(rulesLibraryProvider).value!.presets.map((p) => p.id),
        containsAll(['old1', id2, id3]),
      );
    });

    test('bundledDefaultRules 首次加载失败后清缓存,下次可恢复', () async {
      var failOnce = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final realBytes = await File('assets/prompts/nai45.json').readAsBytes();
      messenger.setMockMessageHandler('flutter/assets', (message) async {
        final key = utf8.decode(
          message!.buffer.asUint8List(
            message.offsetInBytes,
            message.lengthInBytes,
          ),
        );
        if (key == 'assets/prompts/nai45.json') {
          if (failOnce) {
            failOnce = false;
            return null;
          }
          return ByteData.sublistView(realBytes);
        }
        return null;
      });
      addTearDown(() => messenger.setMockMessageHandler('flutter/assets', null));

      await expectLater(
        bundledDefaultRules(RulesFamily.nai45),
        throwsA(anything),
      );
      final recovered = await bundledDefaultRules(RulesFamily.nai45);
      expect(recovered.rules, isNotEmpty);
    });
  });

  group('2. 自定义端点安全、并发与配置页', () {
    test('tryChatUri 与 chatUri 对输入中途的非法 URL 容错不抛 FormatException', () {
      final bad = _ep(AgentApiFormat.openai, baseUrl: 'http://[::1');
      expect(bad.tryChatUri, isNull);
      expect(() => bad.chatUri, returnsNormally);
      expect(bad.chatUri.host, isEmpty);
    });

    test('CustomEndpointsNotifier: Keystore 读错时拒绝覆写、写盘失败向上抛出且不毒化写链', () async {
      final failing = _MemorySecureStorage(
        initial: {
          'assistant_endpoints': jsonEncode([_ep(AgentApiFormat.openai).toJson()]),
        },
        readError: StateError('keystore locked'),
      );
      final c1 = ProviderContainer(
        overrides: [secureStorageProvider.overrideWithValue(failing)],
      );
      addTearDown(c1.dispose);

      // 读错状态下 put 必须失败且不能覆写已有数据
      await expectLater(
        c1.read(customEndpointsProvider.notifier).put(_ep(AgentApiFormat.openai, id: 'ep2')),
        throwsA(isA<StateError>()),
      );
      expect(failing.writeCount, 0);

      // 并发 put 在 build 未完成前排队串行,保留原有条目
      final gate = Completer<void>();
      final storage = _MemorySecureStorage(
        initial: {
          'assistant_endpoints': jsonEncode([_ep(AgentApiFormat.openai, id: 'ep0').toJson()]),
        },
        readGate: gate,
      );
      final c2 = ProviderContainer(
        overrides: [secureStorageProvider.overrideWithValue(storage)],
      );
      addTearDown(c2.dispose);
      final notifier = c2.read(customEndpointsProvider.notifier);
      final f1 = notifier.put(_ep(AgentApiFormat.openai, id: 'ep1'));
      final f2 = notifier.put(_ep(AgentApiFormat.openai, id: 'ep2'));
      gate.complete();
      await Future.wait([f1, f2]);
      expect(
        c2.read(customEndpointsProvider).value!.map((e) => e.id),
        ['ep0', 'ep1', 'ep2'],
      );

      // 单次写盘失败向上抛出,且不毒化下一次写入
      storage.writeError = StateError('disk full');
      await expectLater(
        notifier.put(_ep(AgentApiFormat.openai, id: 'ep3')),
        throwsA(isA<StateError>()),
      );
      storage.writeError = null;
      await notifier.put(_ep(AgentApiFormat.openai, id: 'ep4'));
      expect(
        c2.read(customEndpointsProvider).value!.map((e) => e.id),
        ['ep0', 'ep1', 'ep2', 'ep4'],
      );
    });

    test('assistantModelProvider 校验 r.usable 与 assistantEndpointProvider 对齐', () async {
      final unusable = _ep(AgentApiFormat.openai, id: 'ep1', apiKey: '', model: 'm');
      final storage = _MemorySecureStorage(
        initial: {'assistant_endpoints': jsonEncode([unusable.toJson()])},
      );
      final c = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(storage),
          assistantModelPrefProvider.overrideWith(() => _FixedPref('custom:ep1/m')),
          assistantBotAuthorizedProvider.overrideWithValue(true),
          agentModelsProvider.overrideWith(
            (ref) async => parseAgentModels({
              'active': 'glm',
              'choices': {
                'glm': {'name': 'GLM'},
              },
            }),
          ),
        ],
      );
      addTearDown(c.dispose);
      await c.read(customEndpointsProvider.future);
      await c.read(assistantModelPrefProvider.future);
      await c.read(agentModelsProvider.future);

      expect(c.read(assistantEndpointProvider), isNull);
      expect(c.read(assistantModelProvider)?.key, 'glm');
    });

    test('imageModelChoicesProvider 与 assistantBotAuthorizedProvider 取交集', () async {
      final c = ProviderContainer(
        overrides: [
          assistantBotAuthorizedProvider.overrideWithValue(false),
          planaImageChannelsProvider.overrideWith(
            (ref) async => parsePlanaImageChannels({
              'channels': [
                {'key': 'big_gpt', 'name': 'GPT Image'},
              ],
              'authorized': true,
            }),
          ),
          customEndpointsProvider.overrideWith(
            () => _StubEndpoints([
              _ep(
                AgentApiFormat.openai,
                id: 'img1',
                model: '',
                imageModels: ['gpt-image-1'],
              ),
            ]),
          ),
        ],
      );
      addTearDown(c.dispose);
      await c.read(planaImageChannelsProvider.future);
      await c.read(customEndpointsProvider.future);

      final list = c.read(imageModelChoicesProvider);
      expect(list.first.key, 'plana:big_gpt');
      expect(list.first.available, isFalse);
      expect(list.last.key, 'custom:img1/gpt-image-1');
      expect(list.last.available, isTrue);
    });

    testWidgets('EndpointsPage: 非法 URL 不红屏,放行公网 http:// IP,出图模型高亮使用中', (
      tester,
    ) async {
      final storage = _MemorySecureStorage(
        initial: {
          'assistant_endpoints': jsonEncode([
            _ep(
              AgentApiFormat.openai,
              id: 'ep_img',
              baseUrl: 'http://203.0.113.10:8080/v1',
              model: '',
              imageModels: ['gpt-image-1'],
            ).toJson(),
          ]),
        },
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            secureStorageProvider.overrideWithValue(storage),
            assistantModelPrefProvider.overrideWith(
              () => _FixedPref('image:custom:ep_img/gpt-image-1'),
            ),
            planaImageChannelsProvider.overrideWith(
              (ref) async => (channels: const <PlanaImageChannel>[], authorized: false),
            ),
            assistantBotAuthorizedProvider.overrideWithValue(false),
          ],
          child: const MaterialApp(
            locale: Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: EndpointsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 自定义出图模型 image:custom:ep_img/gpt-image-1 应高亮显示「使用中」
      expect(find.text('使用中'), findsOneWidget);

      // 敲入非法 URL 不应红屏
      final urlField = find.byType(TextField).first;
      await tester.enterText(urlField, 'http://[::1');
      await tester.pump();
      expect(tester.takeException(), isNull);

      // 公网 http:// IP 中转应允许保存
      await tester.enterText(urlField, 'http://203.0.113.20:3000/v1');
      await tester.enterText(find.byType(TextField).at(1), 'sk-test');
      await tester.enterText(find.byType(TextField).at(2), 'gpt-4o');
      await tester.pump();
      final saveBtn = find.widgetWithText(FilledButton, '保存');
      await tester.ensureVisible(saveBtn);
      await tester.pumpAndSettle();
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();

      final savedRaw = storage.data['assistant_endpoints'];
      expect(savedRaw, isNotNull);
      expect(savedRaw, contains('http://203.0.113.20:3000/v1'));
    });
  });

  group('3. 三厂商 Provider、PlanaChannel、生图客户端与图片预处理', () {
    test('所有带鉴权请求禁用重定向且 stream=false 发 Accept: application/json', () async {
      final seen = <http.BaseRequest>[];
      final mock = MockClient.streaming((req, _) async {
        seen.add(req);
        if (req.url.path.endsWith('/models')) {
          return http.StreamedResponse(
            Stream.value(utf8.encode('{"data":[{"id":"m"}]}')),
            200,
          );
        }
        if (req.url.path.endsWith('/api/agent/channel')) {
          return http.StreamedResponse(
            Stream.value(utf8.encode('event: final\ndata: {"text":"ok"}\n\n')),
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        }
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({
                'choices': [
                  {
                    'message': {'content': 'OK'},
                  },
                ],
              }),
            ),
          ),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final openai = OpenAiProvider(_ep(AgentApiFormat.openai));
      await openai.chat(
        const LlmRequest(
          system: 's',
          messages: [(role: 'user', content: 'hi', images: [])],
        ),
        client: mock,
        stream: false,
      ).toList();
      await openai.listModels(client: mock);
      await PlanaChannelProvider(
        baseUrl: 'https://plana.test',
        sessionId: 'sid',
        model: 'glm',
        imageModel: 'nai_v5_full',
      ).chat(
        const LlmRequest(
          system: 's',
          messages: [(role: 'user', content: 'hi', images: [])],
        ),
        client: mock,
      ).toList();

      expect(seen, hasLength(3));
      for (final r in seen) {
        expect(r.followRedirects, isFalse, reason: '${r.url}');
      }
      expect(seen[0].headers['Accept'], 'application/json');
    });

    test('UTF-8 非法字节容错、多行 data: 拼合与 [DONE] 立即中断', () async {
      final sseBody = <int>[
        ...utf8.encode('data: {"choices":[\n'),
        ...utf8.encode('data: {"delta":{"content":"hi ' ),
        0xFF, 0xFE, // 非法 UTF-8 字节
        ...utf8.encode('"}}\n'),
        ...utf8.encode('data: ]}\n\n'),
        ...utf8.encode('data: {"choices":[{"delta":{"reasoning_content":"","reasoning":"think"}}]}\n'),
        ...utf8.encode('data: [DONE]\n'),
        // [DONE] 之后的错误帧不应被处理
        ...utf8.encode('data: {"error":"should not reach"}\n\n'),
      ];
      final mock = MockClient.streaming(
        (req, _) async => http.StreamedResponse(
          Stream.value(sseBody),
          200,
          headers: {'content-type': 'text/event-stream'},
        ),
      );
      final frames = await OpenAiProvider(_ep(AgentApiFormat.openai))
          .chat(
            const LlmRequest(
              system: 's',
              messages: [(role: 'user', content: 'x', images: [])],
            ),
            client: mock,
            stream: true,
          )
          .toList();
      expect(frames.last.text, startsWith('hi '));
      expect(frames.last.reasoning, 'think');
    });

    test('http_provider 流内与 200 JSON 均识别通用 {"error": ...}', () async {
      final err200 = MockClient(
        (_) async => http.Response(
          '{"error":{"message":"quota exceeded"}}',
          200,
          headers: {'content-type': 'application/json'},
        ),
      );
      await expectLater(
        OpenAiProvider(_ep(AgentApiFormat.openai)).chat(
          const LlmRequest(
            system: 's',
            messages: [(role: 'user', content: 'x', images: [])],
          ),
          client: err200,
          stream: false,
        ).toList(),
        throwsA(
          isA<AgentFailure>().having((e) => e.message, 'msg', 'quota exceeded'),
        ),
      );

      final errSse = MockClient(
        (_) async => http.Response(
          'data: {"error":"stream broken"}\n\n',
          200,
          headers: {'content-type': 'text/event-stream'},
        ),
      );
      await expectLater(
        OpenAiProvider(_ep(AgentApiFormat.openai)).chat(
          const LlmRequest(
            system: 's',
            messages: [(role: 'user', content: 'x', images: [])],
          ),
          client: errSse,
          stream: true,
        ).toList(),
        throwsA(
          isA<AgentFailure>().having((e) => e.message, 'msg', 'stream broken'),
        ),
      );
    });

    test('PlanaChannelProvider 与 PlanaImageClient 在无尾随空行 EOF 时刷出最后一帧', () async {
      final chMock = MockClient(
        (_) async => http.Response(
          'event: final\ndata: {"text":"eof ok","reasoning":""}',
          200,
          headers: {'content-type': 'text/event-stream'},
        ),
      );
      final chRes = await PlanaChannelProvider(
        baseUrl: 'https://plana.test',
        sessionId: 'sid',
        model: 'glm',
        imageModel: 'nai_v5_full',
      ).chat(
        const LlmRequest(
          system: 's',
          messages: [(role: 'user', content: 'x', images: [])],
        ),
        client: chMock,
      ).last;
      expect(chRes.text, 'eof ok');

      final png = base64Encode([0x89, 0x50, 0x4E, 0x47, 1, 2]);
      final imgMock = MockClient(
        (_) async => http.Response(
          'event: final\ndata: {"image":"data:image/png;base64,$png"}',
          200,
          headers: {'content-type': 'text/event-stream'},
        ),
      );
      final bytes = await PlanaImageClient(
        baseUrl: 'https://plana.test',
        sessionId: 'sid',
        channel: 'c',
      ).generate(
        (prompt: 'cat', images: const [], size: '', aspect: ''),
        client: imgMock,
      );
      expect(bytes.take(4), [0x89, 0x50, 0x4E, 0x47]);
    });

    test('Gemini: 拦截检测、收紧 thinking 正则、ping 不带 thinkingConfig、_parts 容错', () async {
      expect(geminiThinkingOf('gemini-pro'), GeminiThinking.budget);
      expect(geminiThinkingOf('gemini-exp-1206'), GeminiThinking.budget);
      expect(geminiThinkingOf('gemini-embedding-001'), GeminiThinking.budget);
      expect(geminiThinkingOf('gemini-3-flash'), GeminiThinking.level);
      expect(geminiThinkingOf('gemini-4-argon'), GeminiThinking.level);

      final gem = GeminiProvider(
        _ep(
          AgentApiFormat.google,
          baseUrl: 'https://gem.test/v1beta',
          model: 'gemini-4-carbon',
        ),
      );
      expect(
        gem.parseResponse({
          'candidates': [
            {'content': 'not a map'},
          ],
        }),
        '',
      );

      late Map<String, dynamic> pingSent;
      final pingMock = MockClient((req) async {
        pingSent = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'text': 'OK'},
                  ],
                },
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      await gem.ping(client: pingMock);
      expect(pingSent.containsKey('generationConfig'), isFalse);

      for (final body in [
        {'promptFeedback': {'blockReason': 'SAFETY'}},
        {
          'candidates': [
            {'finishReason': 'PROHIBITED_CONTENT'},
          ],
        },
        {
          'candidates': [
            {'finishReason': 'MAX_TOKENS'},
          ],
        },
      ]) {
        await expectLater(
          gem.chat(
            const LlmRequest(
              system: 's',
              messages: [(role: 'user', content: 'x', images: [])],
            ),
            client: MockClient(
              (_) async => http.Response(
                jsonEncode(body),
                200,
                headers: {'content-type': 'application/json'},
              ),
            ),
            stream: false,
          ).toList(),
          throwsA(isA<AgentFailure>()),
        );
      }
    });

    test('OpenAI 与 Anthropic 检测 finish_reason/stop_reason/refusal 并过滤空白文本', () async {
      final oa = OpenAiProvider(_ep(AgentApiFormat.openai));
      for (final body in [
        {
          'choices': [
            {
              'message': {'content': '', 'refusal': 'Cannot help'},
              'finish_reason': 'stop',
            },
          ],
        },
        {
          'choices': [
            {
              'message': {'content': 'partial'},
              'finish_reason': 'length',
            },
          ],
        },
        {
          'choices': [
            {
              'message': {'content': ''},
              'finish_reason': 'content_filter',
            },
          ],
        },
      ]) {
        await expectLater(
          oa.chat(
            const LlmRequest(
              system: 's',
              messages: [(role: 'user', content: 'x', images: [])],
            ),
            client: MockClient(
              (_) async => http.Response(
                jsonEncode(body),
                200,
                headers: {'content-type': 'application/json'},
              ),
            ),
            stream: false,
          ).toList(),
          throwsA(isA<AgentFailure>()),
        );
      }

      final claude = AnthropicProvider(_ep(AgentApiFormat.anthropic));
      expect(
        claude.parseResponse({
          'content': [
            {'type': 'text', 'text': '   \n\t  '},
          ],
        }),
        '',
      );
      await expectLater(
        claude.chat(
          const LlmRequest(
            system: 's',
            messages: [(role: 'user', content: 'x', images: [])],
          ),
          client: MockClient(
            (_) async => http.Response(
              'data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"}}\n\n',
              200,
              headers: {'content-type': 'text/event-stream'},
            ),
          ),
          stream: true,
        ).toList(),
        throwsA(
          isA<AgentFailure>().having(
            (e) => e.message,
            'msg',
            contains('max_tokens'),
          ),
        ),
      );
    });

    test('GeminiImageClient 跳过 thought 草图、校验空 data、提取拦截原因且校验坏 base64', () async {
      final thoughtPng = base64Encode([1, 1, 1, 1]);
      final realPng = base64Encode([0x89, 0x50, 0x4E, 0x47, 9, 9]);
      final gem = GeminiImageClient(
        _ep(
          AgentApiFormat.google,
          baseUrl: 'https://gem.test/v1beta',
          imageModels: ['gemini-img'],
        ),
        'gemini-img',
      );
      final bytes = await gem.generate(
        (prompt: 'cat', images: const [], size: '', aspect: ''),
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': 'thinking...', 'thought': true},
                      {
                        'thought': true,
                        'inlineData': {'mimeType': 'image/png', 'data': thoughtPng},
                      },
                      {
                        'inlineData': {'mimeType': 'image/png', 'data': ''},
                      },
                      {
                        'inlineData': {
                          'mimeType': 'image/png',
                          'data': 'data:image/png;base64,$realPng',
                        },
                      },
                    ],
                  },
                },
              ],
            }),
            200,
          ),
        ),
      );
      expect(bytes, [0x89, 0x50, 0x4E, 0x47, 9, 9]);

      // 被审核拦截无图无文时透传拦截原因
      await expectLater(
        gem.generate(
          (prompt: 'x', images: const [], size: '', aspect: ''),
          client: MockClient(
            (_) async => http.Response(
              jsonEncode({
                'promptFeedback': {'blockReason': 'PROHIBITED_CONTENT'},
              }),
              200,
            ),
          ),
        ),
        throwsA(
          isA<AgentFailure>().having(
            (e) => e.message,
            'msg',
            contains('PROHIBITED_CONTENT'),
          ),
        ),
      );

      // 非法 base64 转 AgentFailure
      await expectLater(
        gem.generate(
          (prompt: 'x', images: const [], size: '', aspect: ''),
          client: MockClient(
            (_) async => http.Response(
              jsonEncode({
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {
                          'inlineData': {
                            'mimeType': 'image/png',
                            'data': '%%%not-base64%%%',
                          },
                        },
                      ],
                    },
                  },
                ],
              }),
              200,
            ),
          ),
        ),
        throwsA(isA<AgentFailure>()),
      );

      // OpenAiImageClient 外链下载异常统一转 AgentFailure
      final oaImg = OpenAiImageClient(
        _ep(AgentApiFormat.openai, imageModels: ['gpt-image-1']),
        'gpt-image-1',
      );
      await expectLater(
        oaImg.generate(
          (prompt: 'cat', images: const [], size: '', aspect: ''),
          client: MockClient((req) async {
            if (req.url.path.endsWith('/images/generations')) {
              return http.Response(
                jsonEncode({
                  'data': [
                    {'url': 'https://cdn.test/img.png'},
                  ],
                }),
                200,
              );
            }
            throw http.ClientException('connection reset');
          }),
        ),
        throwsA(
          isA<AgentFailure>().having(
            (e) => e.message,
            'msg',
            contains('connection reset'),
          ),
        ),
      );
    });

    test('styleRefResizeJpg 烘焙 EXIF 方向且 prepareLlmImage 对超限坏图报错', () async {
      // 构造宽 40 高 20、EXIF Orientation=6(顺时针 90° 竖拍) 的 JPEG
      final src = img.Image(width: 40, height: 20);
      src.exif.imageIfd.orientation = 6;
      final jpgBytes = Uint8List.fromList(img.encodeJpg(src));
      final outBytes = await styleRefResizeJpg(jpgBytes, maxDim: 100);
      final outImg = img.decodeImage(outBytes)!;
      expect(outImg.width, 20);
      expect(outImg.height, 40);

      // 超过 kLlmImageMaxBytes 且无法解码的损坏数据必须抛 AgentFailure(retryable: false)
      final badHuge = Uint8List(kLlmImageMaxBytes + 64);
      await expectLater(
        prepareLlmImage(badHuge),
        throwsA(
          isA<AgentFailure>().having((e) => e.retryable, 'retryable', isFalse),
        ),
      );
    });
  });

  group('4. 运行时中止、超时、重试、历史规范化与协议边界', () {
    test('GenAbort 真取消、180s 超时、400/402/422 不重试、429 退避重试且重置 thisTurn', () async {
      Duration? seenTimeout;
      final runtime1 = LocalAgentRuntime(
        provider: _CapturingProvider((req, client, stream, timeout) async* {
          seenTimeout = timeout;
          yield (text: 'ok', reasoning: '');
        }),
      );
      final ev1 = await runtime1
          .run(
            const AgentTurnRequest(
              userText: 'hi',
              imageModel: 'nai_v45_full',
              customRules: [PresetRule(name: 'role', content: 'R')],
            ),
          )
          .toList();
      expect(seenTimeout, const Duration(seconds: 180));
      expect(ev1.whereType<AgentDone>().single.result.replyText, 'ok');

      // 400 / 402 / 422 不走外层重试
      for (final status in [400, 402, 422]) {
        var calls = 0;
        final rt = LocalAgentRuntime(
          provider: _CapturingProvider((req, client, stream, timeout) async* {
            calls++;
            throw AgentFailure.http(status, 'err');
          }),
        );
        await expectLater(
          rt
              .run(
                const AgentTurnRequest(
                  userText: 'hi',
                  imageModel: 'nai_v45_full',
                  customRules: [PresetRule(name: 'role', content: 'R')],
                  retries: 3,
                ),
              )
              .toList(),
          throwsA(isA<AgentFailure>()),
        );
        expect(calls, 1, reason: 'HTTP $status 不应重试');
      }

      // 429 保留外层退避重试,并发出 AgentDelta(reset: true),且不泄漏失败尝试的 thisTurn
      var attempt429 = 0;
      final backoffs = <int>[];
      final rt429 = LocalAgentRuntime(
        backoff429: (a) {
          backoffs.add(a);
          return const Duration(milliseconds: 5);
        },
        provider: _CapturingProvider((req, client, stream, timeout) async* {
          attempt429++;
          if (attempt429 == 1) {
            yield (
              text:
                  '```tool_call\n{"name":"search_artist","arguments":{"artist_ids":["A1"]}}\n```',
              reasoning: '',
            );
            return;
          }
          if (attempt429 == 2) {
            throw AgentFailure.http(429, 'rate limited');
          }
          yield (text: '好了', reasoning: '');
        }),
      );
      final ev429 = await rt429
          .run(
            const AgentTurnRequest(
              userText: 'hi',
              imageModel: 'nai_v45_full',
              customRules: [PresetRule(name: 'role', content: 'R')],
              artists: [
                {'id': 'A1', 'name': 'A1', 'prompt': 'artist:foo'},
              ],
              retries: 2,
            ),
          )
          .toList();
      expect(backoffs, [0]);
      expect(ev429.whereType<AgentDelta>().any((d) => d.reset), isTrue);
      // 失败的第一次 attempt 里搜到的 A1 不能污染第二次纯聊天 attempt 的 ledger
      expect(ev429.whereType<AgentDone>().single.result.resources, isEmpty);

      // GenAbort 在 429 退避期间立即唤醒退出
      final abort = GenAbort();
      final rtAbort = LocalAgentRuntime(
        backoff429: (_) => const Duration(seconds: 30),
        provider: _CapturingProvider((req, client, stream, timeout) async* {
          scheduleMicrotask(abort.abort);
          throw AgentFailure.http(429, 'slow');
        }),
      );
      final sw = Stopwatch()..start();
      final evAbort = await rtAbort
          .run(
            const AgentTurnRequest(
              userText: 'hi',
              imageModel: 'nai_v45_full',
              customRules: [PresetRule(name: 'role', content: 'R')],
              retries: 2,
            ),
            abort: abort,
          )
          .toList();
      expect(sw.elapsedMilliseconds, lessThan(1000));
      expect(evAbort.whereType<AgentDone>(), isEmpty);
    });

    test('历史规范化、字段级折叠与画师串折叠不受 ocPlaceholders 误控', () async {
      const multilineArtist = '<artist>\n1.2::harukui::,\n</artist>';
      late List<LlmMessage> captured;
      final rt = LocalAgentRuntime(
        provider: _CapturingProvider((req, client, stream, timeout) async* {
          captured = req.messages;
          yield (text: 'ok', reasoning: '');
        }),
      );

      final replayed = replayText(
        const AssistantMsg(
          id: 'a1',
          role: MsgRole.ai,
          text: 'done',
          at: 1,
          draw: DrawProposal(positive: '$multilineArtist, 1girl'),
        ),
      );
      await rt
          .run(
            AgentTurnRequest(
              userText: '继续用 $multilineArtist 画',
              imageModel: 'nai_v45_full',
              customRules: const [PresetRule(name: 'role', content: 'R')],
              history: [
                const {'role': 'assistant', 'content': '开头的孤立回复'},
                const {'role': 'user', 'content': ''},
                const {'role': 'assistant', 'content': '   '},
                const {'role': 'user', 'content': '上一句'},
                {'role': 'assistant', 'content': replayed},
                const {'role': 'user', 'content': '末尾未配对提问'},
              ],
              artists: const [
                {'id': 'D11', 'name': 'D11', 'prompt': multilineArtist},
              ],
              resources: const {
                'artist': {'D11': multilineArtist},
              },
              tools: const ToolSettings(), // ocPlaceholders 默认 false
            ),
          )
          .toList();

      // 严格交替 user / assistant / user,无连续同角色、无空内容
      expect([for (final m in captured) m.role], ['user', 'assistant', 'user']);
      expect(captured[0].content, '[图片]\n\n上一句');
      expect(captured[1].content, contains('__ARTIST_D11__'));
      expect(captured[1].content, isNot(contains('harukui')));
      // 本轮 userText 即使 ocPlaceholders=false 也必须折叠画师串
      expect(captured[2].content, contains('继续用 __ARTIST_D11__ 画'));
      expect(captured[2].content, isNot(contains('harukui')));

      // replayText 的 transform 在 jsonEncode 之前折叠
      final transformed = replayText(
        const AssistantMsg(
          id: 'a1',
          role: MsgRole.ai,
          text: 'done',
          at: 1,
          draw: DrawProposal(positive: '$multilineArtist, 1girl'),
        ),
        transform: (s) => s.replaceAll(multilineArtist, '__ARTIST_D11__'),
      );
      expect(transformed, contains('__ARTIST_D11__, 1girl'));
      expect(transformed, isNot(contains('harukui')));
    });

    test('placeholders 清洗敏感字符且不因 \\u0000 控制符抛 RangeError', () {
      expect(artistTokenBody('a"b\\c\nd'), 'abcd');
      final plan = ArtistPlan()..add('A1', 'artist:wlop');
      final resolve = artistResolver(plan, const []);
      final r = expandArtistText(
        '__ARTIST_A1__, \u0000999\u0000, \u0001, 1girl',
        resolve,
      );
      expect(r.text, contains('artist:wlop'));
      expect(r.text, contains('1girl'));

      final ocPlan = OcPlan()..add('小小纺', 'silver hair');
      expect(
        expandOcText('__OC_小小纺__, \u000042\u0000, smile', ocPlan),
        contains('silver hair'),
      );
    });

    test('refusalHit 跳过空词; fenced_protocol 剥思考/锚行首/限 12 条', () {
      expect(refusalHit('任意回复', const ['', '   ']), isNull);

      final reply = [
        '<Think>\n```tool_call\n{"name":"lookup_tag","arguments":{"query":"hidden"}}\n```\n</Think>',
        '行内 ```tool_call\n{"name":"lookup_tag","arguments":{"query":"inline"}}\n```',
        for (var i = 0; i < 15; i++)
          '```tool_call\n{"name":"lookup_tag","arguments":{"query":"q$i"}}\n```',
      ].join('\n');
      final parsed = const FencedToolProtocol().parse(reply);
      expect(parsed.calls, hasLength(kMaxToolCallsPerHop));
      expect(parsed.calls.first.args['query'], 'q0');
    });

    test('reply_parser: 嵌套/未闭合/孤立闭思考标签、收紧 _salvage、贴边百分比与标量过滤', () {
      final texts = _texts();
      // 嵌套思考
      expect(
        parseReply('<Think>外<Think>内</Think>续</Think>正文', texts).reply,
        '正文',
      );
      // 未闭合思考
      expect(parseReply('正文<Think>未闭合思考', texts).reply, '正文');
      // 开头漏开标签的孤立闭标签
      expect(parseReply('思考过程</Think>\n真正正文', texts).reply, '真正正文');

      // 纯聊天里缺 positive 的 JSON 示例不被劫持成 OutputFailure
      const chatJson = '示例：\n```json\n{"negative": "lowres"}\n```';
      final chatRes = parseReply(chatJson, texts);
      expect(chatRes.draw, isNull);
      expect(chatRes.reply, chatJson);

      const chatBare = '比如 {"characters": [{"name": "A"}]} 这样写';
      expect(parseReply(chatBare, texts).draw, isNull);

      // 贴边百分比 [0, 50] / [100, 0] 与 NaN/Infinity 过滤 + 列表非标量过滤
      final drawRes = parseReply(
        '```nai_draw\n${jsonEncode({
          'positive': ['1girl', {'bad': 1}, 2, true],
          'characters': [
            {'name': 'A', 'positive': 'a', 'position': [0, 50]},
            {'name': 'B', 'positive': 'b', 'position': [100, 0]},
            {'name': 'C', 'positive': 'c', 'position': {'x': 'NaN', 'y': 'Infinity'}},
          ],
        })}\n```',
        texts,
      );
      expect(drawRes.draw!['positive'], '1girl, 2');
      final chars = drawRes.draw!['characters'] as List;
      expect((chars[0] as Map)['position'], '0.0000,0.5000');
      expect((chars[1] as Map)['position'], '1.0000,0.0000');
      expect((chars[2] as Map).containsKey('position'), isFalse);
    });
  });

  group('5. 工具系统、Domain 反序列化与 prompt_diff', () {
    test('searchArtists/searchOcs 上限 15、remembered 预取上限 10、matchOcs 门槛与本地 OC 占位符', () async {
      final manyArtists = [
        for (var i = 0; i < 25; i++)
          LibArtist(id: 'A$i', name: 'A$i', prompt: 'style tag $i'),
      ];
      expect(
        searchArtists(manyArtists, const {'keyword': 'style'}),
        hasLength(kSearchResultMax),
      );
      final manyOcs = [
        for (var i = 0; i < 25; i++)
          LibOc(
            enName: 'character_m1234_$i',
            zhName: '小星$i',
            aliases: const [],
            tagGroup: 'tag $i',
          ),
      ];
      expect(searchOcs(manyOcs, '小星'), hasLength(kSearchResultMax));

      // remembered 回填上限 10
      final remembered = {
        'artist': {for (var i = 0; i < 15; i++) 'A$i': 'artist:a$i'},
      };
      final block = await const SearchArtistTool().prefetch(
        ToolContext(
          userText: '换个姿势',
          settings: const ToolSettings(),
          texts: _texts(),
          remembered: remembered,
        ),
      );
      expect(block!.text.split('\n').where((l) => l.contains('→')), hasLength(kBlockMax));

      // matchOcs 拒绝单字和内部随机 ID
      final ocs = libOcsOf([
        {
          'en_name': 'character_m8abc12_09z',
          'zh_name': '花',
          'zh_aliases': ['小花'],
          'tag_group': 'flower hair',
        },
      ]);
      expect(matchOcs('画一朵花', ocs), isEmpty);
      expect(matchOcs('character_m8abc12_09z', ocs), isEmpty);
      expect(matchOcs('画小花', ocs), [('小花', 'flower hair')]);

      // oc_tool 优先 zhName 入 ocPlan,不折成本地随机 ID
      final ocCtx = ToolContext(
        userText: '画小花',
        settings: const ToolSettings(enabledOptions: {kOcPlaceholdersOption}),
        texts: _texts(),
        ocs: libOcsOf([
          {
            'en_name': 'character_m8abc12_09z',
            'zh_name': '小小纺',
            'zh_aliases': <String>[],
            'tag_group': 'silver hair, twin braids',
          },
        ]),
      );
      await const SearchOcTool().prefetch(ocCtx);
      expect(
        collapseArtistStrings('silver hair, twin braids', ocCtx.ocPlan.tokens),
        '__OC_小小纺__',
      );

      // intArg 对 NaN / Infinity 兜底
      expect(intArg(double.nan, 7), 7);
      expect(intArg(double.infinity, 7), 7);
    });

    test('LookupTagTool 分类大小写归一,离线无结果回落在线 Wiki', () async {
      final lookup = _FakeTagLookup();
      final wiki = _FakeOnlineWiki({'blue_halo': 'A glowing blue halo.'});
      final res = await const LookupTagTool().call(
        ToolContext(
          userText: '',
          settings: const ToolSettings(),
          texts: _texts(),
          offline: lookup,
          online: wiki,
        ),
        const {'query': 'blue halo', 'category': 'Character'},
      );
      expect(lookup.lastCategory, 4);
      expect(wiki.queried, ['blue_halo']);
      final rows = res.data as List;
      expect(rows.single['wiki'], 'A glowing blue halo.');
    });

    test('promptAsset 与 OfflineTags._roleCache 加载失败清缓存不永久毒化', () async {
      var failOnce = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMessageHandler('flutter/assets', (message) async {
        final key = utf8.decode(
          message!.buffer.asUint8List(
            message.offsetInBytes,
            message.lengthInBytes,
          ),
        );
        if (key == 'assets/prompts/nonexistent_retry_test.md') {
          if (failOnce) {
            failOnce = false;
            return null;
          }
          return ByteData.sublistView(Uint8List.fromList(utf8.encode('recovered')));
        }
        return null;
      });
      addTearDown(() => messenger.setMockMessageHandler('flutter/assets', null));

      await expectLater(
        promptAsset('nonexistent_retry_test.md'),
        throwsA(anything),
      );
      expect(await promptAsset('nonexistent_retry_test.md'), 'recovered');

      // OfflineTags: _index 首次抛错时清 _cache,不永久毒化(确认捕获后可重试)
      var calls = 0;
      final badOffline = OfflineTags(
        Future<TagIndex?>.error(StateError('db error'))..ignore(),
      );
      for (var i = 0; i < 2; i++) {
        try {
          await badOffline.roleCandidates('芙兰朵露');
        } on StateError {
          calls++;
        }
      }
      expect(calls, 2);
    });

    test('OfflineTags 英文按类目检索扩大候选池召回角色', () async {
      final tsv = StringBuffer();
      for (var i = 0; i < 80; i++) {
        tsv.writeln('star_general_$i\t${100000 - i}\t普通$i\t\t0');
      }
      tsv.writeln('star_character_hero\t500\t星之英雄\t\t4');
      final bytes = TagIndexSpec.fromTsv(tsv.toString()).encode();
      final offline = OfflineTags(
        Future.value(TagIndex(ByteData.sublistView(bytes))),
      );
      final chars = await offline.characters(query: 'star', limit: 5);
      expect(chars.map((r) => r.tag), contains('star_character_hero'));
      final catTags = await offline.tags('star', category: 4, limit: 5);
      expect(catTags.map((r) => r.tag), contains('star_character_hero'));
    });

    test('Domain fromJson 抵御畸形类型,PromptSnapshot 兼容 promptRaw,tagCount 计入分区', () {
      expect(toolSubject({'count': double.nan}), '');
      expect(toolSubject({'count': double.infinity}), '');

      final msg = AssistantMsg.fromJson({
        'id': 123,
        'role': 'ai',
        'text': 'ok',
        'at': 'not-a-num',
        'imageHashes': 'not-a-list',
        'imageIds': 42,
        'imageBatch': double.nan,
        'tools': 'bad',
        'draw': {
          'positive': 'a',
          'characters': 'bad',
        },
        'change': {
          'before': {
            'positive': 'a',
            'characters': [
              {'id': '1', 'position': 123, 'avatar': false},
            ],
          },
          'after': 'bad',
        },
        'imageGen': {'prompt': 'cat', 'size': 99, 'aspect': [], 'count': double.infinity},
        'imageModel': 999,
      });
      expect(msg.at, 0);
      expect(msg.imageBatch, 1);
      expect(msg.imageModel, isNull);
      expect(msg.imageGen!.size, '');
      expect(msg.imageGen!.count, 1);
      expect(msg.change!.before.characters.single.position, isNull);

      final snap = const PromptSnapshot(
        positive: '1girl',
        negative: 'lowres',
        promptRaw: '1girl, // note',
        negativePromptRaw: 'lowres',
      );
      final back = PromptSnapshot.fromJson(snap.toJson());
      expect(back.promptRaw, '1girl, // note');
      expect(back.negativePromptRaw, 'lowres');
      // 旧存档缺 promptRaw 时向后兼容为 null
      expect(PromptSnapshot.fromJson(const {'positive': '1girl'}).promptRaw, isNull);

      // ArchivedSession._computeTagCount 计入启用的分区
      final session = ArchivedSession(
        id: 1,
        at: 1,
        msgs: [
          AssistantMsg(
            id: 'a1',
            role: MsgRole.ai,
            text: 'ok',
            at: 1,
            change: AssistantChange(
              before: const PromptSnapshot(),
              after: const PromptSnapshot(
                positive: '1girl, solo',
                sections: [
                  PromptSection.main(),
                  PromptSection(
                    id: 's1',
                    name: '画风',
                    positive: 'artist:foo, masterpiece',
                  ),
                  PromptSection(
                    id: 's2',
                    name: '关掉的',
                    positive: 'hidden_tag',
                    enabled: false,
                  ),
                ],
              ),
            ),
          ),
        ],
      );
      expect(session.tagCount, 4);
    });

    test('prompt_diff: 局部 prosey 不粘前段纯 tag,超长段落 _lcs 快速退化', () {
      final units = promptUnits(
        'artist:foo, Blue Archive, 1girl, solo\nA girl sits by the window.',
      );
      expect(
        units.map((u) => u.text),
        ['artist:foo', 'Blue Archive', '1girl', 'solo', 'A girl sits by the window.'],
      );

      final words = [for (var i = 0; i < 350; i++) 'word$i'];
      final before = '${words.join(' ')}.';
      final afterWords = [...words]..[175] = 'changed175';
      final after = '${afterWords.join(' ')}.';
      final sw = Stopwatch()..start();
      final changed = markChangedWords(diffPrompt(before, after));
      expect(sw.elapsedMilliseconds, lessThan(500));
      expect(changed.added.single, hasLength(1));
      expect(changed.removed.single, hasLength(1));
    });
  });
}

class _StubEndpoints extends CustomEndpointsNotifier {
  _StubEndpoints(this.list);
  final List<CustomEndpoint> list;

  @override
  Future<List<CustomEndpoint>> build() async => list;
}
