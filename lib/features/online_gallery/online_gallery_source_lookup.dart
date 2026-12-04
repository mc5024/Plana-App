/// 按出处反查 Danbooru:把一条来源链接(Pixiv / X / Fanbox …)换成 Danbooru
/// 的搜索词,在线画廊搜索框里粘贴链接就能找到对应的帖子。
///
/// Danbooru 的 `source:` 只做不区分大小写的字面前缀匹配,不会把链接规范化:
/// Pixiv 帖子存的是 i.pximg.net 原图地址(作品页链接搜不到),X 存 x.com
/// (twitter.com 的写法搜不到)。所以能从链接里拿到作品 ID 的站一律按 ID
/// 搭通配;拿不到 ID 的才退回「去掉协议和 www 的整段链接」前后加通配。
///
/// 作者主页(Pixiv 用户页、X 账号页、Fanbox 创作者页 …)不是某张图的出处,
/// 帖子的 source 里也没有用户 ID,所以先拿主页链接问 Danbooru 的画师库
/// (`artists.json?search[url_matches]=`,它会把各种写法规范化再比对),
/// 拿到画师标签再按标签搜,见 [GallerySourceLookup.profileUrl]。
library;

class GallerySourceLookup {
  const GallerySourceLookup({
    required this.site,
    required this.ref,
    required this.term,
    required this.pageUrl,
    this.profileUrl,
  });

  /// 站名,提示条里显示,例如 `Pixiv`。
  final String site;

  /// 链接里认出来的作品标识(ID、短码),提示条里显示。
  final String ref;

  /// 交给 Danbooru 的搜索词,例如 `pixiv:122778833`。作者主页是画师库里
  /// 查不到画师时的退路(X 账号按推文出处通配);没有退路(Pixiv:帖子
  /// 出处里没有用户 ID)是 null,这时不去搜帖子。
  final String? term;

  /// 浏览器里打开用的作品页。Pixiv 原图地址有防盗链,换成作品页。
  /// 作者主页就是主页本身(规范写法)。
  final String pageUrl;

  /// 作者主页:拿去问 Danbooru 画师库的规范链接。作品链接为 null。
  final String? profileUrl;

  /// 这是一条作者主页链接,要先换成画师标签再搜。
  bool get isProfile => profileUrl != null;
}

/// Danbooru 画师库里按主页链接找到的画师。
class GalleryArtistMatch {
  const GalleryArtistMatch({
    required this.name,
    this.otherNames = const [],
    this.banned = false,
  });

  /// 画师标签,例如 `aramedraw`。
  final String name;

  /// 别名(多半是作者自己的署名),提示条里跟在标签后面。
  final List<String> otherNames;

  /// 被 Danbooru 下架的画师,普通账号搜不到帖子。
  final bool banned;

  /// 显示用:下划线换空格。
  String get label => name.replaceAll('_', ' ');
}

/// 查询里第一条能认出来的来源链接;没有就是 null。
GallerySourceLookup? gallerySourceLookupIn(String query) {
  for (final token in query.trim().split(RegExp(r'\s+'))) {
    final lookup = gallerySourceLookup(token);
    if (lookup != null) return lookup;
  }
  return null;
}

/// 把查询里的来源链接换成 Danbooru 搜索词,其余标签原样保留。作者主页先用
/// [artists] 换成画师标签(没传、或画师库里没有就用退路搜索词)。
///
/// 返回 null:有一条作者主页既找不到画师、又没有退路,这次不必去搜帖子。
String? rewriteGallerySourceQuery(
  String query, {
  Map<String, GalleryArtistMatch?> artists = const {},
}) {
  final out = <String>[];
  for (final token in query.trim().split(RegExp(r'\s+'))) {
    final lookup = gallerySourceLookup(token);
    if (lookup == null) {
      if (token.isNotEmpty) out.add(token);
      continue;
    }
    final term = lookup.isProfile
        ? artists[lookup.profileUrl]?.name ?? lookup.term
        : lookup.term;
    if (term == null) return null;
    out.add(term);
  }
  return out.join(' ');
}

/// 查询里所有作者主页的规范链接(去重),搜之前要先问画师库。
List<String> galleryProfileUrlsIn(String query) => [
  ...{
    for (final token in query.trim().split(RegExp(r'\s+')))
      ?gallerySourceLookup(token)?.profileUrl,
  },
];

