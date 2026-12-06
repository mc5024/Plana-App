import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

import '../../core/auth/secure_storage.dart';
import '../../core/net/user_agent.dart';
import 'online_gallery_models.dart';

/// 在线画廊各来源的自填凭据。全部可选:不填就按匿名访问。
///
/// - Danbooru / Safebooru 同一套账号(donmai.us):用户名 + API Key,走 HTTP Basic;
///   另有账号数字 ID,只用来按站方要求写进 UA(见 core/net/user_agent.dart),
///   填了用户名 + Key 保存时自动读出,不填 Key 也能单独手填;
/// - Gelbooru:User ID + API Key,填了改走官方 DAPI(拿得到原图、尺寸、日期);
/// - AI TAG:站点本身没有开放 Key,它的接口被 Cloudflare 拦下时经 Jina Reader
///   中转,这里填的是 Jina 的 Key(匿名额度很低,刷快了会 429)。
class OnlineGalleryCredentials {
  const OnlineGalleryCredentials({
    this.danbooruLogin = '',
    this.danbooruApiKey = '',
    this.danbooruUserId = '',
    this.gelbooruUserId = '',
    this.gelbooruApiKey = '',
    this.jinaApiKey = '',
  });

  final String danbooruLogin;
  final String danbooruApiKey;

  /// Danbooru 账号的数字 ID(不是用户名),空串 = 没有。只进 UA,不参与鉴权。
  final String danbooruUserId;
  final String gelbooruUserId;
  final String gelbooruApiKey;
  final String jinaApiKey;

  bool get hasDanbooru =>
      danbooruLogin.trim().isNotEmpty && danbooruApiKey.trim().isNotEmpty;
  bool get hasGelbooru =>
      gelbooruUserId.trim().isNotEmpty && gelbooruApiKey.trim().isNotEmpty;
  bool get hasJina => jinaApiKey.trim().isNotEmpty;

  bool get isEmpty =>
      !hasDanbooru && !hasGelbooru && !hasJina && danbooruUserId.isEmpty;

  /// Danbooru 接口的 HTTP Basic 头值(`Basic base64(用户名:Key)`)。
  String get danbooruBasicAuth =>
      'Basic ${base64Encode(utf8.encode('${danbooruLogin.trim()}:${danbooruApiKey.trim()}'))}';

  /// 和 [other] 是不是同一个 Danbooru 账号(用户名不分大小写,Key 也得一样)。
  bool sameDanbooruAccount(OnlineGalleryCredentials other) =>
      danbooruLogin.trim().toLowerCase() ==
          other.danbooruLogin.trim().toLowerCase() &&
      danbooruApiKey.trim() == other.danbooruApiKey.trim();

  OnlineGalleryCredentials copyWith({String? danbooruUserId}) =>
      OnlineGalleryCredentials(
        danbooruLogin: danbooruLogin,
        danbooruApiKey: danbooruApiKey,
        danbooruUserId: danbooruUserId ?? this.danbooruUserId,
        gelbooruUserId: gelbooruUserId,
        gelbooruApiKey: gelbooruApiKey,
        jinaApiKey: jinaApiKey,
      );

  /// 这个来源用得上的凭据是否已填全。
  bool configuredFor(OnlineGallerySource source) => switch (source) {
    OnlineGallerySource.danbooru ||
    OnlineGallerySource.safebooru => hasDanbooru,
    OnlineGallerySource.gelbooru => hasGelbooru,
    OnlineGallerySource.aiTag => hasJina,
    OnlineGallerySource.codex => false,
  };

  /// 这个来源能不能填凭据(法典是本地内置数据,没有)。
  static bool supports(OnlineGallerySource source) =>
      source != OnlineGallerySource.codex;

  Map<String, String> toJson() => {
    if (danbooruLogin.trim().isNotEmpty) 'danbooruLogin': danbooruLogin.trim(),
    if (danbooruApiKey.trim().isNotEmpty)
      'danbooruApiKey': danbooruApiKey.trim(),
    if (danbooruUserId.isNotEmpty) 'danbooruUserId': danbooruUserId,
    if (gelbooruUserId.trim().isNotEmpty)
      'gelbooruUserId': gelbooruUserId.trim(),
    if (gelbooruApiKey.trim().isNotEmpty)
      'gelbooruApiKey': gelbooruApiKey.trim(),
    if (jinaApiKey.trim().isNotEmpty) 'jinaApiKey': jinaApiKey.trim(),
  };

