/// 法典图鉴的「社区绘集」:原站的在线投稿广场。
///
/// 它不是 R2 上的静态书 —— 不在 codexes.json 里,原站前端也是自己补上这一本
/// (`site/assets/app/community-codex.js` 的 withCommunityCodex),数据来自
/// 站点自己的接口 `api/community`:一次返回全部已审核投稿,公开、免登录、
/// 允许跨域。这里只读:不登录、不点喜欢、不投稿。
///
/// 解析口径照搬原站 adaptCommunityCodex(图片地址三种写法、封面序号、分类
/// 别名、逐图留参、NSFW 不展示),排序 / 筛选照搬 community-hub.js 的
/// filterCommunityEntries;拼错就整片裂图或排序对不上原站,由
/// codex_community_test.dart 钉死。
///
/// **不落盘**:原站特意不给社区绘集做离线副本(下架的作品不能被旧数据补回来),
/// 这里也只放内存,每次进来按需重拉。
library;

import 'dart:convert';
import 'dart:math' as math;

import 'codex_models.dart';
import '../../../l10n/l10n.dart';

/// 社区绘集在法典选择里的 id(与原站 COMMUNITY_CODEX_ID 一致)。
const communityCodexId = 'community';

/// 原站接口。
const communityApiUrl = 'https://novelai.quicktagcloud.com/api/community';

/// 相对地址(`/r2/...`)按站点根解析。
const _site = 'https://novelai.quicktagcloud.com/';

/// 早期人工条目只写了文件名,图在这个桶的 `images/strings/` 下(原站 STRINGS_R2_BASE)。
const _stringsR2 = 'https://pub-a66b6b5ffa0d44a89eb7dd6fa1070b58.r2.dev';

/// 投稿分类,顺序即原站侧栏顺序(原站 COMMUNITY_CATEGORIES)。
const communityCategories = ['随手分享', '画风', '人物', '服装', '动作', '构图', '场景'];

const _defaultCategory = '随手分享';

/// 历史投稿的分类别名 → 规范分类(原站 CATEGORY_ALIASES;键已小写去空白)。
const _categoryAliases = {
  'style': '画风',
  '面部': '人物',
  '角色': '人物',
  'face': '人物',
  '穿搭': '服装',
  '衣服': '服装',
  'outfit': '服装',
  'clothing': '服装',
  'pose': '动作',
  'composition': '构图',
  '背景': '场景',
  '环境': '场景',
  'scene': '场景',
  'background': '场景',
  'environment': '场景',
  'gallery': '随手分享',
  '其他': '随手分享',
};

/// 法典选择里的那一本。条数不在这里(要等接口回来),界面上从数据里数。
const communityCodexMeta = CodexMeta(
  id: communityCodexId,
  type: CodexType.pack,
  title: '社区绘集',
  selectorTitle: '社区绘集',
  author: '社区共创',
  source: '法典图鉴 · 社区绘集(实时投稿)',
);

/// 法典选择里的全部书:索引里的各部 + 社区绘集(不进索引,免得改动索引戳、
/// 连带让译名对照表的缓存全部失效)。
List<CodexMeta> codexBooksOf(List<CodexMeta> index) => [
  ...index.where((m) => m.id != communityCodexId),
  communityCodexMeta,
];

bool isCommunityCodex(String id) => id == communityCodexId;

/// 投稿自带、法典词条没有的那些信息。
class CommunityInfo {
  const CommunityInfo({
    this.author = '',
    this.authorUid,
    this.authorUrl = '',
    this.avatar = '',
    this.avatarPreset = '',
    this.note = '',
    this.models = const [],
    this.artists = const [],
    this.verified = false,
    this.featured = false,
    this.featuredAt = 0,
    this.publishedAt = 0,
    this.likes = 0,
    this.topics = const [],
  });

  /// 投稿署名;空 = 匿名投稿。
  final String author;

  /// 站内账号(新投稿才有);老投稿只有署名。
  final int? authorUid;
  final String authorUrl;

  /// 头像图的绝对地址;空 = 没传头像。
  final String avatar;

  /// 没传图时原站给的配色预设(如 `accent`);空 = 没有。
  final String avatarPreset;

  /// 投稿说明。
  final String note;

  /// 用到的模型(投稿级 + 逐图,去重保序),如 `NAI v5`。
  final List<String> models;

  /// 提示词里的画师(`artist:xxx`,归一成小写空格写法,去重保序)。
  final List<String> artists;

