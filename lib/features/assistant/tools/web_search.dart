/// 联网搜索 / 读网页:给模型查它不知道的新角色、新作品、新梗,以及用户贴过来的链接。
///
/// 搜索源分三类:免密钥(DuckDuckGo、维基百科)、自带 API Key(Brave、Tavily、Exa、
/// Serper、SerpApi、Jina、Perplexity、博查、智谱)、自建(SearXNG)。选的那家没配好或
/// 出错时,依次退到 DuckDuckGo、维基百科,并在结果里告诉模型换过源。
/// 配置存在加密存储里,见 [webSearchConfigProvider];每家的 Key 分开存,换来换去不丢。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show InternetAddress, InternetAddressType;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import '../../../core/auth/secure_storage.dart';

/// 搜到的一条。
typedef WebHit = ({String title, String url, String snippet});

/// 一次搜索的结果:真正出结果的是哪家,换过源时 [note] 说明原因。
typedef WebSearchResult = ({
  List<WebHit> hits,
  WebSearchProvider source,
  String note,
});

/// 搜索源怎么接入。
enum WebSearchKind { free, key, selfHosted }

/// 搜索源。[signup] 是去哪儿申请 Key。
enum WebSearchProvider {
  duckduckgo('DuckDuckGo', WebSearchKind.free),
  wikipedia('Wikipedia', WebSearchKind.free),
  brave('Brave', WebSearchKind.key, 'https://brave.com/search/api/'),
  tavily('Tavily', WebSearchKind.key, 'https://tavily.com'),
  exa('Exa', WebSearchKind.key, 'https://exa.ai'),
  serper('Serper', WebSearchKind.key, 'https://serper.dev'),
  serpapi('SerpApi', WebSearchKind.key, 'https://serpapi.com'),
  jina('Jina', WebSearchKind.key, 'https://jina.ai'),
  perplexity('Perplexity', WebSearchKind.key, 'https://docs.perplexity.ai'),
  bocha('博查', WebSearchKind.key, 'https://open.bochaai.com'),
  zhipu('智谱', WebSearchKind.key, 'https://open.bigmodel.cn'),
  searxng('SearXNG', WebSearchKind.selfHosted);

  const WebSearchProvider(this.label, this.kind, [this.signup]);

  final String label;
  final WebSearchKind kind;
  final String? signup;

  /// 要 API Key。
  bool get needsKey => kind == WebSearchKind.key;

  /// 要实例地址。
  bool get needsBase => kind == WebSearchKind.selfHosted;
}

/// 选的那家不行时依次退到这几家。都免密钥。
const kWebSearchFallbacks = [
  WebSearchProvider.duckduckgo,
  WebSearchProvider.wikipedia,
];

class WebSearchConfig {
  const WebSearchConfig({
    this.provider = WebSearchProvider.duckduckgo,
    this.keys = const {},
    this.baseUrl = '',
  });

  final WebSearchProvider provider;

  /// 每家各自的 Key。
  final Map<WebSearchProvider, String> keys;
  final String baseUrl;

  /// 当前这家的 Key。
  String get apiKey => keyOf(provider);

  String keyOf(WebSearchProvider p) => keys[p]?.trim() ?? '';

  /// 这一家配齐了能用。
  bool usableFor(WebSearchProvider p) =>
      (!p.needsKey || keyOf(p).isNotEmpty) &&
      (!p.needsBase || Uri.tryParse(baseUrl.trim())?.hasScheme == true);

  /// 选的那家配齐了。没配齐也搜得了(退到免密钥的),只是不是选的那家。
  bool get usable => usableFor(provider);

  /// [apiKey] 写给当前这家(换了 [provider] 就写给新的那家)。
  WebSearchConfig copyWith({
    WebSearchProvider? provider,
    String? apiKey,
    String? baseUrl,
  }) {
    final p = provider ?? this.provider;
    return WebSearchConfig(
      provider: p,
      keys: apiKey == null ? keys : {...keys, p: apiKey},
      baseUrl: baseUrl ?? this.baseUrl,
    );
  }