/// 认一条链接。带协议的链接都能认(认不出的站走整段通配);不带协议时只认
/// 下面列出的站,免得把 `k/da_(league_of_legends)` 这种标签当成链接。
GallerySourceLookup? gallerySourceLookup(String input) {
  final raw = input.trim();
  if (raw.isEmpty || raw.contains(RegExp(r'\s'))) return null;
  final hasScheme = RegExp(r'^https?://', caseSensitive: false).hasMatch(raw);
  if (!hasScheme && !raw.contains('/')) return null;
  final uri = Uri.tryParse(hasScheme ? raw : 'https://$raw');
  if (uri == null || !uri.host.contains('.')) return null;
  final host = uri.host.toLowerCase().replaceFirst(
    RegExp(r'^(www|m|mobile)\.'),
    '',
  );
  // Danbooru 自己的帖子链接直接按 ID 打开;它的搜索页之类不是出处,不当链接
  if (host == 'donmai.us' || host.endsWith('.donmai.us')) {
    final id = RegExp(r'^/posts?/(?:show/)?(\d+)').firstMatch(uri.path)?[1];
    if (id == null) return null;
    return GallerySourceLookup(
      site: 'Danbooru',
      ref: '#$id',
      term: 'id:$id',
      pageUrl: 'https://danbooru.donmai.us/posts/$id',
    );
  }
  return _known(uri, host, uri.path) ?? (hasScheme ? _generic(uri) : null);
}