  /// 至少一张原图带**已验证**的生成参数。
  final bool verified;

  final bool featured;

  /// 进精选的时间(毫秒;没有则 0)。
  final int featuredAt;

  /// 首次公开时间(毫秒;老投稿退回创建时间)。
  final int publishedAt;

  final int likes;

  /// 话题标签(征集活动用)。
  final List<String> topics;

  /// 同一位创作者的键:有账号按账号,没有按署名(原站 communityAuthorKey)。
  String get authorKey => authorUid != null
      ? 'uid:$authorUid'
      : author.isNotEmpty
      ? 'legacy:$author'
      : '';

  /// 卡片角标用的模型短名:`NAI v5` → `V5`。
  String get modelBadge {
    if (models.isEmpty) return '';
    return models.first
        .replaceFirst(RegExp(r'^\s*NAI\s*', caseSensitive: false), '')
        .trim()
        .toUpperCase();
  }

  Map<String, dynamic> toJson() => {
    if (author.isNotEmpty) 'author': author,
    'authorUid': ?authorUid,
    if (authorUrl.isNotEmpty) 'authorUrl': authorUrl,
    if (avatar.isNotEmpty) 'avatar': avatar,
    if (avatarPreset.isNotEmpty) 'avatarPreset': avatarPreset,
    if (note.isNotEmpty) 'note': note,
    if (models.isNotEmpty) 'models': models,
    if (artists.isNotEmpty) 'artists': artists,
    if (verified) 'verified': true,
    if (featured) 'featured': true,
    if (featuredAt > 0) 'featuredAt': featuredAt,
    if (publishedAt > 0) 'publishedAt': publishedAt,
    if (likes > 0) 'likes': likes,
    if (topics.isNotEmpty) 'topics': topics,
  };

  static CommunityInfo? fromJson(Object? j) {
    if (j is! Map) return null;
    List<String> strs(Object? v) => v is List
        ? [
            for (final s in v)
              if (s is String && s.isNotEmpty) s,
          ]
        : const [];
    int n(Object? v) => v is num ? v.toInt() : 0;
    return CommunityInfo(
      author: j['author'] is String ? j['author'] as String : '',
      authorUid: j['authorUid'] is int ? j['authorUid'] as int : null,
      authorUrl: j['authorUrl'] is String ? j['authorUrl'] as String : '',
      avatar: j['avatar'] is String ? j['avatar'] as String : '',
      avatarPreset: j['avatarPreset'] is String
          ? j['avatarPreset'] as String
          : '',
      note: j['note'] is String ? j['note'] as String : '',
      models: strs(j['models']),
      artists: strs(j['artists']),
      verified: j['verified'] == true,
      featured: j['featured'] == true,
      featuredAt: n(j['featuredAt']),
      publishedAt: n(j['publishedAt']),
      likes: n(j['likes']),
      topics: strs(j['topics']),
    );
  }
}

// ---- 解析 ----

/// isolate 入口(compute 要顶层函数):接口原文 → 一部法典。
CodexData communityParsePayload(String raw) {
  final j = jsonDecode(raw);
  if (j is! Map<String, dynamic> || j['entries'] is! List) {
    throw FormatException(l10nNow.codexBadData);
  }
  return parseCommunity(j);
}

/// 接口 JSON → 法典数据。下架 / 未审核 / NSFW 的投稿一律不收(原站 2026-11-30
/// 起不展示 NSFW 作品,接口本来也不该给,这里再兜一道)。
CodexData parseCommunity(Map<String, dynamic> j, {DateTime? fetchedAt}) {
  final seen = <String>{};
  final entries = <CodexEntry>[];
  for (final s in j['entries'] as List) {
    if (s is! Map) continue;
    final id = _entryId(s['id']);
    if (id.isEmpty || seen.contains(id)) continue;
    if (s['status'] != null && s['status'] != 'approved') continue;
    if (_isNsfw(s)) continue;
    final e = _entry(id, s);
    if (e == null) continue;
    seen.add(id);
    entries.add(e);
  }
  final counts = <String, int>{};
  for (final e in entries) {
    counts[e.path.first] = (counts[e.path.first] ?? 0) + 1;
  }
  return CodexData(
    meta: CodexMeta(
      id: communityCodexMeta.id,
      type: communityCodexMeta.type,
      title: communityCodexMeta.title,
      selectorTitle: communityCodexMeta.selectorTitle,
      author: communityCodexMeta.author,
      source: communityCodexMeta.source,
      entryCount: entries.length,
      imagedCount: entries.where((e) => e.hasImage).length,
    ),
    entries: entries,
    tree: [
      for (final c in communityCategories)
        if ((counts[c] ?? 0) > 0) CodexNode(c, counts[c]!, const []),
    ],
    fetchedAt: fetchedAt,
  );
}