  Map<String, dynamic> toJson() => {
    'provider': provider.name,
    'keys': {
      for (final MapEntry(:key, :value) in keys.entries)
        if (value.trim().isNotEmpty) key.name: value.trim(),
    },
    if (baseUrl.isNotEmpty) 'baseUrl': baseUrl,
  };

  factory WebSearchConfig.fromJson(Map<String, dynamic> j) {
    final byName = WebSearchProvider.values.asNameMap();
    final provider = byName['${j['provider']}'] ?? WebSearchProvider.duckduckgo;
    final keys = <WebSearchProvider, String>{
      if (j['keys'] case final Map m)
        for (final MapEntry(:key, :value) in m.entries)
          if (byName['$key'] case final p? when '$value'.trim().isNotEmpty)
            p: '$value'.trim(),
    };
    // 旧存档只有一格 apiKey,是当时选的那家的
    if (j['apiKey'] case final String k when k.trim().isNotEmpty) {
      keys.putIfAbsent(provider, () => k.trim());
    }
    return WebSearchConfig(
      provider: provider,
      keys: keys,
      baseUrl: j['baseUrl']?.toString() ?? '',
    );
  }
}

const _key = 'assistant_web_search';

final webSearchConfigProvider =
    AsyncNotifierProvider<WebSearchConfigNotifier, WebSearchConfig>(
      WebSearchConfigNotifier.new,
    );

class WebSearchConfigNotifier extends AsyncNotifier<WebSearchConfig> {
  // 同 CustomEndpointsNotifier:必须用共享的那份加密存储配置
  FlutterSecureStorage get _storage => ref.read(secureStorageProvider);

  @override
  Future<WebSearchConfig> build() async {
    try {
      final raw = await _storage.read(key: _key);
      if (raw == null || raw.isEmpty) return const WebSearchConfig();
      return WebSearchConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const WebSearchConfig();
    }
  }

  Future<void> set(WebSearchConfig next) async {
    state = AsyncData(next);
    try {
      await _storage.write(key: _key, value: jsonEncode(next.toJson()));
    } catch (_) {}
  }
}

/// 工具拿来搜、读网页的那一份。拿不到一律抛,由工具转成给模型看的错误。
abstract interface class WebAccess {
  Future<WebSearchResult> search(String query, {int limit = 5});

  /// 网页正文(去掉标签、脚本,截到 [maxChars])。
  Future<({String title, String text})> read(String url, {int maxChars});
}

/// 读网页一次最多收多少字节。
const _maxBytes = 2 * 1024 * 1024;

const _timeout = Duration(seconds: 15);

/// 每条摘要最多留多少字:够模型判断要不要细读,又不浪费 token。
const _maxSnippet = 400;

/// 不像某个具体浏览器,也不带用户信息。
const _ua = 'Mozilla/5.0 (compatible; PlanaAssistant/1.0)';

class HttpWebAccess implements WebAccess {
  HttpWebAccess(this.config, {http.Client? client})
    : _client = client ?? http.Client();

  final WebSearchConfig config;
  final http.Client _client;

  @override
  Future<WebSearchResult> search(String query, {int limit = 5}) async {
    final q = query.trim();
    final picked = config.provider;
    if (q.isEmpty) return (hits: const <WebHit>[], source: picked, note: '');
    final n = limit.clamp(1, 10);
    final order = [
      if (config.usable) picked,
      for (final p in kWebSearchFallbacks)
        if (p != picked) p,
    ];
    final failed = <String>[];
    for (final p in order) {
      try {
        final hits = await _searchWith(p, q, n);
        final note = [if (!config.usable) '${picked.label} 还没配好', ...failed];
        return (
          hits: hits.take(n).toList(),
          source: p,
          note: note.isEmpty ? '' : '${note.join(';')},这次改用 ${p.label}',
        );
      } catch (e) {
        failed.add('${p.label} 出错(${describeWebError(e)})');
      }
    }
    throw Exception('搜索都失败了:${failed.join(';')}');
  }