GallerySourceLookup? _known(Uri uri, String host, String path) {
  RegExpMatch? m(String pattern) =>
      RegExp(pattern, caseSensitive: false).firstMatch(path);
  bool on(String domain) => host == domain || host.endsWith('.$domain');

  String? pixivId;
  if (on('pixiv.net') || on('phixiv.net') || on('ppxiv.net')) {
    pixivId =
        m(r'^/(?:[a-z]{2}(?:-[a-z]{2})?/)?(?:artworks|i)/(\d+)')?.group(1) ??
        (path.endsWith('member_illust.php')
            ? uri.queryParameters['illust_id']
            : null);
    if (pixivId == null) {
      final profile = _pixivProfile(uri, path);
      if (profile != null) return profile;
    }
  } else if (on('pximg.net')) {
    pixivId = m(r'/(\d+)_[^/]*$')?.group(1);
  } else if (host == 'pixiv.me') {
    // pixiv.me/<账号> 是 Pixiv 的个人短链
    final name = m(r'^/([A-Za-z0-9_-]+)/?$')?.group(1);
    if (name == null) return null;
    return GallerySourceLookup(
      site: 'Pixiv',
      ref: name,
      term: null,
      pageUrl: 'https://pixiv.me/$name',
      profileUrl: 'https://pixiv.me/$name',
    );
  }
  if (pixivId != null && RegExp(r'^\d+$').hasMatch(pixivId)) {
    return GallerySourceLookup(
      site: 'Pixiv',
      ref: pixivId,
      term: 'pixiv:$pixivId',
      pageUrl: 'https://www.pixiv.net/artworks/$pixivId',
    );
  }

  const twitterHosts = {
    'twitter.com',
    'x.com',
    'vxtwitter.com',
    'fxtwitter.com',
    'fixupx.com',
    'fixvx.com',
    'twittpr.com',
  };
  if (twitterHosts.contains(host) || host.startsWith('nitter.')) {
    final id = m(r'/status(?:es)?/(\d+)')?.group(1);
    if (id == null) return _twitterProfile(path);
    return GallerySourceLookup(
      site: 'X',
      ref: id,
      // 老帖存 twitter.com、新帖存 x.com,还有 /i/web/status/ 的写法
      term: 'source:*status/$id*',
      pageUrl: 'https://x.com/i/status/$id',
    );
  }
  if (host == 'pbs.twimg.com') {
    final name = m(r'^/media/([A-Za-z0-9_-]+)')?.group(1);
    if (name == null) return null;
    return GallerySourceLookup(
      site: 'X',
      ref: name,
      term: 'source:*twimg.com/media/$name*',
      pageUrl: uri.toString(),
    );
  }

  if (host == 'bsky.app') {
    final rkey = m(r'^/profile/[^/]+/post/([a-z0-9]+)')?.group(1);
    if (rkey == null) {
      final handle = m(r'^/profile/([^/]+)/?$')?.group(1);
      if (handle == null) return null;
      return _profile(
        uri,
        site: 'Bluesky',
        ref: handle,
        url: 'https://bsky.app/profile/$handle',
      );
    }
    return GallerySourceLookup(
      site: 'Bluesky',
      ref: rkey,
      // 库里存的是 did:plc:…,粘贴来的多半是 handle,中间段放通配
      term: 'source:*bsky.app/profile/*/post/$rkey*',
      pageUrl: uri.toString(),
    );
  }

  if (on('fanbox.cc')) {
    final id = m(r'^/(?:@[^/]+/)?posts/(\d+)')?.group(1);
    if (id == null) {
      // 创作者页:<creator>.fanbox.cc 或 fanbox.cc/@<creator>
      final creator = host == 'fanbox.cc'
          ? m(r'^/@([A-Za-z0-9_-]+)')?.group(1)
          : const {'downloads', 'api'}.contains(host.split('.').first)
          ? null
          : host.split('.').first;
      if (creator == null) return null;
      return _profile(
        uri,
        site: 'Fanbox',
        ref: creator,
        url: 'https://$creator.fanbox.cc',
      );
    }
    return GallerySourceLookup(
      site: 'Fanbox',
      ref: id,
      // fanbox.cc/@user 和 user.fanbox.cc 两种写法
      term: 'source:*fanbox.cc*/posts/$id*',
      pageUrl: uri.toString(),
    );
  }

  if (on('artstation.com')) {
    final hash = m(r'/(?:artwork|projects)/([A-Za-z0-9]+)')?.group(1);
    if (hash == null) {
      // 个人页:artstation.com/<user> 或 <user>.artstation.com(子域名只认
      // 首页,cdna.artstation.com 这类图床地址不算)
      final user = host == 'artstation.com'
          ? m(r'^/([A-Za-z0-9_-]+)/?$')?.group(1)
          : path.replaceAll('/', '').isEmpty
          ? host.split('.').first
          : null;
      if (user == null ||
          user.toLowerCase().startsWith('cdn') ||
          _artstationPages.contains(user.toLowerCase())) {
        return null;
      }
      return _profile(
        uri,
        site: 'ArtStation',
        ref: user,
        url: 'https://www.artstation.com/$user',
      );
    }
    return GallerySourceLookup(
      site: 'ArtStation',
      ref: hash,
      // artstation.com/artwork/x 和 user.artstation.com/projects/x 两种写法
      term: 'source:*artstation.com*/$hash*',
      pageUrl: 'https://www.artstation.com/artwork/$hash',
    );
  }

  if (on('tumblr.com')) {
    final id = m(r'^/post/(\d+)')?.group(1) ?? m(r'^/[^/]+/(\d+)')?.group(1);
    if (id == null) return null;
    return GallerySourceLookup(
      site: 'Tumblr',
      ref: id,
      term: 'source:*tumblr.com*$id*',
      pageUrl: uri.toString(),
    );
  }

  // UP 主空间:space.bilibili.com/<UID>(可带 /zh-Hans/ 这类语言段)、
  // 手机版 m.bilibili.com/space/<UID>
  final biliSpace = host == 'space.bilibili.com'
      ? m(r'^/(?:[a-z]{2}-[A-Za-z]+/)?(\d+)')
      : host == 'bilibili.com'
      ? m(r'^/space/(\d+)')
      : null;
  if (host == 'space.bilibili.com' || biliSpace != null) {
    final uid = biliSpace?.group(1);
    if (uid == null) return null;
    return _profile(
      uri,
      site: 'Bilibili',
      ref: uid,
      url: 'https://space.bilibili.com/$uid',
    );
  }
  if (on('bilibili.com')) {
    final id = host == 't.bilibili.com'
        ? m(r'^/(\d+)')?.group(1)
        : m(r'^/(?:opus|dynamic)/(\d+)')?.group(1);
    if (id == null) return null;
    return GallerySourceLookup(
      site: 'Bilibili',
      ref: id,
      // t.bilibili.com/<id> 和 www.bilibili.com/opus/<id> 是同一条动态
      term: 'source:*bilibili.com*$id*',
      pageUrl: uri.toString(),
    );
  }

  if (host == 'skeb.jp') {
    // 作品页 skeb.jp/@user/works/1 不是主页,也查不到出处,照旧整段通配
    final user = m(r'^/@([A-Za-z0-9_]+)/?$')?.group(1);
    if (user == null) return null;
    return _profile(
      uri,
      site: 'Skeb',
      ref: user,
      url: 'https://skeb.jp/@$user',
    );
  }
  return null;
}

