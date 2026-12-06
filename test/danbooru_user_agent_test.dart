import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plana_app/core/app_info.dart';
import 'package:plana_app/core/net/user_agent.dart';
import 'package:plana_app/features/online_gallery/online_gallery_credentials.dart';
import 'package:plana_app/features/online_gallery/online_gallery_models.dart';
import 'package:plana_app/features/online_gallery/online_gallery_service.dart';

/// Danbooru 要求 API 调用方在 UA 里写 `user #<账号 ID>`(论坛 PSA)。
/// 这里钉住:格式对、只发给 donmai.us、ID 来自用户自己的凭据。
void main() {
  setUp(() => DanbooruIdentity.userId = '');
  tearDown(() => DanbooruIdentity.userId = '');

  group('UA 拼法', () {
    test('App 名 + 当前版本 + 源码地址', () {
      expect(
        kPlanaUserAgent,
        'Plana-App-iOS/$kAppVersion (+https://github.com/$kIosReleaseRepo)',
      );
    });

    test('账号 ID 认数字、#数字、user #数字,别的不认', () {
      expect(normalizeDanbooruUserId('508240'), '508240');
      expect(normalizeDanbooruUserId(' #123 '), '123');
      expect(normalizeDanbooruUserId('user #123'), '123');
      expect(normalizeDanbooruUserId('User #0042'), '42');
      expect(normalizeDanbooruUserId('alice'), isNull);
      expect(normalizeDanbooruUserId('0'), isNull);
      expect(normalizeDanbooruUserId('12a'), isNull);
      expect(normalizeDanbooruUserId(''), isNull);
      expect(normalizeDanbooruUserId(null), isNull);
    });

    test('没 ID 时不带 user #;有 ID 时照公告格式接在后面', () {
      expect(danbooruUserAgent(), kPlanaUserAgent);
      DanbooruIdentity.userId = '123';
      expect(danbooruUserAgent(), '$kPlanaUserAgent; user #123');
      expect(danbooruUserAgent('7'), '$kPlanaUserAgent; user #7');
      // 写坏的当没填
      DanbooruIdentity.userId = 'bob';
      expect(DanbooruIdentity.userId, '');
    });

    test('只有 donmai.us 看得到账号 ID', () {
      DanbooruIdentity.userId = '123';
      const withId = '$kPlanaUserAgent; user #123';
      expect(userAgentFor('https://danbooru.donmai.us/posts.json'), withId);
      expect(userAgentFor('https://cdn.donmai.us/180x180/a.jpg'), withId);
      expect(userAgentFor(Uri.https('safebooru.donmai.us', '/')), withId);
      expect(userAgentFor('https://gelbooru.com/index.php'), kPlanaUserAgent);
      expect(userAgentFor('https://safebooru.org/index.php'), kPlanaUserAgent);
      expect(userAgentFor('https://notdonmai.us/'), kPlanaUserAgent);
      expect(userAgentFor('https://aitag.win/api'), kPlanaUserAgent);
      expect(userAgentFor('not a url'), kPlanaUserAgent);
    });
  });

  group('在线画廊请求', () {
    test('Danbooru 接口和图床带 user #,Gelbooru 不带', () async {
      DanbooruIdentity.userId = '42';
      final seen = <http.BaseRequest>[];
      final service = OnlineGalleryService(
        client: MockClient((req) async {
          seen.add(req);
          if (req.url.host == 'cdn.donmai.us') {
            return http.Response.bytes(
              [1, 2, 3],
              200,
              headers: {'content-type': 'image/png'},
            );
          }
          return http.Response('[]', 200);
        }),
      );
      addTearDown(service.dispose);
      for (final source in [
        OnlineGallerySource.danbooru,
        OnlineGallerySource.gelbooru,
      ]) {
        await service.suggestTags(source, 'sil');
      }
      await service.download('https://cdn.donmai.us/original/a.png');
      final ua = {for (final r in seen) r.url.host: r.headers['User-Agent']};
      expect(ua['danbooru.donmai.us'], '$kPlanaUserAgent; user #42');
      expect(ua['cdn.donmai.us'], '$kPlanaUserAgent; user #42');
      expect(ua['gelbooru.com'], kPlanaUserAgent);
    });
  });

  group('凭据里的账号 ID', () {
    test('JSON 来回不丢;存坏的读回来当没有', () {
      const c = OnlineGalleryCredentials(danbooruUserId: '123');
      expect(c.isEmpty, isFalse, reason: '只填 ID 也要存下来');
      expect(
        OnlineGalleryCredentials.fromJson(jsonDecode(jsonEncode(c.toJson()))),
        c,
      );
      expect(
        OnlineGalleryCredentials.fromJson({'danbooruUserId': 'alice'})
            .danbooruUserId,
        '',
      );
    });

    test('问 /profile.json 拿 ID:带 Basic,UA 不带旧 ID', () async {
      DanbooruIdentity.userId = '999';
      http.Request? sent;
      final id = await lookupDanbooruUserId(
        const OnlineGalleryCredentials(
          danbooruLogin: 'alice',
          danbooruApiKey: 'secret',
        ),
        client: MockClient((req) async {
          sent = req;
          return http.Response('{"id":508240}', 200);
        }),
      );
      expect(id, '508240');
      expect(sent!.url.path, '/profile.json');
      expect(
        sent!.headers['Authorization'],
        'Basic ${base64Encode(utf8.encode('alice:secret'))}',
      );
      expect(sent!.headers['User-Agent'], kPlanaUserAgent);
    });

    test('Key 不对 / 匿名回包:拿不到 ID', () async {
      const creds = OnlineGalleryCredentials(
        danbooruLogin: 'alice',
        danbooruApiKey: 'bad',
      );
      expect(
        await lookupDanbooruUserId(
          creds,
          client: MockClient((_) async => http.Response('{}', 401)),
        ),
        isNull,
      );
      expect(
        await lookupDanbooruUserId(
          creds,
          client: MockClient(
            (_) async => http.Response('{"id":null,"name":"Anonymous"}', 200),
          ),
        ),
        isNull,
      );
      // 没填全就不问
      expect(
        await lookupDanbooruUserId(
          const OnlineGalleryCredentials(danbooruLogin: 'alice'),
          client: MockClient((_) async => fail('不该发请求')),
        ),
        isNull,
      );
    });
  });

  group('保存 / 启动时的 ID', () {
    ProviderContainer container(String? Function(OnlineGalleryCredentials) f) {
      final c = ProviderContainer(
        overrides: [
          danbooruUserIdLookupProvider.overrideWithValue(
            (creds) async => f(creds),
          ),
        ],
      );
      addTearDown(c.dispose);
      return c;
    }

    Future<Map<String, dynamic>?> stored() async {
      final raw = await const FlutterSecureStorage().read(
        key: 'online_gallery_credentials_v1',
      );
      return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
    }

    test('填了用户名 + Key:保存时读出账号 ID,手填错的也纠正', () async {
      FlutterSecureStorage.setMockInitialValues({});
      final c = container((_) => '508240');
      await c.read(onlineGalleryCredentialsProvider.future);
      final saved = await c
          .read(onlineGalleryCredentialsProvider.notifier)
          .save(
            const OnlineGalleryCredentials(
              danbooruLogin: 'alice',
              danbooruApiKey: 'secret',
              danbooruUserId: '1',
            ),
          );
      expect(saved.danbooruUserId, '508240');
      expect(DanbooruIdentity.userId, '508240');
      expect((await stored())?['danbooruUserId'], '508240');
    });

    test('只填 ID 不填 Key:照存,不上网问', () async {
      FlutterSecureStorage.setMockInitialValues({});
      final c = container((_) => fail('不该问'));
      await c.read(onlineGalleryCredentialsProvider.future);
      final saved = await c
          .read(onlineGalleryCredentialsProvider.notifier)
          .save(const OnlineGalleryCredentials(danbooruUserId: '123'));
      expect(saved.danbooruUserId, '123');
      expect(DanbooruIdentity.userId, '123');
    });

    test('换了账号又问不到:旧账号的 ID 清掉,不拿旧号自报', () async {
      FlutterSecureStorage.setMockInitialValues({
        'online_gallery_credentials_v1': jsonEncode({
          'danbooruLogin': 'alice',
          'danbooruApiKey': 'k1',
          'danbooruUserId': '111',
        }),
      });
      final c = container((_) => null);
      final before = await c.read(onlineGalleryCredentialsProvider.future);
      expect(DanbooruIdentity.userId, '111');
      final saved = await c
          .read(onlineGalleryCredentialsProvider.notifier)
          .save(
            OnlineGalleryCredentials(
              danbooruLogin: 'bob',
              danbooruApiKey: 'k2',
              danbooruUserId: before.danbooruUserId,
            ),
          );
      expect(saved.danbooruUserId, '');
      expect(DanbooruIdentity.userId, '');
    });

    test('同一账号问不到(断网):ID 原样留着', () async {
      const kept = OnlineGalleryCredentials(
        danbooruLogin: 'alice',
        danbooruApiKey: 'k1',
        danbooruUserId: '111',
      );
      FlutterSecureStorage.setMockInitialValues({
        'online_gallery_credentials_v1': jsonEncode(kept.toJson()),
      });
      final c = container((_) => null);
      await c.read(onlineGalleryCredentialsProvider.future);
      final saved = await c
          .read(onlineGalleryCredentialsProvider.notifier)
          .save(kept);
      expect(saved.danbooruUserId, '111');
    });

    test('老版本只存了用户名 + Key:启动后补问一次并存上', () async {
      FlutterSecureStorage.setMockInitialValues({
        'online_gallery_credentials_v1': jsonEncode({
          'danbooruLogin': 'alice',
          'danbooruApiKey': 'k1',
        }),
      });
      final c = container((_) => '508240');
      final first = await c.read(onlineGalleryCredentialsProvider.future);
      expect(first.danbooruUserId, '');
      // 补问在后台跑:等它落定
      for (var i = 0; i < 20 && DanbooruIdentity.userId.isEmpty; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(DanbooruIdentity.userId, '508240');
      expect(
        c.read(onlineGalleryCredentialsProvider).value?.danbooruUserId,
        '508240',
      );
      expect((await stored())?['danbooruUserId'], '508240');
    });
  });
}