  static OnlineGalleryCredentials fromJson(Object? raw) {
    if (raw is! Map) return const OnlineGalleryCredentials();
    String s(String key) => raw[key]?.toString().trim() ?? '';
    return OnlineGalleryCredentials(
      danbooruLogin: s('danbooruLogin'),
      danbooruApiKey: s('danbooruApiKey'),
      danbooruUserId: normalizeDanbooruUserId(s('danbooruUserId')) ?? '',
      gelbooruUserId: s('gelbooruUserId'),
      gelbooruApiKey: s('gelbooruApiKey'),
      jinaApiKey: s('jinaApiKey'),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is OnlineGalleryCredentials &&
      jsonEncode(toJson()) == jsonEncode(other.toJson());

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}

/// Gelbooru「我的账户 → 选项 → API Access Credentials」给的是一整串
/// `&api_key=…&user_id=…`;贴进任一格都能认出两项。认不出返回 null。
({String userId, String apiKey})? parseGelbooruCredentialString(String text) {
  final key = RegExp(r'api_key=([A-Za-z0-9]+)').firstMatch(text)?.group(1);
  final user = RegExp(r'user_id=(\d+)').firstMatch(text)?.group(1);
  if (key == null || user == null) return null;
  return (userId: user, apiKey: key);
}

/// 用这套用户名 + Key 问 Danbooru「我是谁」(`/profile.json`),拿账号数字 ID。
/// Key 不对、断网、超时一律 null,不抛。
typedef DanbooruUserIdLookup = Future<String?> Function(
  OnlineGalleryCredentials creds,
);

/// 测试换成假的,不上网。
final danbooruUserIdLookupProvider = Provider<DanbooruUserIdLookup>(
  (ref) => lookupDanbooruUserId,
);

Future<String?> lookupDanbooruUserId(
  OnlineGalleryCredentials creds, {
  http.Client? client,
}) async {
  if (!creds.hasDanbooru) return null;
  final c = client ?? http.Client();
  try {
    final r = await c
        .get(
          Uri.https('danbooru.donmai.us', '/profile.json', {'only': 'id'}),
          headers: {
            // 这一问还不知道是谁:不带 user #,免得换号时拿旧号的 ID 自报
            'User-Agent': kPlanaUserAgent,
            'Accept': 'application/json',
            'Authorization': creds.danbooruBasicAuth,
          },
        )
        .timeout(const Duration(seconds: 8));
    if (r.statusCode != 200) return null;
    final j = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
    return j is Map ? normalizeDanbooruUserId('${j['id'] ?? ''}') : null;
  } catch (_) {
    return null;
  } finally {
    if (client == null) c.close();
  }
}

final onlineGalleryCredentialsProvider =
    AsyncNotifierProvider<
      OnlineGalleryCredentialsNotifier,
      OnlineGalleryCredentials
    >(OnlineGalleryCredentialsNotifier.new);

class OnlineGalleryCredentialsNotifier
    extends AsyncNotifier<OnlineGalleryCredentials> {
  static const _key = 'online_gallery_credentials_v1';

  // 机密,进加密存储;必须走共享的 secureStorageProvider(见其注释)。
  FlutterSecureStorage get _storage => ref.read(secureStorageProvider);

  @override
  Future<OnlineGalleryCredentials> build() async {
    final c = await _read();
    DanbooruIdentity.userId = c.danbooruUserId;
    // 这版之前存的只有用户名 + Key:后台补问一次账号 ID,问到就存上
    if (c.hasDanbooru && c.danbooruUserId.isEmpty) {
      unawaited(_backfillUserId(c));
    }
    return c;
  }

  Future<OnlineGalleryCredentials> _read() async {
    try {
      final raw = await _storage.read(key: _key);
      if (raw == null || raw.isEmpty) return const OnlineGalleryCredentials();
      return OnlineGalleryCredentials.fromJson(jsonDecode(raw));
    } catch (_) {
      // Keystore 没就绪 / 读坏了:按没填过处理,画廊照常匿名可用。
      return const OnlineGalleryCredentials();
    }
  }

  Future<void> _backfillUserId(OnlineGalleryCredentials c) async {
    final id = await ref.read(danbooruUserIdLookupProvider)(c);
    if (id == null || !ref.mounted) return;
    await future; // 万一 build 还没交卷
    // 问的这一会儿用户在面板里改过了:以面板为准
    if (!ref.mounted || state.value != c) return;
    await _persist(c.copyWith(danbooruUserId: id));
  }

  /// 保存面板里填的凭据,返回实际存下的那份。
  ///
  /// 填了 Danbooru 用户名 + Key 时先问一次账号 ID:问到了以它为准(手填的写错了
  /// 也会被纠正);问不到又换了账号,就把旧账号的 ID 清掉,下次启动再补问 ——
  /// 宁可不带,也不能登着 B 号自报 A 号。
  Future<OnlineGalleryCredentials> save(OnlineGalleryCredentials next) async {
    if (next.hasDanbooru) {
      final before = state.value ?? const OnlineGalleryCredentials();
      final id = await ref.read(danbooruUserIdLookupProvider)(next);
      if (id != null) {
        next = next.copyWith(danbooruUserId: id);
      } else if (!next.sameDanbooruAccount(before) &&
          next.danbooruUserId == before.danbooruUserId) {
        next = next.copyWith(danbooruUserId: '');
      }
    }
    await _persist(next);
    return next;
  }

  Future<void> _persist(OnlineGalleryCredentials next) async {
    state = AsyncData(next);
    DanbooruIdentity.userId = next.danbooruUserId;
    try {
      if (next.isEmpty) {
        await _storage.delete(key: _key);
      } else {
        await _storage.write(key: _key, value: jsonEncode(next.toJson()));
      }
    } catch (_) {
      // 写不进去只影响下次冷启动,这一程照常能用
    }
  }
}