/// Pixiv 用户页的各种写法,一律换成 `www.pixiv.net/users/<ID>` 再去问画师库
/// (旧版 member_illust.php?id= 画师库认不出)。帖子出处里没有用户 ID,
/// 画师库里没有就没有退路。
GallerySourceLookup? _pixivProfile(Uri uri, String path) {
  RegExpMatch? m(String pattern) =>
      RegExp(pattern, caseSensitive: false).firstMatch(path);
  final php = path.endsWith('member.php') || path.endsWith('member_illust.php');
  final id =
      // /users/1、/en/users/1/artworks、/zh-tw/users/1/illustrations …
      m(r'^/(?:[a-z]{2}(?:-[a-z]{2})?/)?users/(\d+)')?.group(1) ??
      m(r'^/u/(\d+)')?.group(1) ??
      // Fanbox 的旧入口 pixiv.net/fanbox/creator/<ID>,ID 就是 Pixiv 用户 ID
      m(r'^/fanbox/creator/(\d+)')?.group(1) ??
      (php ? uri.queryParameters['id'] : null);
  if (id != null && RegExp(r'^\d+$').hasMatch(id)) {
    final url = 'https://www.pixiv.net/users/$id';
    return GallerySourceLookup(
      site: 'Pixiv',
      ref: id,
      term: null,
      pageUrl: url,
      profileUrl: url,
    );
  }
  final stacc = m(r'^/stacc/([A-Za-z0-9_-]+)/?$')?.group(1);
  if (stacc == null) return null;
  final url = 'https://www.pixiv.net/stacc/$stacc';
  return GallerySourceLookup(
    site: 'Pixiv',
    ref: stacc,
    term: null,
    pageUrl: url,
    profileUrl: url,
  );
}

/// X 账号页 `x.com/<账号>`(带 /media 之类的页签也算)和 `x.com/i/user/<ID>`。
/// 画师库里没有时退回按推文出处通配:老帖存 twitter.com、新帖存 x.com,
/// 只对 `.com/<账号>/status/` 这一段。
GallerySourceLookup? _twitterProfile(String path) {
  final uid = RegExp(r'^/i/user/(\d+)/?$').firstMatch(path)?.group(1);
  if (uid != null) {
    return GallerySourceLookup(
      site: 'X',
      ref: uid,
      term: null,
      pageUrl: 'https://x.com/i/user/$uid',
      profileUrl: 'https://x.com/i/user/$uid',
    );
  }
  final name = RegExp(
    r'^/([A-Za-z0-9_]{1,15})(?:/(?:media|likes|highlights|with_replies|articles|photo|header_photo))?/?$',
  ).firstMatch(path)?.group(1);
  if (name == null || _twitterPages.contains(name.toLowerCase())) return null;
  final url = 'https://x.com/$name';
  return GallerySourceLookup(
    site: 'X',
    ref: '@$name',
    term: 'source:*.com/$name/status/*',
    pageUrl: url,
    profileUrl: url,
  );
}

/// 别的站的作者主页:画师库里没有时,照旧把整段链接通配着搜(与没认出
/// 主页时一样,不倒退)。
GallerySourceLookup _profile(
  Uri uri, {
  required String site,
  required String ref,
  required String url,
}) => GallerySourceLookup(
  site: site,
  ref: ref,
  term: _generic(uri)?.term,
  pageUrl: url,
  profileUrl: url,
);

/// x.com 上不是账号的一级路径。
const _twitterPages = {
  'i',
  'home',
  'explore',
  'search',
  'hashtag',
  'notifications',
  'messages',
  'settings',
  'compose',
  'intent',
  'share',
  'login',
  'logout',
  'signup',
  'tos',
  'privacy',
  'about',
  'jobs',
};

/// artstation.com 上不是个人页的一级路径。
const _artstationPages = {
  'www',
  'artwork',
  'search',
  'channels',
  'jobs',
  'learning',
  'marketplace',
  'prints',
  'blogs',
  'challenges',
  'about',
  'contests',
  'guides',
  'magazine',
};

/// 分享链接常带的跟踪参数,整段通配时去掉,不然一个字符都对不上。
const _trackingParams = {
  's',
  't',
  'si',
  'ref',
  'ref_src',
  'share',
  'feature',
  'from',
  'spm_id_from',
  'vd_source',
  'igsh',
};

GallerySourceLookup? _generic(Uri uri) {
  final host = uri.host.toLowerCase().replaceFirst(RegExp(r'^www\.'), '');
  final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
  if (path.isEmpty && uri.query.isEmpty) return null;
  final query = uri.query
      .split('&')
      .where((pair) {
        if (pair.isEmpty) return false;
        final key = pair.split('=').first.toLowerCase();
        return !key.startsWith('utm_') && !_trackingParams.contains(key);
      })
      .join('&');
  final rest = '$host$path${query.isEmpty ? '' : '?$query'}';
  if (rest.contains('*')) return null;
  final tail = uri.pathSegments.where((s) => s.isNotEmpty);
  return GallerySourceLookup(
    site: host,
    ref: tail.isEmpty ? '' : tail.last,
    term: 'source:*$rest*',
    pageUrl: uri.toString(),
  );
}