  Future<List<WebHit>> _searchWith(WebSearchProvider p, String q, int n) =>
      switch (p) {
        WebSearchProvider.duckduckgo => _duckduckgo(q),
        WebSearchProvider.wikipedia => _wikipedia(q, n),
        WebSearchProvider.brave => _brave(q, n),
        WebSearchProvider.tavily => _tavily(q, n),
        WebSearchProvider.exa => _exa(q, n),
        WebSearchProvider.serper => _serper(q, n),
        WebSearchProvider.serpapi => _serpapi(q, n),
        WebSearchProvider.jina => _jina(q, n),
        WebSearchProvider.perplexity => _perplexity(q, n),
        WebSearchProvider.bocha => _bocha(q, n),
        WebSearchProvider.zhipu => _zhipu(q, n),
        WebSearchProvider.searxng => _searxng(q),
      };

  String _k(WebSearchProvider p) => config.keyOf(p);

  Future<dynamic> _get(
    Uri uri, [
    Map<String, String> headers = const {},
  ]) async {
    final r = await _client
        .get(uri, headers: {'Accept': 'application/json', ...headers})
        .timeout(_timeout);
    return _json(r);
  }

  Future<dynamic> _post(
    String url,
    Object body, [
    Map<String, String> headers = const {},
  ]) async {
    final r = await _client
        .post(
          Uri.parse(url),
          headers: {
            'Accept': 'application/json',
            'Content-Type': 'application/json',
            ...headers,
          },
          body: jsonEncode(body),
        )
        .timeout(_timeout);
    return _json(r);
  }

  Future<List<WebHit>> _duckduckgo(String q) async {
    final r = await _client
        .post(
          Uri.parse('https://html.duckduckgo.com/html/'),
          headers: {'User-Agent': _ua},
          body: {'q': q},
        )
        .timeout(_timeout);
    _ok(r);
    // 被限流时回 202 和一个人机验证页,解析出来是空的 —— 当成出错,好换下一家
    if (r.statusCode == 202 || r.body.contains('anomaly-modal')) {
      throw const WebSearchException('要求人机验证,可能被限流了');
    }
    return parseDuckDuckGo(r.body);
  }

  Future<List<WebHit>> _wikipedia(String q, int n) async {
    final lang = wikiLangOf(q);
    final j = await _get(
      Uri.https('$lang.wikipedia.org', '/w/api.php', {
        'action': 'query',
        'list': 'search',
        'srsearch': q,
        'srlimit': '$n',
        'format': 'json',
        'utf8': '1',
      }),
      {'User-Agent': _ua},
    );
    return [
      for (final e in _list(_at(j, ['query', 'search'])))
        if (e is Map && '${e['title'] ?? ''}'.trim().isNotEmpty)
          (
            title: '${e['title']}',
            url:
                'https://$lang.wikipedia.org/wiki/'
                '${Uri.encodeComponent('${e['title']}'.replaceAll(' ', '_'))}',
            snippet: _clip('${e['snippet'] ?? ''}'),
          ),
    ];
  }

  Future<List<WebHit>> _brave(String q, int n) async => pickHits(
    _at(
      await _get(
        Uri.https('api.search.brave.com', '/res/v1/web/search', {
          'q': q,
          'count': '$n',
        }),
        {'X-Subscription-Token': _k(WebSearchProvider.brave)},
      ),
      ['web', 'results'],
    ),
    snippet: const ['description'],
  );

  Future<List<WebHit>> _tavily(String q, int n) async => pickHits(
    _at(
      await _post(
        'https://api.tavily.com/search',
        {'query': q, 'max_results': n},
        {'Authorization': 'Bearer ${_k(WebSearchProvider.tavily)}'},
      ),
      ['results'],
    ),
    snippet: const ['content'],
  );