/// 历史投稿的 id 有数字也有字符串,统一按文本(原站 communityEntryId)。
String _entryId(Object? v) => switch (v) {
  String s => s.trim(),
  num n when n.isFinite =>
    n is int || n == n.truncate() ? '${n.toInt()}' : '$n',
  _ => '',
};

bool _isNsfw(Map s) {
  if (s['nsfw'] == true) return true;
  final rating = '${s['rating'] ?? s['level'] ?? ''}'.toLowerCase();
  if (const {'r18', 'r18g', 'nsfw', 'restricted'}.contains(rating)) return true;
  final images = s['images'];
  return images is List && images.any((i) => i is Map && i['label'] == 'nsfw');
}

String _str(Object? v) => v is String ? v : '';

/// 分类:取首个值的首段,认得就用,别名换算,其余归「随手分享」。
String communityCategoryOf(Object? value) {
  final first = value is List
      ? (value.isEmpty ? '' : '${value.first ?? ''}')
      : '${value ?? ''}';
  final raw = first.split('/').first.trim();
  if (communityCategories.contains(raw)) return raw;
  return _categoryAliases[raw.toLowerCase().replaceAll(RegExp(r'\s+'), '')] ??
      _defaultCategory;
}

/// 投稿图片地址 → 绝对 URL;认不出、不安全的返回空串(原站 communityMediaUrl):
/// 完整 / 协议相对 / 站内绝对路径按站点根解析;裸文件名挂到老桶的
/// `images/strings/` 下;别的协议和带 `..` 的一律不认。
String communityMediaUrl(Object? file) {
  final raw = file is String ? file.trim() : '';
  if (raw.isEmpty) return '';
  if (RegExp(r'^(https?:)?//', caseSensitive: false).hasMatch(raw) ||
      raw.startsWith('/')) {
    final u = Uri.tryParse(_site)?.resolve(raw);
    if (u == null || (u.scheme != 'http' && u.scheme != 'https')) return '';
    return u.toString();
  }
  if (RegExp(r'^[a-z][a-z0-9+.-]*:', caseSensitive: false).hasMatch(raw) ||
      raw.split('/').contains('..')) {
    return '';
  }
  return '$_stringsR2/images/strings/'
      '${raw.split('/').map(Uri.encodeComponent).join('/')}';
}

List<CodexCharacter> _characters(Object? v) => [
  if (v is List)
    for (final c in v)
      if (c is Map && c['prompt'] is String && '${c['prompt']}'.trim() != '')
        CodexCharacter(_str(c['label']), c['prompt'] as String),
];

