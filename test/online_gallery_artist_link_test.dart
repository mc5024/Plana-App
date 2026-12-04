// 在线画廊粘贴作者主页(Pixiv 用户页、X 账号页 …):先认出是主页、规范成
// 画师库认的写法,再去 Danbooru 画师库换成画师标签按标签搜;画师库没收录时
// 有退路的站按出处通配,Pixiv 没有退路就不搜,提示条和空状态给出说明。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/features/editor/data/tag_translation_service.dart';
import 'package:plana_app/features/online_gallery/online_gallery_models.dart';
import 'package:plana_app/features/online_gallery/online_gallery_page.dart';
import 'package:plana_app/features/online_gallery/online_gallery_service.dart';
import 'package:plana_app/features/online_gallery/online_gallery_source_lookup.dart';

const _pixivUser = 'https://www.pixiv.net/users/13490180';

const _post =
    '[{"id":8001,"rating":"g","tag_string":"1girl aramedraw",'
    '"tag_string_artist":"aramedraw",'
    '"large_file_url":"https://cdn.donmai.us/a.jpg",'
    '"source":"https://i.pximg.net/img-original/img/x/1_p0.png"}]';

const _artist =
    '[{"name":"aramedraw","other_names":["あらめ"],"is_banned":false}]';

/// 记下每个请求;画师库按 [artists] 回,帖子第一页回一张。
class _Danbooru {
  _Danbooru({this.artists = _artist});

  final String artists;
  final requests = <Uri>[];

  Iterable<Uri> get artistRequests =>
      requests.where((u) => u.path == '/artists.json');
  Iterable<Uri> get postRequests =>
      requests.where((u) => u.path == '/posts.json');

  MockClient get _client => MockClient((req) async {
    requests.add(req.url);
    final tags = req.url.queryParameters['tags'] ?? '';
    final body = req.url.path == '/artists.json'
        ? artists
        // 打开页面时的空搜索、别的站、第二页都不给图
        : req.url.path == '/posts.json' &&
              tags.trim().isNotEmpty &&
              req.url.queryParameters['page'] == '1'
        ? _post
        : '[]';
    return http.Response.bytes(utf8.encode(body), 200);
  });

  OnlineGalleryService service() => OnlineGalleryService(client: _client);

  /// 界面测试用:卡片不带图,免得网络图的加载动画让 pumpAndSettle 等不完。
  OnlineGalleryService uiService() => _NoImages(_client);
}

class _NoImages extends OnlineGalleryService {
  _NoImages(http.Client client) : super(client: client);

  @override
  Future<OnlineGalleryPageResult> fetch(
    OnlineGallerySource source, {
    required OnlineGalleryFeed feed,
    required String query,
    required int page,
    required Set<String> ratings,
    required Set<String> blacklist,
    String rankingPeriod = 'day',
    int dateDays = 0,
  }) async {
    final result = await super.fetch(
      source,
      feed: feed,
      query: query,
      page: page,
      ratings: ratings,
      blacklist: blacklist,
      rankingPeriod: rankingPeriod,
      dateDays: dateDays,
    );
    return OnlineGalleryPageResult(
      items: [
        for (final item in result.items)
          OnlineGalleryItem(
            id: item.id,
            source: item.source,
            previewUrl: '',
            imageUrl: '',
            width: 800,
            height: 1200,
          ),
      ],
      hasMore: result.hasMore,
    );
  }
}