  Future<List<WebHit>> _exa(String q, int n) async => pickHits(
    _at(
      await _post(
        'https://api.exa.ai/search',
        {
          'query': q,
          'numResults': n,
          'contents': {
            'text': {'maxCharacters': _maxSnippet},
          },
        },
        {'x-api-key': _k(WebSearchProvider.exa)},
      ),
      ['results'],
    ),
    snippet: const ['highlights', 'summary', 'text'],
  );

  Future<List<WebHit>> _serper(String q, int n) async => pickHits(
    _at(
      await _post(
        'https://google.serper.dev/search',
        {'q': q, 'num': n},
        {'X-API-KEY': _k(WebSearchProvider.serper)},
      ),
      ['organic'],
    ),
    url: 'link',
  );

  Future<List<WebHit>> _serpapi(String q, int n) async => pickHits(
    _at(
      await _get(
        Uri.https('serpapi.com', '/search.json', {
          'engine': 'google',
          'q': q,
          'num': '$n',
          'api_key': _k(WebSearchProvider.serpapi),
        }),
      ),
      ['organic_results'],
    ),
    url: 'link',
  );

  Future<List<WebHit>> _jina(String q, int n) async => pickHits(
    _at(
      await _get(Uri.https('s.jina.ai', '/', {'q': q, 'num': '$n'}), {
        'Authorization': 'Bearer ${_k(WebSearchProvider.jina)}',
        // 只要搜索结果,不要它顺手把每一页都抓下来
        'X-Respond-With': 'no-content',
      }),
      ['data'],
    ),
    snippet: const ['description', 'content'],
  );

  Future<List<WebHit>> _perplexity(String q, int n) async => pickHits(
    _at(
      await _post(
        'https://api.perplexity.ai/search',
        {'query': q, 'max_results': n},
        {'Authorization': 'Bearer ${_k(WebSearchProvider.perplexity)}'},
      ),
      ['results'],
    ),
  );

  Future<List<WebHit>> _bocha(String q, int n) async {
    final j = await _post(
      'https://api.bochaai.com/v1/web-search',
      {'query': q, 'count': n, 'summary': true},
      {'Authorization': 'Bearer ${_k(WebSearchProvider.bocha)}'},
    );
    return pickHits(
      _at(j, ['data', 'webPages', 'value']) ?? _at(j, ['webPages', 'value']),
      title: 'name',
      snippet: const ['summary', 'snippet'],
    );
  }

  Future<List<WebHit>> _zhipu(String q, int n) async => pickHits(
    _at(
      await _post(
        'https://open.bigmodel.cn/api/paas/v4/web_search',
        {
          // 它要求不超过 70 个字
          'search_query': q.length > 70 ? q.substring(0, 70) : q,
          'search_engine': 'search_std',
          'search_intent': false,
          'count': n,
        },
        {'Authorization': 'Bearer ${_k(WebSearchProvider.zhipu)}'},
      ),
      ['search_result'],
    ),
    url: 'link',
    snippet: const ['content'],
  );

  Future<List<WebHit>> _searxng(String q) async {
    final base = Uri.parse(config.baseUrl.trim());
    final uri = base.replace(
      path: '${base.path.replaceAll(RegExp(r'/+$'), '')}/search',
      queryParameters: {'q': q, 'format': 'json'},
    );
    return pickHits(
      _at(await _get(uri, {'User-Agent': _ua}), ['results']),
      snippet: const ['content'],
    );
  }

  @override
  Future<({String title, String text})> read(
    String url, {
    int maxChars = 6000,
  }) async {
    final uri = checkFetchable(url);
    final req = http.Request('GET', uri)
      ..headers.addAll({'User-Agent': _ua, 'Accept': 'text/html,text/plain'});
    final res = await _client.send(req).timeout(_timeout);
    if (res.statusCode >= 400) {
      throw WebSearchException('HTTP ${res.statusCode}');
    }
    final type = res.headers['content-type'] ?? '';
    if (type.isNotEmpty &&
        !type.contains('text') &&
        !type.contains('html') &&
        !type.contains('json') &&
        !type.contains('xml')) {
      throw WebSearchException('不是网页($type)');
    }
    final bytes = <int>[];
    await for (final chunk in res.stream.timeout(_timeout)) {
      bytes.addAll(chunk);
      if (bytes.length >= _maxBytes) break;
    }
    final body = utf8.decode(bytes, allowMalformed: true);
    return htmlToText(body, maxChars: maxChars);
  }

