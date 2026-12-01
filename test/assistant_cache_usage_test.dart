// AI 助手的缓存与用量:各家接口报的用量怎么收成一种口径、请求怎么拼才打得中缓存、
// 回复底下那行用量怎么显示。
//
// 缓存打不中的表现是「什么都没坏,只是贵」—— 没有报错、回复照常,只有账单变厚。
// 所以这里把会让前缀变了的几处(系统提示里的尺寸、逐轮滑动的历史窗口、剥掉的提示词
// 代码块)和缓存标记的位置都钉死。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plana_app/features/assistant/assistant_settings.dart'
    show ThinkLevel;
import 'package:plana_app/features/assistant/custom_endpoint.dart';
import 'package:plana_app/features/assistant/domain/agent_event.dart';
import 'package:plana_app/features/assistant/domain/agent_result.dart';
import 'package:plana_app/features/assistant/domain/conversation.dart';
import 'package:plana_app/features/assistant/domain/turn_request.dart';
import 'package:plana_app/features/assistant/domain/usage.dart';
import 'package:plana_app/features/assistant/llm/http_provider.dart';
import 'package:plana_app/features/assistant/llm/llm_provider.dart';
import 'package:plana_app/features/assistant/llm/plana_channel_provider.dart';
import 'package:plana_app/features/assistant/runtime/local_runtime.dart';
import 'package:plana_app/features/assistant/runtime/prompt_assets.dart';
import 'package:plana_app/features/assistant/widgets/usage_line.dart';
import 'package:plana_app/l10n/app_localizations.dart';

CustomEndpoint _ep(AgentApiFormat f, {String model = 'm1'}) => CustomEndpoint(
  id: 'e1',
  name: 'test',
  format: f,
  baseUrl: 'http://api.test/v1',
  apiKey: 'k',
  model: model,
);

String _sse(List<Object> frames) =>
    frames.map((f) => 'data: ${jsonEncode(f)}\n\n').join();

MockClient _client(
  String body, {
  String contentType = 'text/event-stream',
  void Function(String body)? onRequest,
}) => MockClient.streaming((req, bodyStream) async {
  onRequest?.call(utf8.decode(await bodyStream.toBytes()));
  return http.StreamedResponse(
    Stream.value(utf8.encode(body)),
    200,
    headers: {'content-type': contentType},
  );
});

/// 跑一次对话,返回报上来的用量。
Future<TokenUsage?> _usage(
  CustomEndpoint e,
  String body, {
  bool stream = true,
  String contentType = 'text/event-stream',
}) async {
  TokenUsage? got;
  await llmProviderFor(e)
      .chat(
        const LlmRequest(
          system: 'sys',
          messages: [(role: 'user', content: 'hi', images: [])],
        ),
        client: _client(body, contentType: contentType),
        stream: stream,
        timeout: const Duration(seconds: 5),
        onUsage: (u) => got = u,
      )
      .drain<void>();
  return got;
}

LlmMessage _m(String role, String content) =>
    (role: role, content: content, images: const <LlmImage>[]);

/// 记下每一跳的请求,按顺序回预设好的话,并报一份用量。
class _MeteredLlm implements LlmProvider {
  _MeteredLlm(this.replies, this.usages);

  final List<String> replies;
  final List<TokenUsage?> usages;
  final requests = <LlmRequest>[];

  @override
  LlmCapabilities get capabilities =>
      const LlmCapabilities(streaming: false, thinking: false);

  @override
  String? thinkNote(ThinkLevel level) => null;

  @override
  Stream<LlmText> chat(
    LlmRequest request, {
    required http.Client client,
    bool stream = true,
    Duration? timeout,
    void Function(TokenUsage usage)? onUsage,
  }) async* {
    requests.add(request);
    final i = requests.length - 1;
    if (usages[i] case final u?) onUsage?.call(u);
    yield (text: replies[i], reasoning: '');
  }
}

