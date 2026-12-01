// Gemini 格式接口的安全设置:四类过滤默认全关、对话和出图都带上、
// 被老模型 / 中转拒掉时换一份重发,以及接口表单里的滑杆。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/features/assistant/custom_endpoint.dart';
import 'package:plana_app/features/assistant/domain/agent_event.dart';
import 'package:plana_app/features/assistant/endpoints_page.dart';
import 'package:plana_app/features/assistant/image_gen/image_gen_client.dart';
import 'package:plana_app/features/assistant/llm/gemini_provider.dart';
import 'package:plana_app/features/assistant/llm/http_provider.dart';
import 'package:plana_app/features/assistant/llm/llm_provider.dart';

const _gemini = CustomEndpoint(
  id: 'g',
  name: '',
  format: AgentApiFormat.google,
  baseUrl: 'https://gem.test/v1beta',
  apiKey: 'gk',
  model: 'gemini-2.0-flash',
  models: ['gemini-2.0-flash'],
  imageModels: ['gemini-image'],
);

const _allOff = [
  {'category': 'HARM_CATEGORY_HARASSMENT', 'threshold': 'OFF'},
  {'category': 'HARM_CATEGORY_HATE_SPEECH', 'threshold': 'OFF'},
  {'category': 'HARM_CATEGORY_SEXUALLY_EXPLICIT', 'threshold': 'OFF'},
  {'category': 'HARM_CATEGORY_DANGEROUS_CONTENT', 'threshold': 'OFF'},
];

const _request = LlmRequest(
  system: 'sys',
  messages: [(role: 'user', content: '你好', images: [])],
);

/// 老模型不认 OFF 时 Google 回的那种 400。
final _offRejected = jsonEncode({
  'error': {
    'code': 400,
    'message':
        "Invalid value at 'safety_settings[0].threshold' "
        '(type.googleapis.com/google.ai.generativelanguage.v1beta.HarmBlockThreshold), "OFF"',
    'status': 'INVALID_ARGUMENT',
  },
});