  static dynamic _json(http.Response r) {
    _ok(r);
    try {
      return jsonDecode(utf8.decode(r.bodyBytes));
    } on FormatException {
      throw const WebSearchException('返回的不是 JSON');
    }
  }

  static void _ok(http.Response r) {
    if (r.statusCode >= 400) {
      var text = r.body.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (text.length > 160) text = '${text.substring(0, 160)}…';
      throw WebSearchException(
        'HTTP ${r.statusCode}${text.isEmpty ? '' : ' $text'}',
      );
    }
  }
}

/// 搜索 / 读网页出的错。消息给模型看,不带请求地址(有的源把 Key 放在地址里)。
class WebSearchException implements Exception {
  const WebSearchException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 出错原因的一句话。网络层的异常会把整个请求地址带出来,这里只留原因。
String describeWebError(Object e) => switch (e) {
  WebSearchException(:final message) => message,
  TimeoutException() => '超时',
  http.ClientException(:final message) => message,
  FormatException(:final message) => message,
  _ => '$e'.replaceFirst(RegExp(r'^\w*Exception:\s*'), ''),
};

/// 查哪个语言的维基百科:有假名的查日文,有汉字的查中文,其余英文。
String wikiLangOf(String q) {
  if (RegExp(r'[぀-ヿ]').hasMatch(q)) return 'ja';
  if (RegExp(r'[一-鿿]').hasMatch(q)) return 'zh';
  return 'en';
}

/// 各家结果数组 → 条目。[snippet] 依次找,第一个有字的算;是数组的(Exa 的 highlights)
/// 连起来。没有链接的丢掉,摘要去标签、截到 [_maxSnippet]。
List<WebHit> pickHits(
  Object? list, {
  String title = 'title',
  String url = 'url',
  List<String> snippet = const ['snippet'],
}) => [
  for (final e in _list(list))
    if (e is Map && '${e[url] ?? ''}'.trim().isNotEmpty)
      (
        title: _plain('${e[title] ?? ''}'),
        url: '${e[url]}'.trim(),
        snippet: _clip(
          snippet
                  .map(
                    (k) => switch (e[k]) {
                      final List l => l.join(' … '),
                      null => '',
                      final v => '$v',
                    },
                  )
                  .where((s) => s.trim().isNotEmpty)
                  .firstOrNull ??
              '',
        ),
      ),
];

List<dynamic> _list(Object? v) => v is List ? v : const [];

/// 沿着 [path] 往下取,哪一层不是 Map 就是 null。
Object? _at(Object? j, List<String> path) {
  var cur = j;
  for (final k in path) {
    if (cur is! Map) return null;
    cur = cur[k];
  }
  return cur;
}

String _clip(String html) {
  final s = _plain(html);
  return s.length > _maxSnippet ? '${s.substring(0, _maxSnippet)}…' : s;
}

/// 只读公网的 http(s) 页面:本机、内网地址一律不读 —— 模型照着网页里的话去
/// 读路由器后台这种事,不该发生在用户手机上。
Uri checkFetchable(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
    throw const FormatException('只能读 http / https 网页');
  }
  final host = uri.host.toLowerCase();
  if (host.isEmpty ||
      host == 'localhost' ||
      host.endsWith('.local') ||
      host.endsWith('.localhost') ||
      host.endsWith('.internal')) {
    throw const FormatException('不读本机 / 内网地址');
  }
  final ip = InternetAddress.tryParse(host.replaceAll(RegExp(r'^\[|\]$'), ''));
  if (ip != null && _privateIp(ip)) {
    throw const FormatException('不读本机 / 内网地址');
  }
  return uri;
}