void main() {
  group('认出作者主页', () {
    test('Pixiv 用户页的各种写法都规范成 www.pixiv.net/users/<ID>', () {
      for (final url in [
        _pixivUser,
        'https://www.pixiv.net/en/users/13490180',
        'https://www.pixiv.net/zh-tw/users/13490180/illustrations',
        'https://www.pixiv.net/users/13490180/artworks',
        'https://www.pixiv.net/users/13490180/manga?p=2',
        'https://www.pixiv.net/users/13490180?utm_source=share',
        'pixiv.net/users/13490180',
        'https://www.pixiv.net/u/13490180',
        'https://www.pixiv.net/member.php?id=13490180',
        'https://www.pixiv.net/member_illust.php?id=13490180',
        'https://touch.pixiv.net/member.php?id=13490180',
        'https://www.pixiv.net/fanbox/creator/13490180',
      ]) {
        final lookup = gallerySourceLookup(url);
        expect(lookup?.profileUrl, _pixivUser, reason: url);
        expect(lookup?.site, 'Pixiv', reason: url);
        expect(lookup?.ref, '13490180', reason: url);
        // 帖子出处里没有用户 ID,画师库里没有就没有退路
        expect(lookup?.term, isNull, reason: url);
      }
      expect(
        gallerySourceLookup('https://pixiv.me/aramedraw')?.profileUrl,
        'https://pixiv.me/aramedraw',
      );
      expect(
        gallerySourceLookup('https://www.pixiv.net/stacc/aramedraw')
            ?.profileUrl,
        'https://www.pixiv.net/stacc/aramedraw',
      );
    });

    test('作品链接照旧按作品 ID 查,不当主页', () {
      for (final url in [
        'https://www.pixiv.net/artworks/122778833',
        'https://www.pixiv.net/zh-tw/artworks/122778833',
        'https://www.pixiv.net/member_illust.php?mode=medium&illust_id=122778833&id=13490180',
      ]) {
        final lookup = gallerySourceLookup(url);
        expect(lookup?.isProfile, isFalse, reason: url);
        expect(lookup?.term, 'pixiv:122778833', reason: url);
      }
    });

    test('X 账号页:带页签、i/user 写法;画师库没有时按推文出处通配', () {
      for (final url in [
        'https://x.com/ArameDraw',
        'https://twitter.com/ArameDraw/media',
        'https://mobile.twitter.com/ArameDraw/',
        'x.com/ArameDraw?s=21',
      ]) {
        final lookup = gallerySourceLookup(url);
        expect(lookup?.profileUrl, 'https://x.com/ArameDraw', reason: url);
        expect(lookup?.ref, '@ArameDraw', reason: url);
        expect(lookup?.term, 'source:*.com/ArameDraw/status/*', reason: url);
      }
      expect(
        gallerySourceLookup('https://x.com/i/user/1419597578866335744')
            ?.profileUrl,
        'https://x.com/i/user/1419597578866335744',
      );
      // 推文仍是出处;x.com 自己的页面不是账号
      expect(
        gallerySourceLookup('https://x.com/a/status/1')?.isProfile,
        isFalse,
      );
      for (final url in ['https://x.com/home', 'https://x.com/explore']) {
        expect(gallerySourceLookup(url)?.isProfile ?? false, isFalse);
      }
    });

    test('Fanbox / ArtStation / Bluesky / Skeb / B 站空间', () {
      String? profile(String url) => gallerySourceLookup(url)?.profileUrl;
      expect(
        profile('https://aramedraw.fanbox.cc/'),
        'https://aramedraw.fanbox.cc',
      );
      expect(
        profile('https://www.fanbox.cc/@aramedraw'),
        'https://aramedraw.fanbox.cc',
      );
      expect(
        profile('https://www.artstation.com/wlop'),
        'https://www.artstation.com/wlop',
      );
      expect(
        profile('https://wlop.artstation.com/'),
        'https://www.artstation.com/wlop',
      );
      expect(
        profile('https://bsky.app/profile/raicanenoburu.bsky.social'),
        'https://bsky.app/profile/raicanenoburu.bsky.social',
      );
      expect(
        profile('https://skeb.jp/@ArameDraw'),
        'https://skeb.jp/@ArameDraw',
      );
      for (final url in [
        'https://space.bilibili.com/26633150',
        'https://space.bilibili.com/26633150/dynamic',
        'https://space.bilibili.com/zh-Hans/26633150',
        'https://m.bilibili.com/space/26633150',
      ]) {
        expect(
          profile(url),
          'https://space.bilibili.com/26633150',
          reason: url,
        );
      }
      // 这些不是主页
      for (final url in [
        'https://www.fanbox.cc/@muk-monsieur/posts/12978885',
        'https://downloads.fanbox.cc/images/post/1/a.jpeg',
        'https://www.artstation.com/artwork/elLLaP',
        'https://cdna.artstation.com/p/assets/images/images/1/large/a.jpg',
        'https://bsky.app/profile/a.bsky.social/post/3n37rp73b5k26',
        'https://skeb.jp/@ArameDraw/works/3',
        'https://t.bilibili.com/1275027613815930885',
      ]) {
        expect(
          gallerySourceLookup(url)?.isProfile ?? false,
          isFalse,
          reason: url,
        );
      }
      // 别的站画师库里没有时,照旧整段通配(与没认出主页时一样)
      expect(
        gallerySourceLookup('https://space.bilibili.com/26633150')?.term,
        'source:*space.bilibili.com/26633150*',
      );
    });

    test('查询改写:主页换成画师标签,其余照旧;没画师没退路返回 null', () {
      const match = GalleryArtistMatch(name: 'aramedraw');
      expect(
        rewriteGallerySourceQuery(
          'solo  https://www.pixiv.net/en/users/13490180 ',
          artists: {_pixivUser: match},
        ),
        'solo aramedraw',
      );
      expect(rewriteGallerySourceQuery('solo $_pixivUser'), isNull);
      expect(
        rewriteGallerySourceQuery('https://x.com/ArameDraw'),
        'source:*.com/ArameDraw/status/*',
      );
      expect(
        galleryProfileUrlsIn(
          '$_pixivUser https://www.pixiv.net/u/13490180 https://x.com/a',
        ),
        [_pixivUser, 'https://x.com/a'],
      );
    });
  });

  group('Danbooru 按画师搜', () {
    Future<OnlineGalleryPageResult> fetch(
      OnlineGalleryService service,
      String query, {
      int page = 1,
    }) => service.fetch(
      OnlineGallerySource.danbooru,
      feed: OnlineGalleryFeed.search,
      query: query,
      page: page,
      ratings: const {'g', 's', 'q', 'e'},
      blacklist: const {},
    );

    test('粘贴 Pixiv 用户页:先问画师库,再按画师标签搜;翻页不再问', () async {
      final site = _Danbooru();
      final service = site.service();
      addTearDown(service.dispose);

      final result = await fetch(
        service,
        'https://www.pixiv.net/en/users/13490180/artworks',
      );
      expect(result.items.single.id, '8001');
      final ask = site.artistRequests.single;
      expect(ask.host, 'danbooru.donmai.us');
      expect(ask.queryParameters['search[url_matches]'], _pixivUser);
      expect(site.postRequests.single.queryParameters['tags'], 'aramedraw');

      await fetch(service, _pixivUser, page: 2);
      expect(site.artistRequests, hasLength(1));
      expect(site.postRequests.last.queryParameters['tags'], 'aramedraw');
      expect(
        await service.findArtist(_pixivUser),
        isA<GalleryArtistMatch>()
            .having((a) => a.name, 'name', 'aramedraw')
            .having((a) => a.otherNames, 'otherNames', ['あらめ']),
      );
    });

    test('画师库没收录的 Pixiv 用户:不去搜帖子,直接空', () async {
      final site = _Danbooru(artists: '[]');
      final service = site.service();
      addTearDown(service.dispose);

      final result = await fetch(service, _pixivUser);
      expect(result.items, isEmpty);
      expect(result.hasMore, isFalse);
      expect(site.postRequests, isEmpty);
    });

    test('画师库没收录的 X 账号:退回按推文出处通配', () async {
      final site = _Danbooru(artists: '[]');
      final service = site.service();
      addTearDown(service.dispose);

      await fetch(service, 'https://x.com/ArameDraw');
      expect(
        site.postRequests.single.queryParameters['tags'],
        'source:*.com/ArameDraw/status/*',
      );
    });

    test('画师库请求失败:报错,下次重新问', () async {
      var fail = true;
      final asked = <Uri>[];
      final service = OnlineGalleryService(
        client: MockClient((req) async {
          asked.add(req.url);
          if (req.url.path == '/artists.json' && fail) {
            return http.Response('busy', 503);
          }
          final body = req.url.path == '/artists.json' ? _artist : _post;
          return http.Response.bytes(utf8.encode(body), 200);
        }),
      );
      addTearDown(service.dispose);

      await expectLater(fetch(service, _pixivUser), throwsA(anything));
      fail = false;
      final result = await fetch(service, _pixivUser);
      expect(result.items, hasLength(1));
      expect(asked.where((u) => u.path == '/artists.json'), hasLength(2));
    });
  });

  group('界面', () {
    Future<ProviderContainer> pumpPage(
      WidgetTester tester,
      OnlineGalleryService service,
    ) async {
      final container = ProviderContainer(
        overrides: [
          tagTranslationServiceProvider.overrideWith((ref) {
            final s = TagTranslationService(enabled: false, baseUrl: '');
            ref.onDispose(s.dispose);
            return s;
          }),
          appStoresProvider.overrideWithValue(AppStores.ephemeral()),
          onlineGalleryServiceProvider.overrideWithValue(service),
        ],
      );
      addTearDown(container.dispose);
      await tester.binding.setSurfaceSize(const Size(430, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: OnlineGalleryPage()),
        ),
      );
      await tester.pumpAndSettle();
      return container;
    }

    Future<void> search(WidgetTester tester, String text) async {
      await tester.enterText(find.byType(TextField), text);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
    }

    String barText(WidgetTester tester) => tester
        .widget<Text>(
          find.byKey(const ValueKey('online-gallery-source-lookup-ref')),
        )
        .textSpan!
        .toPlainText();

    testWidgets('粘贴作者主页:提示条写「按画师查」和画师标签', (tester) async {
      final site = _Danbooru();
      final service = site.uiService();
      addTearDown(service.dispose);
      await pumpPage(tester, service);

      await search(tester, _pixivUser);
      expect(find.text('按画师查'), findsOneWidget);
      expect(barText(tester), 'Pixiv 13490180  ·  aramedraw(あらめ)');
      expect(find.text('1 张'), findsOneWidget);
      expect(site.postRequests.last.queryParameters['tags'], 'aramedraw');
      expect(tester.takeException(), isNull);
    });

    testWidgets('画师库没收录:空状态给「打开Pixiv主页」', (tester) async {
      final site = _Danbooru(artists: '[]');
      final service = site.uiService();
      addTearDown(service.dispose);
      await pumpPage(tester, service);

      await search(tester, 'https://www.pixiv.net/users/1');
      expect(find.text('没收录'), findsOneWidget);
      expect(find.text('Danbooru 还没收录这位画师'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('online-gallery-open-profile')),
        findsOneWidget,
      );
      expect(find.text('打开Pixiv主页'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('在 Gelbooru 上粘贴主页:提示条给「到 Danbooru 查」', (tester) async {
      final site = _Danbooru();
      final service = site.uiService();
      addTearDown(service.dispose);
      final c = await pumpPage(tester, service);
      c
          .read(onlineGalleryProvider.notifier)
          .setSource(OnlineGallerySource.gelbooru);
      c.read(onlineGalleryProvider.notifier).setQuery(_pixivUser);
      // Gelbooru 这边不搜,只看提示条
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('作者主页'), findsOneWidget);
      await tester.tap(find.text('到 Danbooru 查'));
      await tester.pumpAndSettle();
      expect(
        c.read(onlineGalleryProvider).source,
        OnlineGallerySource.danbooru,
      );
      expect(find.text('按画师查'), findsOneWidget);
      expect(site.postRequests.last.queryParameters['tags'], 'aramedraw');
    });
  });
}
