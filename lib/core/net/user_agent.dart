/// App 自报家门用的 User-Agent:全 App 只在这里拼。
///
/// Danbooru 在论坛公告「PSA for API users/developers: update your user agent」
/// 里要求调接口的程序在 UA 里写明「是谁的程序」:带上 `user #<账号 ID>`,形如
/// `MyDanbooruBot/0.1.0; user #123`。站方靠它把正常 App 和恶意爬虫分开(反爬
/// 收紧时不误伤),限流出问题也能找到人。
///
/// - 名字、版本、源码地址对所有站点都一样([kPlanaUserAgent]);
/// - `user #<id>` 只发给 donmai.us(Danbooru 接口和它的图床),别的站看不到这个账号;
/// - ID 是用户自己的:在线画廊「API Key」面板里填,填了用户名 + Key 会自动读出来
///   (见 `OnlineGalleryCredentials.danbooruUserId`)。源码里不写死任何人的 ID,
///   没有就不带 —— 冒用别人的 ID 站方会封整段 IP。
///
/// 只管「以 App 身份」发的请求。NAI 客户端照官网浏览器的 UA、AI 助手的网页搜索
/// 用不带身份的通用 UA,都是有意为之,不走这里。
library;

import '../app_info.dart';

/// 例:`Plana-App-iOS/1.2.5 (+https://github.com/StingGrey/Plana-App-ios)`。
const kPlanaUserAgent =
    'Plana-App-iOS/$kAppVersion (+https://github.com/$kIosReleaseRepo)';

/// donmai.us 本站与子域(danbooru.、safebooru.、cdn.…)。
bool isDonmaiHost(String host) {
  final h = host.toLowerCase();
  return h == 'donmai.us' || h.endsWith('.donmai.us');
}

/// 认 `123`、`#123`、`user #123`(从 Danbooru 页面上整段复制来的);
/// 认不出、不是正整数返回 null。
String? normalizeDanbooruUserId(String? raw) {
  final m = RegExp(
    r'^(?:user\s*)?#?\s*(\d{1,12})$',
    caseSensitive: false,
  ).firstMatch((raw ?? '').trim());
  final id = int.tryParse(m?.group(1) ?? '');
  return id == null || id <= 0 ? null : '$id';
}

/// 当前要写进 Danbooru UA 的账号 ID。
///
/// 由在线画廊凭据(`onlineGalleryCredentialsProvider`)读进来、保存时同步;
/// 图片缓存这类拿不到 Riverpod 的地方也要用,所以放成全局。空串 = 不带。
abstract final class DanbooruIdentity {
  static String _userId = '';

  static String get userId => _userId;

  /// 认不出的写法一律当没填。
  static set userId(String value) =>
      _userId = normalizeDanbooruUserId(value) ?? '';
}

/// 发给 Danbooru 的 UA:有 ID 时在 [kPlanaUserAgent] 后接 `; user #<id>`。
String danbooruUserAgent([String? userId]) {
  final id = normalizeDanbooruUserId(userId ?? DanbooruIdentity.userId);
  return id == null ? kPlanaUserAgent : '$kPlanaUserAgent; user #$id';
}

/// 按目标地址挑 UA:donmai.us 带账号 ID,其余只报 App 名和版本。
/// [url] 可以是 [Uri] 或字符串;解析不了按非 donmai 处理。
String userAgentFor(Object url) {
  final host = switch (url) {
    final Uri u => u.host,
    _ => Uri.tryParse('$url')?.host ?? '',
  };
  return isDonmaiHost(host) ? danbooruUserAgent() : kPlanaUserAgent;
}