bool _privateIp(InternetAddress ip) {
  if (ip.isLoopback || ip.isLinkLocal || ip.isMulticast) return true;
  final b = ip.rawAddress;
  if (ip.type == InternetAddressType.IPv4) {
    return b[0] == 10 ||
        b[0] == 0 ||
        (b[0] == 172 && b[1] >= 16 && b[1] < 32) ||
        (b[0] == 192 && b[1] == 168) ||
        (b[0] == 100 && b[1] >= 64 && b[1] < 128);
  }
  // fc00::/7 唯一本地
  return (b[0] & 0xfe) == 0xfc;
}

final _ddgResult = RegExp(
  r'<a[^>]+class="[^"]*result__a[^"]*"[^>]*href="([^"]+)"[^>]*>(.*?)</a>(.*?)(?=<a[^>]+class="[^"]*result__a|$)',
  dotAll: true,
);
final _ddgSnippet = RegExp(
  r'class="[^"]*result__snippet[^"]*"[^>]*>(.*?)</(?:a|div|td)>',
  dotAll: true,
);

/// DuckDuckGo HTML 版的结果页 → 条目。链接是 `//duckduckgo.com/l/?uddg=<原链接>` 的跳转,解回原链接;
/// 广告(`y.js`)跳过。
List<WebHit> parseDuckDuckGo(String html) {
  final out = <WebHit>[];
  for (final m in _ddgResult.allMatches(html)) {
    var href = _entities(m[1]!);
    if (href.startsWith('//')) href = 'https:$href';
    final u = Uri.tryParse(href);
    if (u == null) continue;
    if (u.path.contains('y.js')) continue;
    final target = u.queryParameters['uddg'] ?? href;
    final snippet = _ddgSnippet.firstMatch(m[3]!)?[1] ?? '';
    out.add((title: _plain(m[2]!), url: target, snippet: _plain(snippet)));
  }
  return out;
}

final _dropBlocks = RegExp(
  r'<(script|style|noscript|svg|head|nav|footer|form|iframe)\b[^>]*>.*?</\1\s*>',
  dotAll: true,
  caseSensitive: false,
);
final _titleTag = RegExp(
  r'<title[^>]*>(.*?)</title>',
  dotAll: true,
  caseSensitive: false,
);
final _blockTag = RegExp(
  r'<\s*/?\s*(p|div|br|li|tr|h[1-6]|section|article|table|ul|ol|dd|dt)\b[^>]*>',
  caseSensitive: false,
);
final _anyTag = RegExp(r'<[^>]+>');
final _comment = RegExp(r'<!--.*?-->', dotAll: true);

/// 网页 → 标题 + 纯文本。不求排版,只求模型读得懂、不浪费 token。
({String title, String text}) htmlToText(String html, {int maxChars = 6000}) {
  final title = _plain(_titleTag.firstMatch(html)?[1] ?? '');
  var s = html
      .replaceAll(_comment, ' ')
      .replaceAll(_dropBlocks, ' ')
      .replaceAll(_blockTag, '\n')
      .replaceAll(_anyTag, ' ');
  s = _entities(s);
  final lines = [
    for (final l in s.split('\n'))
      if (l.replaceAll(RegExp(r'\s+'), ' ').trim() case final t
          when t.isNotEmpty)
        t,
  ];
  var text = lines.join('\n');
  if (text.length > maxChars) text = '${text.substring(0, maxChars)}…';
  return (title: title, text: text);
}

String _plain(String html) =>
    _entities(html.replaceAll(_anyTag, ''))
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

final _numEntity = RegExp(r'&#(x?)([0-9a-fA-F]+);');

String _entities(String s) => s
    .replaceAllMapped(_numEntity, (m) {
      final code = int.tryParse(m[2]!, radix: m[1]!.isEmpty ? 10 : 16);
      return code == null || code > 0x10ffff ? '' : String.fromCharCode(code);
    })
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&apos;', "'")
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&amp;', '&');