void main() {
  group('用量收成一种口径', () {
    test('OpenAI:prompt_tokens 含缓存,cached_tokens 在 details 里', () {
      final u = TokenUsage.parse({
        'prompt_tokens': 12000,
        'completion_tokens': 640,
        'prompt_tokens_details': {'cached_tokens': 11000},
        'completion_tokens_details': {'reasoning_tokens': 200},
      })!;
      expect(u.input, 12000);
      expect(u.cacheRead, 11000);
      expect(u.fresh, 1000);
      expect(u.output, 640);
      expect(u.reasoning, 200);
      expect(u.hitRate, closeTo(11000 / 12000, 1e-9));
    });

    test('DeepSeek 的 prompt_cache_hit_tokens、Kimi 顶层的 cached_tokens 也认', () {
      expect(
        TokenUsage.parse({
          'prompt_tokens': 5000,
          'completion_tokens': 10,
          'prompt_cache_hit_tokens': 4864,
          'prompt_cache_miss_tokens': 136,
        })!.cacheRead,
        4864,
      );
      expect(
        TokenUsage.parse({
          'prompt_tokens': 5000,
          'completion_tokens': 10,
          'cached_tokens': 4096,
        })!.cacheRead,
        4096,
      );
    });

    test('Claude:input_tokens 不含缓存,三项加起来才是整段输入', () {
      final u = TokenUsage.parse({
        'input_tokens': 120,
        'cache_creation_input_tokens': 800,
        'cache_read_input_tokens': 9000,
        'output_tokens': 300,
      })!;
      expect(u.input, 9920);
      expect(u.cacheRead, 9000);
      expect(u.cacheWrite, 800);
      expect(u.fresh, 120);
    });

    test('中转照 Claude 的口径报 prompt_tokens(不含缓存):加回去', () {
      final u = TokenUsage.parse({
        'prompt_tokens': 120,
        'completion_tokens': 30,
        'prompt_tokens_details': {'cached_tokens': 9000},
      })!;
      expect(u.input, 9120);
      expect(u.cacheRead, 9000);
    });

    test('Responses:input_tokens 含缓存', () {
      final u = TokenUsage.parse({
        'input_tokens': 7000,
        'input_tokens_details': {'cached_tokens': 6400},
        'output_tokens': 90,
        'output_tokens_details': {'reasoning_tokens': 64},
      })!;
      expect(
        (u.input, u.cacheRead, u.output, u.reasoning),
        (7000, 6400, 90, 64),
      );
    });

    test('Gemini:思考不在 candidatesTokenCount 里,输出要加上', () {
      final u = TokenUsage.parse({
        'promptTokenCount': 9000,
        'cachedContentTokenCount': 8192,
        'candidatesTokenCount': 200,
        'thoughtsTokenCount': 300,
        'totalTokenCount': 9500,
      })!;
      expect(
        (u.input, u.cacheRead, u.output, u.reasoning),
        (9000, 8192, 500, 300),
      );
    });

    test('认不出、全是 0、null 都当没报', () {
      expect(TokenUsage.parse(null), isNull);
      expect(TokenUsage.parse('x'), isNull);
      expect(TokenUsage.parse({'prompt_tokens': 0}), isNull);
      expect(TokenUsage.of({'usage': null}), isNull);
    });

    test('一轮合起来、存盘来回一致', () {
      const a = TokenUsage(input: 100, cacheRead: 80, output: 10);
      const b = TokenUsage(
        input: 200,
        cacheWrite: 50,
        output: 20,
        reasoning: 5,
      );
      final t = TurnUsage(requests: [a, null, b], model: 'M', ms: 1234);
      expect(t.total.input, 300);
      expect(t.total.cacheRead, 80);
      expect(t.total.cacheWrite, 50);
      expect(t.reported, isTrue);
      final back = TurnUsage.fromJson(jsonDecode(jsonEncode(t.toJson())))!;
      expect(back.requests, hasLength(3));
      expect(back.requests[1], isNull);
      expect(back.total.toJson(), t.total.toJson());
      expect((back.model, back.ms), ('M', 1234));
      expect(const TurnUsage(requests: [null]).reported, isFalse);
      expect(TurnUsage.fromJson('bad'), isNull);
    });

    test('消息上的用量跟着存盘,老存档没有就是 null', () {
      final m = AssistantMsg(
        id: 'a',
        role: MsgRole.ai,
        text: 'x',
        at: 1,
        usage: const TurnUsage(
          requests: [TokenUsage(input: 10, output: 2)],
          model: 'gpt',
        ),
      );
      final back = AssistantMsg.fromJson(jsonDecode(jsonEncode(m.toJson())));
      expect(back.usage!.total.input, 10);
      expect(back.copyWith(text: 'y').usage, isNotNull);
      expect(
        AssistantMsg.fromJson(const {'id': 'b', 'role': 'ai', 'text': ''})
            .usage,
        isNull,
      );
    });
  });

  group('流里收用量', () {
    test('Claude:开头那帧的输入 + 收尾那帧的输出并成一份', () async {
      final u = await _usage(
        _ep(AgentApiFormat.anthropic),
        _sse([
          {
            'type': 'message_start',
            'message': {
              'usage': {
                'input_tokens': 20,
                'cache_creation_input_tokens': 0,
                'cache_read_input_tokens': 9000,
                'output_tokens': 1,
              },
            },
          },
          {
            'type': 'content_block_delta',
            'delta': {'type': 'text_delta', 'text': '好的'},
          },
          {
            'type': 'message_delta',
            'delta': {'stop_reason': 'end_turn'},
            'usage': {'output_tokens': 321},
          },
        ]),
      );
      expect((u!.input, u.cacheRead, u.output), (9020, 9000, 321));
    });

    test('OpenAI 兼容:最后那帧 choices 是空的,只带用量', () async {
      final u = await _usage(
        _ep(AgentApiFormat.openai),
        _sse([
          {
            'choices': [
              {
                'delta': {'content': '好'},
              },
            ],
            'usage': null,
          },
          {
            'choices': [],
            'usage': {
              'prompt_tokens': 3000,
              'completion_tokens': 5,
              'prompt_tokens_details': {'cached_tokens': 2944},
            },
          },
        ]),
      );
      expect((u!.input, u.cacheRead), (3000, 2944));
    });

    test('Gemini:每帧报累计,取最后的', () async {
      final u = await _usage(
        _ep(AgentApiFormat.google),
        _sse([
          {
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'text': '好'},
                  ],
                },
              },
            ],
            'usageMetadata': {
              'promptTokenCount': 5000,
              'candidatesTokenCount': 1,
            },
          },
          {
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'text': '的'},
                  ],
                },
              },
            ],
            'usageMetadata': {
              'promptTokenCount': 5000,
              'cachedContentTokenCount': 4096,
              'candidatesTokenCount': 9,
            },
          },
        ]),
      );
      expect((u!.input, u.cacheRead, u.output), (5000, 4096, 9));
    });

    test('Responses:收尾那帧 response.usage', () async {
      final u = await _usage(
        CustomEndpoint(
          id: 'e1',
          name: 'test',
          format: AgentApiFormat.openai,
          responses: true,
          baseUrl: 'http://api.test/v1',
          apiKey: 'k',
          model: 'gpt-5',
        ),
        _sse([
          {'type': 'response.output_text.delta', 'delta': '好'},
          {
            'type': 'response.completed',
            'response': {
              'usage': {
                'input_tokens': 4000,
                'input_tokens_details': {'cached_tokens': 3840},
                'output_tokens': 12,
              },
            },
          },
        ]),
      );
      expect((u!.input, u.cacheRead), (4000, 3840));
    });

    test('非流式整包里的 usage', () async {
      final u = await _usage(
        _ep(AgentApiFormat.openai),
        jsonEncode({
          'choices': [
            {
              'message': {'content': '好'},
            },
          ],
          'usage': {'prompt_tokens': 50, 'completion_tokens': 3},
        }),
        stream: false,
        contentType: 'application/json',
      );
      expect((u!.input, u.output), (50, 3));
    });

    test('接口没报就不调 onUsage', () async {
      final u = await _usage(
        _ep(AgentApiFormat.openai),
        _sse([
          {
            'choices': [
              {
                'delta': {'content': '好'},
              },
            ],
          },
        ]),
      );
      expect(u, isNull);
    });

    test('后端渠道把上游的 usage 原样转过来时也认', () async {
      TokenUsage? got;
      final c = MockClient.streaming(
        (req, body) async => http.StreamedResponse(
          Stream.value(
            utf8.encode(
              'event: final\ndata: ${jsonEncode({
                'text': '好',
                'usage': {
                  'prompt_tokens': 900,
                  'completion_tokens': 9,
                  'prompt_tokens_details': {'cached_tokens': 768},
                },
              })}\n\n',
            ),
          ),
          200,
        ),
      );
      await PlanaChannelProvider(
            baseUrl: 'http://b.test',
            sessionId: '',
            model: '',
            imageModel: '',
          )
          .chat(
            const LlmRequest(system: 's', messages: []),
            client: c,
            onUsage: (u) => got = u,
          )
          .drain<void>();
      expect(got!.cacheRead, 768);
    });
  });

  group('OpenAI 格式', () {
    Map<String, dynamic> body(
      List<LlmMessage> msgs, {
      String model = 'gpt-5',
      bool stream = true,
      int stable = 0,
    }) => llmProviderFor(_ep(AgentApiFormat.openai, model: model)).requestBody(
      LlmRequest(system: 'RULES', messages: msgs, stable: stable),
      stream: stream,
    );
    const mark = {'type': 'ephemeral'};

    test('流式时要用量(stream_options),非流式不加', () {
      expect(body([_m('user', 'a')])['stream_options'], {
        'include_usage': true,
      });
      expect(
        body([_m('user', 'a')], stream: false),
        isNot(contains('stream_options')),
      );
    });

    test('不是 Claude 不打缓存标记,字符串照旧是字符串', () {
      final b = body([_m('user', 'a'), _m('assistant', 'b'), _m('user', 'c')]);
      expect(jsonEncode(b), isNot(contains('cache_control')));
      expect((b['messages'] as List).first['content'], 'RULES');
    });

    test('走 OpenAI 格式的 Claude:系统提示和最后两条打标记,不变的那截末尾再一个', () {
      final b = body(
        [
          _m('user', 'u1'),
          _m('assistant', 'a1'),
          _m('user', 'u2'),
          _m('assistant', 'a2 + fence'),
          _m('user', '本轮'),
        ],
        model: 'anthropic/claude-sonnet-4.6',
        stable: 2,
      );
      final m = b['messages'] as List;
      expect(m[0]['content'], [
        {'type': 'text', 'text': 'RULES', 'cache_control': mark},
      ]);
      expect(m[1]['content'], 'u1');
      expect(m[2]['content'], [
        {'type': 'text', 'text': 'a1', 'cache_control': mark},
      ]);
      expect(m[3]['content'], 'u2');
      expect((m[4]['content'] as List).single['cache_control'], mark);
      expect((m[5]['content'] as List).single['cache_control'], mark);
      expect('cache_control'.allMatches(jsonEncode(b)).length, 4);
    });

    test('标记被拒(400 且报错像不认字段):去掉再发一次,和没加之前一样', () {
      final p = llmProviderFor(
        _ep(AgentApiFormat.openai, model: 'claude-sonnet-4-6'),
      );
      final b = p.requestBody(
        LlmRequest(system: 'RULES', messages: [_m('user', 'hi')]),
        stream: true,
      );
      final again = p.retryBody(
        b,
        400,
        '{"error":"Unrecognized request argument supplied: stream_options"}',
      )!;
      expect(again, isNot(contains('stream_options')));
      expect(jsonEncode(again), isNot(contains('cache_control')));
      final m = again['messages'] as List;
      expect(m[0]['content'], 'RULES');
      expect(m[1]['content'], 'hi');
      expect(again['stream'], isTrue);
      // 别的错照常报,不白跑一趟
      expect(p.retryBody(b, 401, 'unsupported'), isNull);
      expect(p.retryBody(b, 400, 'model not found'), isNull);
      // 什么都没加的请求没得可去
      expect(
        p.retryBody({'messages': [], 'stream': false}, 400, 'unsupported'),
        isNull,
      );
    });

    test('带图的消息:标记挂在文字那段,只有图的不挂', () {
      const img = (mime: 'image/png', data: 'QUJD');
      final b = body([
        (role: 'user', content: '照这个画', images: const [img]),
      ], model: 'claude-opus-5');
      final parts = (b['messages'] as List)[1]['content'] as List;
      expect(parts.first['type'], 'image_url');
      expect(parts.first, isNot(contains('cache_control')));
      expect(parts.last['cache_control'], mark);
      final imageOnly = body([
        (role: 'user', content: '', images: const [img]),
      ], model: 'claude-opus-5');
      expect(
        jsonEncode((imageOnly['messages'] as List)[1]),
        isNot(contains('cache_control')),
      );
    });
  });

  group('Claude 原生格式的缓存点', () {
    Map<String, dynamic> body(List<LlmMessage> msgs, {int stable = 0}) =>
        llmProviderFor(_ep(AgentApiFormat.anthropic, model: 'claude-opus-5-5'))
            .requestBody(
              LlmRequest(system: 'RULES', messages: msgs, stable: stable),
              stream: false,
            );

    test('不变的那截末尾多一个点,加上系统提示正好四个', () {
      final b = body([
        _m('user', 'u1'),
        _m('assistant', 'a1'),
        _m('user', 'u2'),
        _m('assistant', 'a2'),
        _m('user', '本轮'),
      ], stable: 2);
      final m = b['messages'] as List;
      expect(m[1]['content'], isA<List>());
      expect(m[2]['content'], 'u2');
      expect('cache_control'.allMatches(jsonEncode(b)).length, 4);
    });

    test('不变的那截和末尾重合时不重复打', () {
      final b = body([
        _m('user', 'u1'),
        _m('assistant', 'a1'),
        _m('user', '本轮'),
      ], stable: 2);
      expect('cache_control'.allMatches(jsonEncode(b)).length, 3);
      expect(
        'cache_control'
            .allMatches(jsonEncode(body([_m('user', 'x')], stable: 0)))
            .length,
        2,
      );
    });
  });

  group('历史窗口与不变的那截', () {
    AssistantMsg user(String id) =>
        AssistantMsg(id: id, role: MsgRole.user, text: 'q$id', at: 0);
    AssistantMsg ai(String id, {bool draw = false}) => AssistantMsg(
      id: id,
      role: MsgRole.ai,
      text: 'a$id',
      at: 0,
      draw: draw ? const DrawProposal(positive: 'p') : null,
    );

    test('窗口一次挪一截:中间几轮开头不动', () {
      List<Map<String, String>> h(int turns) => [
        for (var i = 0; i < turns; i++) ...[
          {'role': 'user', 'content': 'u$i'},
          {'role': 'assistant', 'content': 'a$i'},
        ],
      ];
      String first(int total) =>
          recentTurns(h(total), 20, step: 5).first['content']!;
      expect(first(20), 'u0');
      // 超出一轮就丢够 5 轮,接下来四轮开头都是同一句
      expect([for (var t = 21; t <= 25; t++) first(t)], List.filled(5, 'u5'));
      expect(first(26), 'u10');
      for (var t = 21; t <= 60; t++) {
        final n = recentTurns(h(t), 20, step: 5).length ~/ 2;
        expect(n, inInclusiveRange(16, 20), reason: '$t 轮');
      }
      // 不给 step 时照旧逐轮挪
      expect(recentTurns(h(21), 20).first['content'], 'u1');
      expect(historyWindowStep(20), 5);
      expect(historyWindowStep(4), 1);
    });

    test('不变的那截数到第一条还带着代码块的 AI 回复为止', () {
      final msgs = [
        user('1'),
        ai('1', draw: true),
        user('2'),
        ai('2'),
        user('3'),
        ai('3', draw: true),
        user('4'),
        ai('4', draw: true),
      ];
      final r = replayHistory(msgs, turns: 20);
      expect(r.entries, hasLength(8));
      // a1 的代码块已经剥了(只留最近两个),a3 还带着:从 a3 起以后会变
      expect(r.entries[1]['content'], isNot(contains('nai_draw')));
      expect(r.entries[5]['content'], contains('nai_draw'));
      expect(r.stable, 5);
      // 下一轮又出了一版图:前面那截还是逐字一样
      final next = replayHistory([
        ...msgs,
        user('5'),
        ai('5', draw: true),
      ], turns: 20);
      for (var i = 0; i < r.stable; i++) {
        expect(next.entries[i], r.entries[i]);
      }
    });

    test('一个代码块都没有:整段都不变', () {
      final r = replayHistory([
        user('1'),
        ai('1'),
        user('2'),
        ai('2'),
      ], turns: 20);
      expect(r.stable, 4);
      expect(replayHistory(const [], turns: 20).stable, 0);
    });
  });

  group('跑一轮', () {
    test('尺寸跟着本轮那条走,系统提示不随尺寸变', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      Future<LlmRequest> sent(int w, int h) async {
        final llm = _MeteredLlm(['好的'], [null]);
        await LocalAgentRuntime(provider: llm, tools: const [])
            .run(
              AgentTurnRequest(
                userText: '画个猫',
                imageModel: 'nai_v45_full',
                canvasWidth: w,
                canvasHeight: h,
                stream: false,
              ),
            )
            .drain<void>();
        return llm.requests.single;
      }

      final a = await sent(832, 1216);
      final b = await sent(1216, 832);
      expect(a.system, b.system);
      expect(a.system, isNot(contains('[当前尺寸]')));
      expect(a.messages.last.content, contains('832x1216'));
      expect(b.messages.last.content, contains('1216x832'));
    });

    test('每跳的用量都记下,出错没报的那跳记成 null;不变的那截传给接口', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final llm = _MeteredLlm(
        ['查一下\n```tool_call\n{"name": "nope", "arguments": {}}\n```', '好的'],
        [const TokenUsage(input: 9000, cacheWrite: 8000, output: 40), null],
      );
      AgentResult? result;
      await for (final e in LocalAgentRuntime(provider: llm).run(
        const AgentTurnRequest(
          userText: '画个猫',
          imageModel: 'nai_v45_full',
          history: [
            {'role': 'user', 'content': 'u1'},
            {'role': 'assistant', 'content': 'a1'},
          ],
          historyStable: 2,
          stream: false,
        ),
      )) {
        if (e is AgentDone) result = e.result;
      }
      expect(llm.requests, hasLength(2));
      expect(llm.requests.first.stable, 2);
      expect(result!.usage, hasLength(2));
      expect(result.usage.first!.cacheWrite, 8000);
      expect(result.usage.last, isNull);
    });
  });

  group('回复底下那行', () {
    Future<void> pump(WidgetTester t, TurnUsage u) => t.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: UsageLine(usage: u)),
      ),
    );

    testWidgets('命中了:写命中率、输入输出、用时,点开看每次请求', (t) async {
      await pump(
        t,
        const TurnUsage(
          requests: [
            TokenUsage(input: 9000, cacheRead: 8000, output: 100),
            TokenUsage(input: 9400, cacheRead: 9000, output: 540),
          ],
          model: 'Claude Opus 5.5',
          ms: 12400,
        ),
      );
      expect(find.textContaining('缓存命中 92%'), findsOneWidget);
      expect(find.textContaining('输入 18.4k'), findsOneWidget);
      expect(find.textContaining('输出 640'), findsOneWidget);
      expect(find.textContaining('12.4 秒'), findsOneWidget);
      expect(find.textContaining('Claude Opus 5.5'), findsNothing);
      await t.tap(find.byType(InkWell));
      await t.pumpAndSettle();
      expect(find.textContaining('Claude Opus 5.5'), findsOneWidget);
      expect(find.textContaining('请求 2 次'), findsOneWidget);
      expect(find.textContaining('第 2 次'), findsOneWidget);
      expect(find.textContaining('缓存读取 17k'), findsOneWidget);
    });

    testWidgets('接口没报用量:只写模型和用时,点开说为什么', (t) async {
      await pump(
        t,
        const TurnUsage(requests: [null], model: 'GLM 5.3', ms: 3000),
      );
      expect(find.textContaining('GLM 5.3'), findsOneWidget);
      expect(find.textContaining('3.0 秒'), findsOneWidget);
      expect(find.textContaining('缓存命中'), findsNothing);
      await t.tap(find.byType(InkWell));
      await t.pumpAndSettle();
      expect(find.textContaining('没在回复里报用量'), findsOneWidget);
    });

    test('数字写短', () {
      expect(formatTokens(640), '640');
      expect(formatTokens(1000), '1k');
      expect(formatTokens(18240), '18.2k');
      expect(formatTokens(356000), '356k');
      expect(formatTokens(1250000), '1.3M');
      expect(formatRate(.004), '<1%');
      expect(formatRate(0), '0%');
    });
  });

  test('texts.yaml 的尺寸那句还在(挪到本轮消息里用)', () {
    final texts = PromptTexts.parse(
      File('assets/prompts/texts.yaml').readAsStringSync(),
    );
    expect(
      texts.get('current_size', {'width': '1', 'height': '2', 'tier': 't'}),
      contains('1x2'),
    );
  });
}
