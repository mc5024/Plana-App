// 中文 / 拼音联想:输中文或拼音,补全出英文 tag。
//
// 两层:离线词库的中文叫法(译名 + DanbooruSearch 同义词 + 拼音表,编进 tagidx)
// 马上出;在线语义搜索(DanbooruSearch 官方实例,慢了或问不到用后端代理)回来后
// 并进去。在线那路怎么失败都不该让本地的结果消失。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:plana_app/features/editor/data/artist_oc_library.dart';
import 'package:plana_app/features/editor/data/danbooru_search.dart';
import 'package:plana_app/features/editor/data/local_tag_db.dart';
import 'package:plana_app/features/editor/data/semantic_cache_store.dart';
import 'package:plana_app/features/editor/data/suggestions.dart';
import 'package:plana_app/features/editor/data/tag_completion.dart';
import 'package:plana_app/features/editor/data/tag_index.dart';

const _base = 'http://backend.test';
const _hfHost = 'sakizuki-danboorusearch.hf.space';

http.Response _json(Object body, [int code = 200]) => http.Response(
  jsonEncode(body),
  code,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Map<String, Object> _semantic(List<(String, String, int, String)> rows) => {
  'results': [
    for (final (tag, cn, count, cat) in rows)
      {'tag': tag, 'cn_name': cn, 'count': count, 'category': cat},
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // 离线词库从 asset 读

  group('建库口径(小词库)', () {
    const tsv =
        'white_hair\t1000000\t白发\twhitehair\t0\n'
        'grey_hair\t900000\t灰发\tgray_hair\t0\n'
        'cat_ears\t400000\t猫耳\t\t0\n'
        'cat_ear_headphones\t12000\t猫耳耳机\t\t0\n'
        'panda_ears\t3000\t熊猫耳\t\t0\n'
        'highres\t800000\t高分辨率/高清\t\t5\n'
        'twintails\t1200000\t双马尾\t\t0\n'
        'yinfa_artist\t500\t银发 (画师)\t\t1\n'
        'chibi\t300000\tQ版\t\t0\n';
    const zh = 'white_hair\t银发\ngrey_hair\t银灰色头发\n';
    const py =
        '# 注释行\n'
        '白\tbai\n发\tfa\n灰\thui\n猫\tmao\n耳\ter\n机\tji\n熊\txiong\n'
        '高\tgao\n分\tfen\n辨\tbian\n率\tlv,shuai\n清\tqing\n双\tshuang\n'
        '马\tma\n尾\twei\n银\tyin\n色\tse\n头\ttou\n版\tban\n画\thua\n师\tshi\n';
    final idx = TagIndex(
      ByteData.sublistView(
        TagIndexSpec.fromTsv(tsv, zh: zh, pinyin: py).encode(),
      ),
    );
    List<String> tags(List<TagHit> hs) => [for (final h in hs) h.tag];

    test('首段译名完全相同排最前,同义叫法次之,子串垫后', () {
      final cat = idx.searchZh('猫耳');
      expect(tags(cat.lead), ['cat_ears', 'cat_ear_headphones']);
      expect(tags(cat.rest), ['panda_ears']);
      final silver = idx.searchZh('银发');
      // white_hair 的同义叫法「银发」完全相同(4 档)压过画师译名的前缀(3 档)
      expect(tags(silver.lead), ['white_hair', 'yinfa_artist']);
    });

    test('译名的其余几段也认,ASCII 不分大小写', () {
      expect(tags(idx.searchZh('高清').lead), ['highres']);
      expect(tags(idx.searchZh('q版').lead), ['chibi']);
    });

    test('拼音:全拼、首字母、混着打;画师不参与', () {
      expect(tags(idx.searchPinyin('maoer').whole), ['cat_ears']);
      expect(tags(idx.searchPinyin('maoer').prefix), ['cat_ear_headphones']);
      expect(tags(idx.searchPinyin('me').whole), ['cat_ears']);
      expect(tags(idx.searchPinyin('smw').whole), ['twintails']);
      expect(tags(idx.searchPinyin('shuangmaw').whole), ['twintails']);
      // 「银发」是 white_hair 的同义叫法,画师「银发 (画师)」不出
      expect(tags(idx.searchPinyin('yf').whole), ['white_hair']);
      expect(tags(idx.searchPinyin("yin'fa").whole), ['white_hair']);
      expect(tags(idx.searchPinyin('gfbl').whole), ['highres']);
      expect(tags(idx.searchPinyin('qb').whole), ['chibi']);
    });

    test('只认常用读音:率 lv/shuai 都行,拼不上的不出', () {
      expect(tags(idx.searchPinyin('gaofenbianshuai').whole), ['highres']);
      expect(idx.searchPinyin('mr').whole, isEmpty);
      expect(idx.searchPinyin('x').whole, isEmpty, reason: '至少两个字母');
      expect(idx.searchPinyin('1girl').whole, isEmpty, reason: '只认字母');
    });
  });

  group('进包的词库', () {
    final db = LocalTagDb();

    test('银发 → white hair(同义叫法),猫耳 → cat ears 排第一', () async {
      final silver = await db.searchZh('银发');
      expect(silver.lead.map((h) => h.tag), contains('white_hair'));
      final cat = await db.searchZh('猫耳');
      expect(cat.lead.first.tag, 'cat_ears');
      expect(cat.lead.first.zh, '猫耳');
    });

    test('拼音:yinfa → white hair,smw → twintails,nvpu → maid', () async {
      expect(
        (await db.searchPinyin('yinfa')).whole.first.tag,
        'white_hair',
      );
      expect((await db.searchPinyin('smw')).whole.first.tag, 'twintails');
      expect((await db.searchPinyin('nvpu')).whole.first.tag, 'maid');
    });
  });

  group('补全引擎', () {
    late List<String> calls;
    late Map<String, String> hfHeaders;
    late Future<http.Response> Function(http.Request) hf;
    late Future<http.Response> Function(http.Request) backend;

    setUp(() {
      DanbooruSearchApi.resume();
      DanbooruSearchApi.now = DateTime.now;
      calls = [];
      hfHeaders = {};
      hf = (_) async => _json(
        _semantic([
          ('thighhighs', '过膝袜,长筒袜', 1500000, 'General'),
          ('hatsune_miku', '初音未来,VOCALOID', 90000, 'Character'),
        ]),
      );
      backend = (_) async =>
          _json(_semantic([('tube_socks', '筒袜', 300, 'General')]));
    });

    http.Client client() => MockClient((req) async {
      if (req.url.host == _hfHost && req.url.path == '/api/search') {
        calls.add('hf');
        hfHeaders = req.headers;
        return hf(req);
      }
      if (req.url.path.endsWith('/api/tags/search')) {
        calls.add('backend');
        return backend(req);
      }
      calls.add(req.url.path);
      return http.Response('{}', 404);
    });

    TagCompletion make({
      DanbooruSearchConfig? ds = const DanbooruSearchConfig(),
      bool semantic = true,
      SemanticCacheStore? saved,
    }) => TagCompletion(
      baseUrl: _base,
      localDb: LocalTagDb(),
      artistOcLib: const ArtistOcLibrary(),
      semanticSearch: semantic,
      danbooruSearch: ds,
      semanticCache: saved,
      client: client(),
    );

    List<String> texts(List<Suggestion> xs) => [for (final s in xs) s.text];

    test('中文分两批:本地先出,在线回来后并进去;本地字面命中在前、子串在后', () async {
      final batches = await make().watch('长筒袜').toList();
      expect(batches, hasLength(2));
      final local = texts(batches.first.tags);
      expect(local, contains('hiphighs'), reason: '「超长筒袜」本地子串命中');
      expect(local, isNot(contains('thighhighs')));
      final merged = texts(batches.last.tags);
      expect(merged.first, 'thighhighs', reason: '在线结果插在本地子串命中之前');
      expect(merged.indexOf('thighhighs'), lessThan(merged.indexOf('hiphighs')));
      expect(texts(batches.last.characters), contains('hatsune miku'));
      expect(calls, ['hf'], reason: 'DanbooruSearch 及时回了,后端不问');
      expect(
        batches.last.tags.firstWhere((s) => s.text == 'thighhighs').trans,
        '过膝袜',
      );
    });

    test('猫耳:本地完全同名的排第一,译名和热度都在', () async {
      final res = await make().query('猫耳');
      expect(res.tags.first.text, 'cat ears');
      expect(res.tags.first.trans, '猫耳');
      expect(res.tags.first.count, greaterThan(100000));
    });

    test('DanbooruSearch 额度用完:当次回落后端,歇到北京时间零点', () async {
      DanbooruSearchApi.now = () => DateTime.utc(2026, 11, 29, 14, 0); // 北京 22:00
      hf = (_) async =>
          _json({'detail': 'anonymous_daily_quota_exhausted'}, 429);
      final res = await make().query('长筒袜');
      expect(texts(res.tags), contains('tube socks'));
      expect(calls, ['hf', 'backend']);
      expect(DanbooruSearchApi.lastProblem, DanbooruSearchProblem.quota);
      expect(DanbooruSearchApi.pausedUntil, DateTime.utc(2026, 11, 29, 16));

      calls.clear();
      await make().query('银发');
      expect(calls, ['backend'], reason: '歇着的时候不再去撞 429');
    });

    test('Key 被拒:歇着,直接问后端', () async {
      hf = (_) async => _json({'detail': 'invalid_api_key'}, 401);
      await make(ds: const DanbooruSearchConfig(apiKey: 'bad')).query('长筒袜');
      expect(DanbooruSearchApi.lastProblem, DanbooruSearchProblem.keyRejected);
      calls.clear();
      await make().query('银发');
      expect(calls, ['backend']);
    });

    test('DanbooruSearch 慢:过一会儿同时问后端,谁先回用谁', () async {
      final slow = Completer<http.Response>();
      hf = (_) => slow.future;
      final res = await make().query('长筒袜');
      expect(texts(res.tags), contains('tube socks'));
      expect(calls, ['hf', 'backend']);
      slow.complete(_json(_semantic([])));
    });

    test('断网:在线两路都问不成,本地结果照出,不进缓存', () async {
      final tc = TagCompletion(
        baseUrl: _base,
        localDb: LocalTagDb(),
        artistOcLib: const ArtistOcLibrary(),
        danbooruSearch: const DanbooruSearchConfig(),
        client: MockClient(
          (req) async => throw const SocketException('network down'),
        ),
      );
      final res = await tc.query('长筒袜');
      expect(texts(res.tags), contains('hiphighs'));
      expect(DanbooruSearchApi.lastProblem, DanbooruSearchProblem.offline);
    });

    test('关掉在线语义联想:中文只用本地,哪个都不问', () async {
      final res = await make(ds: null, semantic: false).query('猫耳');
      expect(res.tags.first.text, 'cat ears');
      expect(calls, isEmpty);
    });

    test('只走后端代理(不直接问 DanbooruSearch)', () async {
      await make(ds: null).query('长筒袜');
      expect(calls, ['backend']);
    });

    test('请求头:不填 Key 只报 Client,填了带 Bearer 与登记的 Client', () async {
      await make().query('长筒袜');
      expect(hfHeaders['x-danboorusearch-client'], kDanbooruSearchDefaultClient);
      expect(hfHeaders.containsKey('authorization'), isFalse);
      await make(
        ds: const DanbooruSearchConfig(apiKey: 'k-123', client: 'my-plana'),
      ).query('银发');
      expect(hfHeaders['authorization'], 'Bearer k-123');
      expect(hfHeaders['x-danboorusearch-client'], 'my-plana');
    });

    test('拼音:英文凑不满时并进来,按热度混排,冷门画师沉底', () async {
      final res = await make().query('yf');
      final all = [...res.tags, ...res.characters, ...res.works];
      expect(res.tags.first.text, 'white hair');
      expect(all.map((s) => s.text), contains('yf-19'), reason: '英文的照样在');
      expect(calls, isEmpty, reason: '英文 / 拼音不问在线语义搜索');
    });

    test('整句被拆出的单个字(「里」)搜回来的角色 / 作品丢掉', () async {
      hf = (_) async => _json({
        'results': [
          for (final (tag, src, cat) in [
            ('messy_room', '凌乱的房间', 'General'),
            ('1girl', '女孩', 'General'),
            ('riesz', '里', 'Character'),
            ('urasekai_picnic', '里', 'Copyright'),
            ('bedroom', '女孩在凌乱的房间里', 'General'),
          ])
            {
              'tag': tag,
              'cn_name': '',
              'count': 1000,
              'category': cat,
              'source': src,
            },
        ],
      });
      final res = await make().query('女孩在凌乱的房间里');
      final all = [...res.tags, ...res.characters, ...res.works];
      expect(all.map((s) => s.text), containsAll(['messy room', 'bedroom']));
      expect(all.map((s) => s.text), isNot(contains('riesz')));
      expect(all.map((s) => s.text), isNot(contains('urasekai picnic')));
      expect(res.tags.first.natural, isTrue, reason: '整句照旧有翻译那行');
    });

    test('省额度:单个汉字、本地有同名译名的不上网', () async {
      final one = await make().query('银');
      expect(one.isEmpty, isFalse, reason: '本地照出');
      final exact = await make().query('猫耳');
      expect(exact.tags.first.text, 'cat ears');
      expect(calls, isEmpty);
    });

    test('online: false 只给本地的、不进缓存;之后上网那次照常问', () async {
      final tc = make();
      final first = await tc.watch('长筒袜', online: false).toList();
      expect(first, hasLength(1));
      expect(texts(first.single.tags), isNot(contains('thighhighs')));
      expect(calls, isEmpty);
      final res = await tc.query('长筒袜');
      expect(texts(res.tags).first, 'thighhighs');
      expect(calls, ['hf']);
    });

    test('问回来的存到本机:重开(换个引擎)再打同一个词不花额度,没上网也并进来', () async {
      final dir = Directory.systemTemp.createTempSync('sem_cache');
      addTearDown(() => dir.deleteSync(recursive: true));
      final saved = SemanticCacheStore(dir);
      await make(saved: saved).query('长筒袜');
      expect(calls, ['hf']);
      saved.flush();
      await saved.idle;

      final reopened = SemanticCacheStore(dir);
      await reopened.load();
      calls.clear();
      final res = await make(saved: reopened)
          .watch('长筒袜', online: false)
          .last;
      expect(calls, isEmpty);
      expect(texts(res.tags).first, 'thighhighs');
      expect(texts(res.characters), contains('hatsune miku'));
      expect(
        res.tags.firstWhere((s) => s.text == 'thighhighs').trans,
        '过膝袜',
      );
    });

    test('本机存的过了 30 天就作废重问', () async {
      final dir = Directory.systemTemp.createTempSync('sem_cache');
      addTearDown(() => dir.deleteSync(recursive: true));
      final saved = SemanticCacheStore(dir);
      var t = DateTime(2026, 11, 1);
      saved.now = () => t;
      await make(saved: saved).query('长筒袜');
      t = t.add(const Duration(days: 31));
      calls.clear();
      await make(saved: saved).query('长筒袜');
      expect(calls, ['hf']);
    });

    test('记下对方报的剩余额度', () async {
      hf = (_) async => _json({
        ..._semantic([('thighhighs', '过膝袜', 1500000, 'General')]),
        'api_key_notice': 'API Key 限流已启用。本次消耗 3 点，公共试用池今日剩余 9461 点。',
      });
      await make().query('长筒袜');
      expect(DanbooruSearchApi.lastQuota?.remaining, 9461);
      expect(DanbooruSearchApi.lastQuota?.keyed, isFalse);
    });

    test('测试连接:歇着也真问一次;成功报用时、条数、余额,失败说清楚为什么', () async {
      DanbooruSearchApi.now = () => DateTime.utc(2026, 11, 29, 14);
      final api = DanbooruSearchApi(
        const DanbooruSearchConfig(apiKey: 'k'),
        client(),
      );
      hf = (_) async => _json({'detail': 'invalid_api_key'}, 401);
      final bad = await api.check();
      expect(bad.ok, isFalse);
      expect(bad.problem, DanbooruSearchProblem.keyRejected);
      expect(bad.summary, contains('Key 被拒'));
      expect(DanbooruSearchApi.pausedUntil, isNotNull);

      hf = (_) async => _json({
        ..._semantic([('white_hair', '白发,银发', 900000, 'General')]),
        'api_key_notice': '本次消耗 3 点，当前 Key今日剩余 2997 点。',
      });
      final ok = await api.check();
      expect(ok.ok, isTrue);
      expect(ok.results, 1);
      expect(ok.remaining, 2997);
      expect(ok.summary, contains('自己的 Key今日还剩 2997 点'));
      expect(DanbooruSearchApi.pausedUntil, isNull, reason: '问成了就不歇了');

      final down = await DanbooruSearchApi(
        const DanbooruSearchConfig(),
        MockClient((_) async => throw const SocketException('down')),
      ).check();
      expect(down.problem, DanbooruSearchProblem.offline);
      expect(down.summary, startsWith('没连上'));
    });

    test('拼音:常用英文前缀凑满了就只出英文', () async {
      final res = await make().query('me');
      expect(texts(res.tags), isNot(contains('cat ears')));
      expect(texts(res.tags), contains('medium breasts'));
    });
  });

  test('北京时间零点', () {
    expect(
      nextBeijingMidnight(DateTime.utc(2026, 11, 29, 15, 59)),
      DateTime.utc(2026, 11, 29, 16),
    );
    expect(
      nextBeijingMidnight(DateTime.utc(2026, 11, 29, 16, 0)),
      DateTime.utc(2026, 11, 30, 16),
    );
  });
}