CodexEntry? _entry(String id, Map s) {
  final topTags = _str(s['prompt']);
  final topNegative = _str(s['negative']);
  final topChars = _characters(s['characterPrompts']);

  // 先把每张图读成一行;逐图留参的(rawTag / negative / characterPrompts 任一
  // 出现)整组都按「自己的 ?? 投稿顶层」补齐,否则都不带,详情里统一用顶层。
  final rows =
      <
        ({
          String path,
          String? original,
          int? w,
          int? h,
          String? model,
          bool verified,
          String? tags,
          String? negative,
          List<CodexCharacter>? chars,
        })
      >[];
  var cover = 0;
  final rawImages = s['images'] is List ? s['images'] as List : const [];
  final coverIndex = s['coverIndex'] is num
      ? (s['coverIndex'] as num).toInt()
      : 0;
  for (var i = 0; i < rawImages.length; i++) {
    final v = rawImages[i];
    final item = v is String ? {'file': v} : (v is Map ? v : null);
    if (item == null) continue;
    final path = communityMediaUrl(item['file']);
    if (path.isEmpty) continue;
    final original = communityMediaUrl(item['original']);
    final hasOriginal = original.isNotEmpty && original != path;
    if (i == coverIndex) cover = rows.length;
    final params = hasOriginal ? item['params'] : null;
    rows.add((
      path: path,
      original: hasOriginal ? original : null,
      w: (item['width'] as num?)?.toInt(),
      h: (item['height'] as num?)?.toInt(),
      model: item['model'] is String && (item['model'] as String).isNotEmpty
          ? item['model'] as String
          : null,
      verified: params is Map && params['verified'] == true,
      tags: item['rawTag'] is String ? item['rawTag'] as String : null,
      negative: item['negative'] is String ? item['negative'] as String : null,
      chars: item['characterPrompts'] is List
          ? _characters(item['characterPrompts'])
          : null,
    ));
  }
  // 封面挪到第一张:详情从第一张看起,卡片也拿它当封面
  if (cover > 0 && cover < rows.length) rows.insert(0, rows.removeAt(cover));

  final perImage = rows.any(
    (r) => r.tags != null || r.negative != null || r.chars != null,
  );
  final images = [
    for (final r in rows)
      CodexImage(
        r.path,
        r.original,
        tags: perImage ? (r.tags ?? topTags) : null,
        negative: perImage ? (r.negative ?? topNegative) : null,
        characters: perImage ? (r.chars ?? topChars) : null,
      ),
  ];
  final first = rows.isEmpty ? null : rows.first;
  final head = images.isEmpty ? null : images.first;

  final models = <String>[
    if (_str(s['model']).isNotEmpty) _str(s['model']),
    for (final r in rows) ?r.model,
  ];
  final artists = <String>{
    for (final t in {topTags, for (final im in images) ?im.tags})
      ...communityPromptArtists(t),
  };
  final uid = s['authorUid'];
  final avatar = s['authorAvatar'] is Map ? s['authorAvatar'] as Map : null;
  int ms(Object? v) => v is num ? v.toInt() : 0;
  final published = ms(s['firstPublishedAt']) > 0
      ? ms(s['firstPublishedAt'])
      : ms(s['createdAt']);
  final likes = s['likeCount'] is num
      ? math.max(0, (s['likeCount'] as num).floor())
      : 0;
  final title = _str(s['title']).trim();

  return CodexEntry(
    id: id,
    title: title.isEmpty ? _defaultCategory : title,
    tags: head?.tags ?? topTags,
    negative: head?.negative ?? topNegative,
    path: [communityCategoryOf(s['category'])],
    image: first?.path,
    original: first?.original,
    imageWidth: first?.w,
    imageHeight: first?.h,
    images: images,
    characters: head?.characters ?? topChars,
    community: CommunityInfo(
      author: _str(s['submitter']).trim(),
      authorUid: uid is int && uid > 0 ? uid : null,
      authorUrl: _safeHttpUrl(_str(s['authorUrl'])),
      avatar: avatar?['kind'] == 'image'
          ? communityMediaUrl(avatar?['src'])
          : '',
      avatarPreset: avatar?['kind'] == 'preset'
          ? _str(avatar?['preset']).trim()
          : '',
      note: _str(s['comment']).trim(),
      models: models.toSet().toList(),
      artists: artists.toList(),
      verified: rows.any((r) => r.verified),
      featured: s['featured'] == true,
      featuredAt: ms(s['featuredAt']),
      publishedAt: published,
      likes: likes,
      topics: [
        if (s['tags'] is List)
          for (final t in s['tags'] as List)
            if ('$t'.trim().isNotEmpty) '$t'.trim(),
      ],
    ),
  );
}

String _safeHttpUrl(String s) {
  final u = Uri.tryParse(s.trim());
  return u != null &&
          (u.scheme == 'http' || u.scheme == 'https') &&
          u.hasAuthority
      ? u.toString()
      : '';
}

// ---- 画师 ----

final _artistPrefix = RegExp(r'artist\s*:', caseSensitive: false);
final _weightPrefix = RegExp(r'^-?\d+(?:\.\d+)?::');
final _sdWeightSuffix = RegExp(r':\s*-?\d+(?:\.\d+)?$');

/// 提示词里的画师名(`artist:xxx`),按首次出现去重。归一同原站 bareTag:
/// 剥权重与括号、`\(` 当字面括号、下划线当空格、小写 —— `0.5::artist:chen_bin::`
/// 与 `{artist:Chen Bin}` 是同一位。
List<String> communityPromptArtists(String prompt) {
  final out = <String>{};
  for (final piece in prompt.split(RegExp(r'[,，\n]'))) {
    for (final m in _artistPrefix.allMatches(piece)) {
      final name = _bare(piece.substring(m.end));
      if (name.isNotEmpty) out.add(name);
    }
  }
  return out.toList();
}

int _count(String s, String ch) {
  var n = 0;
  for (var i = 0; i < s.length; i++) {
    if (s[i] == ch) n++;
  }
  return n;
}

