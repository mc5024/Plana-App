import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plana_app/core/app_info.dart';
import 'package:plana_app/core/net/backend_http.dart';
import 'package:plana_app/features/assistant/image_gen/image_gen_client.dart';
import 'package:plana_app/features/assistant/llm/llm_provider.dart';
import 'package:plana_app/features/assistant/llm/plana_channel_provider.dart';

void main() {
  test('backendHttpClient 只对 /api/ 路径附带 X-App-Version 且不覆盖已有头', () async {
    final seen = <http.Request>[];
    await http.runWithClient(
      () async {
        final c = backendHttpClient();
        try {
          await c.get(Uri.parse('https://b.test/api/user/quota'));
          await c.get(
            Uri.parse('https://b.test/api/app/releases'),
            headers: {kAppVersionHeader: '9.9.9'},
          );
          await c.get(Uri.parse('https://safebooru.org/index.php?page=dapi'));
        } finally {
          c.close();
        }
      },
      () => MockClient((req) async {
        seen.add(req);
        return http.Response('{}', 200);
      }),
    );

    expect(seen, hasLength(3));
    expect(seen[0].headers[kAppVersionHeader], kAppVersion);
    expect(seen[1].headers[kAppVersionHeader], '9.9.9');
    expect(seen[2].headers.containsKey(kAppVersionHeader), isFalse);
  });

  test('PlanaChannelProvider 携带 X-App-Version', () async {
    http.BaseRequest? seen;
    final client = MockClient.streaming((req, _) async {
      seen = req;
      const sse = 'event: final\ndata: {"text":"hi"}\n\n';
      return http.StreamedResponse(
        Stream.value(utf8.encode(sse)),
        200,
        headers: {'content-type': 'text/event-stream'},
      );
    });
    final provider = PlanaChannelProvider(
      baseUrl: 'https://b.test',
      sessionId: 'sid',
      model: 'test-model',
      imageModel: 'nai-v4-5',
    );
    final chunks = await provider
        .chat(
          const LlmRequest(
            system: 'sys',
            messages: [(role: 'user', content: 'hello', images: [])],
          ),
          client: client,
        )
        .toList();

    expect(chunks.map((e) => e.text).join(), 'hi');
    expect(seen?.headers[kAppVersionHeader], kAppVersion);
  });

  test('PlanaImageClient 携带 X-App-Version', () async {
    http.BaseRequest? seen;
    final imgB64 = base64Encode([1, 2, 3, 4]);
    final client = MockClient.streaming((req, _) async {
      seen = req;
      final sse = 'event: final\ndata: {"image":"$imgB64"}\n\n';
      return http.StreamedResponse(
        Stream.value(utf8.encode(sse)),
        200,
        headers: {'content-type': 'text/event-stream'},
      );
    });
    final gen = PlanaImageClient(
      baseUrl: 'https://b.test',
      sessionId: 'sid',
      channel: 'test-ch',
    );
    final bytes = await gen.generate(
      const (prompt: 'cat', images: [], size: '', aspect: ''),
      client: client,
    );

    expect(bytes, [1, 2, 3, 4]);
    expect(seen?.headers[kAppVersionHeader], kAppVersion);
  });
}
