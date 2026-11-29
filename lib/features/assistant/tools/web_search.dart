/// 联网搜索 / 读网页:给模型查它不知道的新角色、新作品、新梗,以及用户贴过来的链接。
///
/// 搜索源可选:DuckDuckGo(免密钥,默认)、Brave / Tavily(用户自己的 API Key)、
/// SearXNG(用户自己的实例)。配置存在加密存储里,见 [webSearchConfigProvider]。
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

/// 搜索源。
enum WebSearchProvider {
  duckduckgo,
  brave,
  tavily,
  searxng;

  /// 要 API Key。
  bool get needsKey => this == brave || this == tavily;

  /// 要实例地址。
  bool get needsBase => this == searxng;

  String get label => switch (this) {
    duckduckgo => 'DuckDuckGo',
    brave => 'Brave Search',
    tavily => 'Tavily',
    searxng => 'SearXNG',
  };
}

class WebSearchConfig {
  const WebSearchConfig({
    this.provider = WebSearchProvider.duckduckgo,
    this.apiKey = '',
    this.baseUrl = '',
  });

  final WebSearchProvider provider;
  final String apiKey;
  final String baseUrl;

  /// 配齐了能用。
  bool get usable =>
      (!provider.needsKey || apiKey.trim().isNotEmpty) &&
      (!provider.needsBase || Uri.tryParse(baseUrl.trim())?.hasScheme == true);

  WebSearchConfig copyWith({
    WebSearchProvider? provider,
    String? apiKey,
    String? baseUrl,
  }) => WebSearchConfig(
    provider: provider ?? this.provider,
    apiKey: apiKey ?? this.apiKey,
    baseUrl: baseUrl ?? this.baseUrl,
  );

  Map<String, dynamic> toJson() => {
    'provider': provider.name,
    if (apiKey.isNotEmpty) 'apiKey': apiKey,
    if (baseUrl.isNotEmpty) 'baseUrl': baseUrl,
  };

  factory WebSearchConfig.fromJson(Map<String, dynamic> j) => WebSearchConfig(
    provider:
        WebSearchProvider.values.asNameMap()['${j['provider']}'] ??
        WebSearchProvider.duckduckgo,
    apiKey: j['apiKey']?.toString() ?? '',
    baseUrl: j['baseUrl']?.toString() ?? '',
  );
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
  Future<List<WebHit>> search(String query, {int limit = 5});

  /// 网页正文(去掉标签、脚本,截到 [maxChars])。
  Future<({String title, String text})> read(String url, {int maxChars});
}

/// 读网页一次最多收多少字节。
const _maxBytes = 2 * 1024 * 1024;

const _timeout = Duration(seconds: 15);

/// 不像某个具体浏览器,也不带用户信息。
const _ua = 'Mozilla/5.0 (compatible; PlanaAssistant/1.0)';

class HttpWebAccess implements WebAccess {
  HttpWebAccess(this.config, {http.Client? client})
    : _client = client ?? http.Client();

  final WebSearchConfig config;
  final http.Client _client;

  @override
  Future<List<WebHit>> search(String query, {int limit = 5}) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final n = limit.clamp(1, 10);
    final hits = switch (config.provider) {
      WebSearchProvider.duckduckgo => await _duckduckgo(q),
      WebSearchProvider.brave => await _brave(q, n),
      WebSearchProvider.tavily => await _tavily(q, n),
      WebSearchProvider.searxng => await _searxng(q),
    };
    return hits.take(n).toList();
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
    return parseDuckDuckGo(r.body);
  }

  Future<List<WebHit>> _brave(String q, int n) async {
    final r = await _client
        .get(
          Uri.https('api.search.brave.com', '/res/v1/web/search', {
            'q': q,
            'count': '$n',
          }),
          headers: {
            'Accept': 'application/json',
            'X-Subscription-Token': config.apiKey.trim(),
          },
        )
        .timeout(_timeout);
    _ok(r);
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    return [
      for (final e in (j['web']?['results'] as List? ?? const []))
        if (e is Map)
          (
            title: _plain('${e['title'] ?? ''}'),
            url: '${e['url'] ?? ''}',
            snippet: _plain('${e['description'] ?? ''}'),
          ),
    ];
  }

  Future<List<WebHit>> _tavily(String q, int n) async {
    final r = await _client
        .post(
          Uri.parse('https://api.tavily.com/search'),
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer ${config.apiKey.trim()}',
          },
          body: jsonEncode({'query': q, 'max_results': n}),
        )
        .timeout(_timeout);
    _ok(r);
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    return [
      for (final e in (j['results'] as List? ?? const []))
        if (e is Map)
          (
            title: '${e['title'] ?? ''}',
            url: '${e['url'] ?? ''}',
            snippet: '${e['content'] ?? ''}',
          ),
    ];
  }

  Future<List<WebHit>> _searxng(String q) async {
    final base = Uri.parse(config.baseUrl.trim());
    final uri = base.replace(
      path: '${base.path.replaceAll(RegExp(r'/+$'), '')}/search',
      queryParameters: {'q': q, 'format': 'json'},
    );
    final r = await _client
        .get(uri, headers: {'Accept': 'application/json', 'User-Agent': _ua})
        .timeout(_timeout);
    _ok(r);
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    return [
      for (final e in (j['results'] as List? ?? const []))
        if (e is Map)
          (
            title: '${e['title'] ?? ''}',
            url: '${e['url'] ?? ''}',
            snippet: '${e['content'] ?? ''}',
          ),
    ];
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
      throw Exception('HTTP ${res.statusCode}');
    }
    final type = res.headers['content-type'] ?? '';
    if (type.isNotEmpty &&
        !type.contains('text') &&
        !type.contains('html') &&
        !type.contains('json') &&
        !type.contains('xml')) {
      throw Exception('不是网页($type)');
    }
    final bytes = <int>[];
    await for (final chunk in res.stream.timeout(_timeout)) {
      bytes.addAll(chunk);
      if (bytes.length >= _maxBytes) break;
    }
    final body = utf8.decode(bytes, allowMalformed: true);
    return htmlToText(body, maxChars: maxChars);
  }

  static void _ok(http.Response r) {
    if (r.statusCode >= 400) {
      final text = r.body.trim();
      throw Exception(
        'HTTP ${r.statusCode}${text.isEmpty ? '' : ' ${text.length > 200 ? text.substring(0, 200) : text}'}',
      );
    }
  }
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