String _trimChars(String s, String chars) {
  var a = 0, b = s.length;
  while (a < b && chars.contains(s[a])) {
    a++;
  }
  while (b > a && chars.contains(s[b - 1])) {
    b--;
  }
  return s.substring(a, b);
}

String _bare(String piece) {
  var text = piece
      .replaceAll(RegExp(r'\\+\('), '\u0001')
      .replaceAll(RegExp(r'\\+\)'), '\u0002');
  for (var i = 0; i < 12; i++) {
    final before = text;
    text = text.trim().replaceFirst(_weightPrefix, '');
    // 名字后面紧跟的收组(`chen_bin::`、`name::}`)连同括号一起剥
    final close = text.indexOf('::');
    if (close >= 0) text = text.substring(0, close);
    text = _trimChars(text, '{}[]"');
    while (text.startsWith('(') && _count(text, '(') > _count(text, ')')) {
      text = text.substring(1);
    }
    while (text.endsWith(')') && _count(text, ')') > _count(text, '(')) {
      text = text.substring(0, text.length - 1);
    }
    text = text.replaceFirst(_sdWeightSuffix, '');
    if (text == before) break;
  }
  return text
      .replaceAll('\u0001', '(')
      .replaceAll('\u0002', ')')
      .replaceAll('_', ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim()
      .toLowerCase();
}

// ---- 排序与筛选 ----

/// 流式排序(原站 community-hub.js 的 sorts)。
enum CommunitySort { latest, likes, featured, random }

/// 侧栏那几组筛选:模型 / 画师 / 创作者(各单选)+ 仅看含原图参数。
/// 分类走法典通用的分类树,搜索走搜索框,都不在这里。
class CommunityFilter {
  const CommunityFilter({
    this.model = '',
    this.artist = '',
    this.author = '',
    this.authorName = '',
    this.paramsOnly = false,
  });

  final String model;
  final String artist;

  /// [CommunityInfo.authorKey];[authorName] 只给界面显示。
  final String author;
  final String authorName;
  final bool paramsOnly;

  int get count =>
      (model.isEmpty ? 0 : 1) +
      (artist.isEmpty ? 0 : 1) +
      (author.isEmpty ? 0 : 1) +
      (paramsOnly ? 1 : 0);

  bool get active => count > 0;

  bool accepts(CodexEntry e) {
    final c = e.community;
    if (c == null) return !active;
    return (model.isEmpty || c.models.contains(model)) &&
        (artist.isEmpty || c.artists.contains(artist)) &&
        (author.isEmpty || c.authorKey == author) &&
        (!paramsOnly || c.verified);
  }

  CommunityFilter copyWith({
    String? model,
    String? artist,
    String? author,
    String? authorName,
    bool? paramsOnly,
  }) => CommunityFilter(
    model: model ?? this.model,
    artist: artist ?? this.artist,
    author: author ?? this.author,
    authorName: authorName ?? this.authorName,
    paramsOnly: paramsOnly ?? this.paramsOnly,
  );
}

int _published(CodexEntry e) => e.community?.publishedAt ?? 0;

/// 新的在前;同时刻按 id 定序,免得每次刷新顺序乱跳。
int _newest(CodexEntry a, CodexEntry b) {
  final d = _published(b) - _published(a);
  return d != 0 ? d : a.id.compareTo(b.id);
}

/// 本周精选:进精选的时间(没有就退回公开时间)在七天内。
bool communityWeeklyPick(CodexEntry e, DateTime now) {
  final c = e.community;
  if (c == null || !c.featured) return false;
  final t = c.featuredAt > 0 ? c.featuredAt : c.publishedAt;
  return t >= now.millisecondsSinceEpoch - 7 * Duration.millisecondsPerDay;
}

/// 随机刷图的次序:按种子给每条算一个散列(原站 randomOrder,FNV 式)。
int _randomOrder(String id, int seed) {
  var v = seed & 0xffffffff;
  for (final ch in id.codeUnits) {
    v = ((v ^ ch) * 16777619) & 0xffffffff;
  }
  return v;
}

/// 排好序的一批(不改入参)。[sort] 为本周精选时顺带滤掉不在本周的。
List<CodexEntry> communityArrange(
  Iterable<CodexEntry> list,
  CommunitySort sort, {
  int seed = 0,
  DateTime? now,
}) {
  final at = now ?? DateTime.now();
  final out = [
    for (final e in list)
      if (sort != CommunitySort.featured || communityWeeklyPick(e, at)) e,
  ];
  switch (sort) {
    case CommunitySort.likes:
      out.sort((a, b) {
        final d = (b.community?.likes ?? 0) - (a.community?.likes ?? 0);
        return d != 0 ? d : _newest(a, b);
      });
    case CommunitySort.random:
      out.sort((a, b) {
        final d = _randomOrder(a.id, seed).compareTo(_randomOrder(b.id, seed));
        return d != 0 ? d : _newest(a, b);
      });
    case CommunitySort.latest:
    case CommunitySort.featured:
      out.sort(_newest);
  }
  return out;
}

/// 今日共创精选:精选里按 id 排好,按天轮换一张(原站同算法,同一天大家看到
/// 的是同一张)。没有带图的精选返回 null。
CodexEntry? communitySpotlight(List<CodexEntry> entries, DateTime now) {
  final picks = [
    for (final e in entries)
      if ((e.community?.featured ?? false) && e.hasImage) e,
  ]..sort((a, b) => a.id.compareTo(b.id));
  if (picks.isEmpty) return null;
  final day = now.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
  return picks[day % picks.length];
}

/// 搜索:逗号(全角半角都算)分开的每个条件都要命中;查标题、各张图的
/// 提示词与角色段、署名和说明,不分大小写。
bool communityMatches(CodexEntry e, String query) {
  final terms = [
    for (final t in _fold(query).split(RegExp(r'[,，]')))
      if (t.trim().isNotEmpty) t.trim(),
  ];
  if (terms.isEmpty) return true;
  final hay = _haystack[e] ??= _haystackOf(e);
  return terms.every(hay.contains);
}

final _haystack = Expando<String>();

String _haystackOf(CodexEntry e) => [
  e.title,
  e.tags,
  for (final c in e.characters) c.prompt,
  for (final im in e.images) ...[
    ?im.tags,
    ...?im.characters?.map((c) => c.prompt),
  ],
  e.community?.author ?? '',
  e.community?.note ?? '',
].map(_fold).join('\n');

/// 搜索用的写法归一:小写、下划线当空格(提示词里 `chen_bin` 和 `chen bin` 混着写)。
String _fold(String s) => s.toLowerCase().replaceAll('_', ' ');

/// 某一组筛选的候选:按出现的投稿数从多到少,同数按名字;取前 [limit] 个。
List<({String value, String label, int count})> communityFacet(
  List<CodexEntry> entries,
  Iterable<String> Function(CommunityInfo c) valuesOf, {
  String Function(CommunityInfo c, String value)? labelOf,
  int limit = 8,
}) {
  final counts = <String, int>{};
  final labels = <String, String>{};
  for (final e in entries) {
    final c = e.community;
    if (c == null) continue;
    for (final v in valuesOf(c).toSet()) {
      if (v.isEmpty) continue;
      counts[v] = (counts[v] ?? 0) + 1;
      labels.putIfAbsent(v, () => labelOf?.call(c, v) ?? v);
    }
  }
  final list = counts.entries.toList()
    ..sort((a, b) {
      final d = b.value - a.value;
      return d != 0 ? d : labels[a.key]!.compareTo(labels[b.key]!);
    });
  return [
    for (final kv in list.take(limit))
      (value: kv.key, label: labels[kv.key]!, count: kv.value),
  ];
}

/// 活跃创作者:按投稿数从多到少(同数按名字),匿名的不算。头像取这一批里
/// 第一次碰到的那条(接口按时间新的在前,就是最近一次投稿用的头像)。
List<({String key, String name, String avatar, String preset, int count})>
communityCreators(List<CodexEntry> entries, {int limit = 12}) {
  final counts = <String, int>{};
  final first = <String, CommunityInfo>{};
  for (final e in entries) {
    final c = e.community;
    if (c == null || c.author.isEmpty) continue;
    final k = c.authorKey;
    counts[k] = (counts[k] ?? 0) + 1;
    first.putIfAbsent(k, () => c);
  }
  final keys = counts.keys.toList()
    ..sort((a, b) {
      final d = counts[b]! - counts[a]!;
      return d != 0 ? d : first[a]!.author.compareTo(first[b]!.author);
    });
  return [
    for (final k in keys.take(limit))
      (
        key: k,
        name: first[k]!.author,
        avatar: first[k]!.avatar,
        preset: first[k]!.avatarPreset,
        count: counts[k]!,
      ),
  ];
}