final _okReply = jsonEncode({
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

void main() {
  group('存档', () {
    test('默认四类全关,存档里不写', () {
      expect(_gemini.safetyDefault, isTrue);
      expect(_gemini.geminiSafetySettings, _allOff);
      expect(_gemini.toJson().containsKey('safety'), isFalse);
    });

    test('改过的几类来回一趟不丢,关闭的不存', () {
      final e = _gemini.copyWith(
        safety: {
          GeminiHarm.hate: GeminiBlock.some,
          GeminiHarm.dangerous: GeminiBlock.most,
        },
      );
      expect(e.toJson()['safety'], {'hate': 'some', 'dangerous': 'most'});
      final back = CustomEndpoint.fromJson(jsonDecode(jsonEncode(e.toJson())))!;
      expect(back.safetyOf(GeminiHarm.hate), GeminiBlock.some);
      expect(back.safetyOf(GeminiHarm.dangerous), GeminiBlock.most);
      expect(back.safetyOf(GeminiHarm.harassment), GeminiBlock.off);
      expect(back.geminiSafetySettings[1], {
        'category': 'HARM_CATEGORY_HATE_SPEECH',
        'threshold': 'BLOCK_MEDIUM_AND_ABOVE',
      });
    });

    test('认不出的值跳过;别的格式不读也不写', () {
      final odd = CustomEndpoint.fromJson({
        'id': 'x',
        'format': 'google',
        'safety': {'hate': 'wat', 'nope': 'few', 'sexual': 'few'},
      })!;
      expect(odd.safety, {GeminiHarm.sexual: GeminiBlock.few});

      final openai = CustomEndpoint.fromJson({
        'id': 'y',
        'format': 'openai',
        'safety': {'hate': 'most'},
      })!;
      expect(openai.safety, isEmpty);
      expect(
        openai
            .copyWith(safety: {GeminiHarm.hate: GeminiBlock.most})
            .toJson()
            .containsKey('safety'),
        isFalse,
      );
    });
  });

  group('请求体', () {
    test('对话请求带上四类;改过的按档位发', () {
      final body = llmProviderFor(_gemini).requestBody(_request, stream: true);
      expect(body['safetySettings'], _allOff);

      final strict = llmProviderFor(
        _gemini.copyWith(safety: {GeminiHarm.harassment: GeminiBlock.few}),
      ).requestBody(_request, stream: true);
      expect((strict['safetySettings'] as List).first, {
        'category': 'HARM_CATEGORY_HARASSMENT',
        'threshold': 'BLOCK_ONLY_HIGH',
      });
    });

    test('拒掉时:有 OFF 的换成 BLOCK_NONE,没有的整段去掉,别的错不管', () {
      final body = {'contents': [], 'safetySettings': _allOff};
      final again = geminiSafetyRetry(body, 400, _offRejected)!;
      expect(again['contents'], isEmpty);
      expect([
        for (final s in again['safetySettings'] as List) s['threshold'],
      ], everyElement('BLOCK_NONE'));

      final noOff = {
        'contents': [],
        'safetySettings': [
          {
            'category': 'HARM_CATEGORY_HARASSMENT',
            'threshold': 'BLOCK_ONLY_HIGH',
          },
        ],
      };
      expect(
        geminiSafetyRetry(
          noOff,
          400,
          _offRejected,
        )!.containsKey('safetySettings'),
        isFalse,
      );

      expect(geminiSafetyRetry(body, 400, 'API key not valid'), isNull);
      expect(geminiSafetyRetry(body, 500, _offRejected), isNull);
      expect(geminiSafetyRetry({'contents': []}, 400, _offRejected), isNull);
    });

    test('对话:OFF 被拒后换 BLOCK_NONE 重发一次', () async {
      final bodies = <Map>[];
      final mock = MockClient((req) async {
        bodies.add(jsonDecode(req.body) as Map);
        return bodies.length == 1
            ? http.Response(_offRejected, 400)
            : http.Response(
                _okReply,
                200,
                headers: {'content-type': 'application/json'},
              );
      });
      final reply = await llmProviderFor(_gemini)
          .chat(_request, client: mock, stream: false)
          .last;
      expect(reply.text, 'OK');
      expect(bodies, hasLength(2));
      expect((bodies[0]['safetySettings'] as List).first['threshold'], 'OFF');
      expect(
        (bodies[1]['safetySettings'] as List).first['threshold'],
        'BLOCK_NONE',
      );
    });

    test('出图:请求带上四类,OFF 被拒后同样重发一次', () async {
      final png = base64Encode([0x89, 0x50, 0x4E, 0x47]);
      final bodies = <Map>[];
      final mock = MockClient((req) async {
        bodies.add(jsonDecode(req.body) as Map);
        if (bodies.length == 1) return http.Response(_offRejected, 400);
        return http.Response(
          jsonEncode({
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
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final bytes = await GeminiImageClient(_gemini, 'gemini-image').generate((
        prompt: '画猫',
        images: const [],
        size: '',
        aspect: '',
      ), client: mock);
      expect(bytes.first, 0x89);
      expect(bodies.first['safetySettings'], _allOff);
      expect(
        (bodies.last['safetySettings'] as List).first['threshold'],
        'BLOCK_NONE',
      );

      // 别的 400 照常报错,不重发
      var calls = 0;
      final other = MockClient((_) async {
        calls++;
        return http.Response('{"error":{"message":"API key not valid"}}', 400);
      });
      await expectLater(
        GeminiImageClient(_gemini, 'gemini-image').generate((
          prompt: '画猫',
          images: const [],
          size: '',
          aspect: '',
        ), client: other),
        throwsA(isA<AgentFailure>()),
      );
      expect(calls, 1);
    });
  });

  group('接口表单', () {
    Future<void> open(WidgetTester tester, CustomEndpoint e) async {
      tester.view.physicalSize = const Size(420, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      FlutterSecureStorage.setMockInitialValues({
        'assistant_endpoints': jsonEncode([e.toJson()]),
      });
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: EndpointsPage(editId: e.id),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('Gemini 格式才有安全设置,收着时写「全部关闭」', (tester) async {
      await open(tester, _gemini);
      expect(find.text('安全设置'), findsOneWidget);
      expect(find.text('全部关闭'), findsOneWidget);
      expect(find.byType(Slider), findsNothing);

      // 换成 OpenAI 格式就没了
      await tester.tap(find.text('OpenAI').last);
      await tester.pumpAndSettle();
      expect(find.text('安全设置'), findsNothing);
    });

    testWidgets('拖滑杆改档位,保存进存档;恢复默认回到全关', (tester) async {
      await open(tester, _gemini);
      await tester.tap(find.text('安全设置'));
      await tester.pumpAndSettle();
      expect(find.byType(Slider), findsNWidgets(4));
      expect(find.text('关闭'), findsNWidgets(4));
      final reset = find.widgetWithText(TextButton, '恢复默认');
      expect(tester.widget<TextButton>(reset).onPressed, isNull);

      // 第二根(仇恨言论)拖到最右:大量拦截
      final hate = find.byType(Slider).at(1);
      final box = tester.getRect(hate);
      await tester.tapAt(Offset(box.right - 12, box.center.dy));
      await tester.pumpAndSettle();
      expect(find.text('大量拦截'), findsOneWidget);
      expect(tester.widget<TextButton>(reset).onPressed, isNotNull);

      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      final saved = jsonDecode(
        (await const FlutterSecureStorage().read(key: 'assistant_endpoints'))!,
      );
      expect((saved as List).single['safety'], {'hate': 'most'});
    });

    testWidgets('恢复默认把改过的几类都打回关闭', (tester) async {
      await open(
        tester,
        _gemini.copyWith(
          safety: {
            GeminiHarm.sexual: GeminiBlock.few,
            GeminiHarm.hate: GeminiBlock.some,
          },
        ),
      );
      expect(find.text('2 项在拦'), findsOneWidget);
      await tester.tap(find.text('安全设置'));
      await tester.pumpAndSettle();
      expect(find.text('少量拦截'), findsOneWidget);
      expect(find.text('部分拦截'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '恢复默认'));
      await tester.pumpAndSettle();
      expect(find.text('关闭'), findsNWidgets(4));
    });
  });
}
