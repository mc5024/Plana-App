import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:plana_app/features/inspiration/codex/codex_community.dart';
import 'package:plana_app/features/inspiration/codex/codex_community_home.dart';
import 'package:plana_app/features/inspiration/codex/codex_models.dart';
import 'package:plana_app/features/inspiration/codex/codex_service.dart';

/// 社区绘集(法典图鉴站的在线投稿广场)只读接入:图片地址三种写法、封面挪前、
/// 逐图留参、下架 / NSFW 不收、画师归一、排序与精选轮换都照原站,钉死。
void main() {
  const day = Duration.millisecondsPerDay;
  final now = DateTime.utc(2026, 12, 5, 12);
  final nowMs = now.millisecondsSinceEpoch;

  Map<String, dynamic> fixture() => {
    'title': '社区绘集',
    'features': {'likes': true},
    'entries': [
      {
        'id': 'a-1',
        'title': '冬天',
        'prompt': 'top prompt, 1.4::artist:min_(120716)::',
        'negative': 'top neg',
        'category': ['构图'],
        'submitter': '用户 #10156',
        'authorUid': 10156,
        'authorAvatar': {
          'kind': 'image',
          'src': '/api/community-avatar/10156?v=abc',
        },
        'model': 'NAI v5',
        'likeCount': 3,
        'firstPublishedAt': nowMs - 2 * day,
        'createdAt': nowMs - 3 * day,
        'coverIndex': 1,
        'perImagePrompts': true,
        'images': [
          {
            'file': 'https://cdn.example/a/1.webp',
            'original': 'https://cdn.example/a/1.orig.png',
            'width': 1216,
            'height': 832,
            'params': {'source': 'NovelAI', 'verified': true},
            'rawTag': 'first image, {artist:Chen_Bin}',
          },
          {
            'file': 'https://cdn.example/a/2.webp',
            'original': 'https://cdn.example/a/2.orig.png',
            'width': 832,
            'height': 1216,
            'rawTag': 'second image, 0.5::artist:chen_bin::',
            'negative': 'second neg',
            'characterPrompts': [
              {'label': 'char1', 'prompt': 'girl, solo', 'negative': ''},
            ],
          },
        ],
      },
      {
        'id': 'b-2',
        'title': 'Sana',
        'prompt': 'blue_hair, artist:ciloranko, year 2025',
        'negative': '',
        'category': ['style'], // 别名 → 画风
        'submitter': '',
        'likeCount': 28,
        'featured': true,
        'featuredAt': nowMs - day,
        'firstPublishedAt': nowMs - 5 * day,
        'coverIndex': 0,
        'images': [
          {
            'file': '/r2/community/protected-img/b-2/1.preview-q80.webp',
            'original': '/r2/community/protected-img/b-2/1.orig.png',
            'width': 832,
            'height': 1216,
            'params': {'source': 'NovelAI', 'verified': false},
          },
        ],
      },
      {
        'id': 42, // 老投稿的数字 id
        'title': '',
        'prompt': 'old, artist:ciloranko',
        'category': '没见过的分类/子类',
        'submitter': 'Enter',
        'authorAvatar': {'kind': 'preset', 'preset': 'accent'},
        'createdAt': nowMs - 30 * day,
        'images': ['old pic.png', 'javascript:alert(1)', '../x.png'],
      },
      {'id': 'gone', 'title': '下架', 'status': 'rejected', 'images': []},
      {'id': 'r18', 'title': 'x', 'nsfw': true, 'images': []},
      {
        'id': 'label',
        'title': 'y',
        'images': [
          {'file': 'https://cdn.example/y.webp', 'label': 'nsfw'},
        ],
      },
      {'id': 'a-1', 'title': '重复 id', 'images': []},
    ],
  };

  late CodexData d;
  setUp(() => d = parseCommunity(fixture()));
  CodexEntry byId(String id) => d.entries.firstWhere((e) => e.id == id);

  group('解析', () {
    test('下架 / NSFW / 重复 id 不收;数字 id 按文本', () {
      expect(d.entries.map((e) => e.id), ['a-1', 'b-2', '42']);
      expect(d.meta.id, communityCodexId);
      expect(d.meta.entryCount, 3);
    });

    test('分类:认得的照用、别名换算、其余归随手分享;树按原站顺序', () {
      expect(byId('a-1').path, ['构图']);
      expect(byId('b-2').path, ['画风']);
      expect(byId('42').path, ['随手分享']);
      expect(d.tree.map((n) => '${n.name}:${n.count}'), [
        '随手分享:1',
        '画风:1',
        '构图:1',
      ]);
    });

    test('图片地址:完整 URL 原样、站内路径挂站点根、裸文件名挂老桶,别的协议丢掉', () {
      expect(
        byId('b-2').image,
        'https://novelai.quicktagcloud.com/r2/community/protected-img/b-2/'
        '1.preview-q80.webp',
      );
      final old = byId('42');
      expect(old.images.map((i) => i.path), [
        'https://pub-a66b6b5ffa0d44a89eb7dd6fa1070b58.r2.dev/images/strings/'
            'old%20pic.png',
      ]);
      expect(old.title, '随手分享'); // 没标题的老投稿
      expect(
        communityMediaUrl('//cdn.example/z.webp'),
        'https://cdn.example/z.webp',
      );
      expect(communityMediaUrl('data:image/png;base64,xx'), '');
      expect(communityMediaUrl(null), '');
    });

    test('codexImageUrl 对绝对地址原样返回(不再拼图床)', () {
      expect(
        codexImageUrl(communityCodexMeta, byId('a-1'), CodexMedia.fallback),
        'https://cdn.example/a/2.webp',
      );
    });

    test('封面挪到第一张,尺寸跟封面走', () {
      final e = byId('a-1');
      expect(e.images.map((i) => i.path), [
        'https://cdn.example/a/2.webp',
        'https://cdn.example/a/1.webp',
      ]);
      expect((e.imageWidth, e.imageHeight), (832, 1216));
      expect(e.original, 'https://cdn.example/a/2.orig.png');
    });

    test('逐图留参:词条本身是封面那张的,翻到哪张用哪张的;缺的项回落投稿顶层', () {
      final e = byId('a-1');
      expect(e.tags, 'second image, 0.5::artist:chen_bin::');
      expect(e.negative, 'second neg');
      expect(e.characters.single.prompt, 'girl, solo');
      final other = e.forImage(1);
      expect(other.tags, 'first image, {artist:Chen_Bin}');
      expect(other.negative, 'top neg'); // 这张没留负面:用顶层
      expect(other.characters, isEmpty); // 顶层也没有角色段
      expect(identical(byId('b-2').forImage(0), byId('b-2')), isTrue);
    });

    test('社区信息:署名、模型、已验证参数、喜欢数、公开时间', () {
      final a = byId('a-1').community!;
      expect(a.author, '用户 #10156');
      expect(a.authorKey, 'uid:10156');
      expect(a.models, ['NAI v5']);
      expect(a.modelBadge, 'V5');
      expect(a.verified, isTrue);
      expect(a.likes, 3);
      expect(a.publishedAt, nowMs - 2 * day);
      final b = byId('b-2').community!;
      expect(b.verified, isFalse); // 参数没验证过
      expect(b.authorKey, ''); // 匿名
      expect(byId('42').community!.authorKey, 'legacy:Enter');
      expect(byId('42').community!.publishedAt, nowMs - 30 * day);
    });
  });

  group('画师', () {
    test('权重、括号、下划线、大小写归一成同一位', () {
      expect(
        communityPromptArtists(
          '0.5::artist:chen_bin::, {artist:Chen Bin}, [[artist:foo_bar]], '
          r'artist:ominaeshi \(takenoko\), 1.2::artist:min_(120716) ::, '
          'artist:sh_(shinh), no artist here',
        ),
        [
          'chen bin',
          'foo bar',
          'ominaeshi (takenoko)',
          'min (120716)',
          'sh (shinh)',
        ],
      );
    });

    test('投稿的画师来自顶层 + 各张图的提示词', () {
      expect(byId('a-1').community!.artists, ['min (120716)', 'chen bin']);
    });
  });

  group('排序与筛选', () {
    List<String> ids(List<CodexEntry> l) => [for (final e in l) e.id];

    test('最新公开:按首次公开时间倒序', () {
      expect(ids(communityArrange(d.entries, CommunitySort.latest)), [
        'a-1',
        'b-2',
        '42',
      ]);
    });

    test('最多喜欢:喜欢数倒序,同数按新', () {
      expect(ids(communityArrange(d.entries, CommunitySort.likes, now: now)), [
        'b-2',
        'a-1',
        '42',
      ]);
    });

    test('本周精选:只留七天内进精选的', () {
      expect(
        ids(communityArrange(d.entries, CommunitySort.featured, now: now)),
        ['b-2'],
      );
      final later = now.add(const Duration(days: 8));
      expect(
        communityArrange(d.entries, CommunitySort.featured, now: later),
        isEmpty,
      );
    });

    test('随机刷图:同一种子顺序固定,不丢条目', () {
      final a = communityArrange(d.entries, CommunitySort.random, seed: 7);
      final b = communityArrange(d.entries, CommunitySort.random, seed: 7);
      expect(ids(a), ids(b));
      expect(ids(a).toSet(), {'a-1', 'b-2', '42'});
    });

    test('今日精选:精选里按天轮换,没有就是 null', () {
      expect(communitySpotlight(d.entries, now)?.id, 'b-2');
      expect(communitySpotlight([byId('a-1')], now), isNull);
    });

    test('搜索:逗号分开的条件都要命中,下划线与空格不分', () {
      expect(communityMatches(byId('a-1'), 'chen bin, 冬天'), isTrue);
      expect(communityMatches(byId('a-1'), 'chen bin，Sana'), isFalse);
      expect(communityMatches(byId('b-2'), 'blue hair'), isTrue);
      expect(communityMatches(byId('42'), 'enter'), isTrue); // 署名也查
      expect(communityMatches(byId('42'), ' , '), isTrue);
    });

    test('筛选:模型 / 画师 / 创作者 / 仅含原图参数,各自单选、组合生效', () {
      bool ok(CommunityFilter f, String id) => f.accepts(byId(id));
      const params = CommunityFilter(paramsOnly: true);
      expect(ok(params, 'a-1'), isTrue);
      expect(ok(params, 'b-2'), isFalse);
      const artist = CommunityFilter(artist: 'ciloranko');
      expect(ok(artist, 'b-2') && ok(artist, '42'), isTrue);
      expect(ok(artist, 'a-1'), isFalse);
      expect(ok(const CommunityFilter(model: 'NAI v5'), 'b-2'), isFalse);
      expect(ok(const CommunityFilter(author: 'legacy:Enter'), '42'), isTrue);
      expect(params.copyWith(artist: 'x').count, 2);
    });

    test('筛选候选按投稿数排、同数按名字', () {
      final artists = communityFacet(d.entries, (c) => c.artists);
      expect(artists.map((a) => '${a.label}:${a.count}'), [
        'ciloranko:2',
        'chen bin:1',
        'min (120716):1',
      ]);
      final creators = communityFacet(
        d.entries,
        (c) => [c.authorKey],
        labelOf: (c, _) => c.author,
      );
      expect(creators.map((c) => c.label), ['Enter', '用户 #10156']);
    });
  });

  group('首页:头像、活跃创作者、顶上两块', () {
    test('头像:图按站点根补全,预设只留名字,没有就空着', () {
      expect(
        byId('a-1').community!.avatar,
        'https://novelai.quicktagcloud.com/api/community-avatar/10156?v=abc',
      );
      expect(byId('a-1').community!.avatarPreset, '');
      expect(byId('42').community!.avatarPreset, 'accent');
      expect(byId('42').community!.avatar, '');
      expect(byId('b-2').community!.avatar, '');
    });

    test('活跃创作者:按投稿数排,匿名不算,带头像', () {
      final more = parseCommunity({
        'entries': [
          for (var i = 0; i < 3; i++)
            {
              'id': 'x$i',
              'title': 't',
              'submitter': 'Lzzy',
              'images': ['a.png'],
            },
          {
            'id': 'y',
            'title': 't',
            'submitter': '除非g',
            'authorUid': 1018,
            'authorAvatar': {'kind': 'image', 'src': '/api/a/1018'},
            'images': ['b.png'],
          },
          {
            'id': 'z',
            'title': 't',
            'submitter': '',
            'images': ['c.png'],
          },
        ],
      });
      final list = communityCreators(more.entries);
      expect(list.map((c) => (c.name, c.count)), [('Lzzy', 3), ('除非g', 1)]);
      expect(list.first.key, 'legacy:Lzzy');
      expect(list.last.key, 'uid:1018');
      expect(list.last.avatar, 'https://novelai.quicktagcloud.com/api/a/1018');
      expect(communityCreators(more.entries, limit: 1), hasLength(1));
    });

    test('顶上两块:三列起并排,两列以下各占一行', () {
      final hero = byId('b-2'); // 832×1216 竖图
      List<(int, double)> at(int cols, {CodexEntry? h, int n = 5}) => [
        for (final l in communityLeads(
          cols,
          hero: h,
          creators: n,
          textScale: 1,
          maxHeroHeight: 2000,
        ))
          (l.span, l.height(300)),
      ];
      // 四列:精选占两列,创作者两列(格子);五列:3 + 2
      expect(at(4, h: hero).map((x) => x.$1), [2, 2]);
      expect(at(5, h: hero).map((x) => x.$1), [3, 2]);
      expect(at(3, h: hero).map((x) => x.$1), [2, 1]);
      // 两列:都占整行,创作者收成一条
      final two = at(2, h: hero);
      expect(two.map((x) => x.$1), [2, 2]);
      expect(two.last.$2, communityCreatorsStripHeight(1));
      // 手机上大图压扁到 1.25;并排时按原比例,这张比 .78 还瘦,按 .78
      expect(two.first.$2, closeTo(300 / 1.25, 1e-9));
      expect(at(4, h: hero).first.$2, closeTo(300 / .78, 1e-9));
      // 没有精选:创作者独占一行;没有创作者:只剩大图
      expect(at(4).map((x) => x.$1), [4]);
      expect(at(4, h: hero, n: 0).map((x) => x.$1), [2]);
      // 大图不高过给的上限
      expect(communityHeroHeight(300, hero, full: false, maxHeight: 200), 200);
    });

    test('创作者格子:最多两行,窄了每行少放几个', () {
      // 390 宽一行 4 个,8 位刚好两行;265 宽一行 2 个,还是两行
      final h1 = communityCreatorsGridHeight(390, 8, 1);
      final h2 = communityCreatorsGridHeight(390, 12, 1);
      expect(h1, h2);
      expect(
        communityCreatorsGridHeight(390, 3, 1),
        communityCreatorsStripHeight(1),
      );
      expect(communityCreatorsGridHeight(265, 8, 1), h1);
    });
  });

  test('收藏快照往返:社区信息、负面、逐图留参都在', () {
    final e = byId('a-1');
    final back = CodexEntry.fromJson(
      jsonDecode(jsonEncode(e.toJson())) as Map<String, dynamic>,
    );
    expect(back.negative, e.negative);
    expect(back.community!.author, '用户 #10156');
    expect(back.community!.likes, 3);
    expect(back.community!.verified, isTrue);
    expect(back.forImage(1).tags, 'first image, {artist:Chen_Bin}');
    expect(back.images.first.original, 'https://cdn.example/a/2.orig.png');
  });

  group('拉取', () {
    test('走 api/community,解析在 isolate 里,记下拉取时刻', () async {
      Uri? asked;
      final svc = CodexService(
        client: MockClient((req) async {
          asked = req.url;
          return http.Response.bytes(
            utf8.encode(jsonEncode(fixture())),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
        cacheDir: Directory.systemTemp.createTempSync('community_test'),
      );
      final data = await svc.fetchCommunity();
      expect(asked.toString(), communityApiUrl);
      expect(data.entries.length, 3);
      expect(data.fetchedAt, isNotNull);
      expect(data.entries.first.community?.models, ['NAI v5']);
    });

    test('拉不到就抛(不回落任何副本:下架的不能被旧数据补回来)', () async {
      final svc = CodexService(
        client: MockClient((_) async => http.Response('nope', 503)),
        cacheDir: Directory.systemTemp.createTempSync('community_test'),
      );
      await expectLater(svc.fetchCommunity(), throwsA(isA<CodexException>()));
    });

    test('回的不是投稿列表 → 格式错', () {
      expect(
        () => communityParsePayload('{"entries": 3}'),
        throwsFormatException,
      );
    });
  });

  test('法典选择:社区绘集补在索引后面,只补一次', () {
    const other = CodexMeta(id: 'x', type: CodexType.codex, title: 'x');
    final books = codexBooksOf([other, communityCodexMeta]);
    expect(books.map((m) => m.id), ['x', communityCodexId]);
  });
}
