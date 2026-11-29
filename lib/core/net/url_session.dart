/// iOS 上的 HTTP 走系统的 URLSession(cupertino_http),不走 dart:io 的 HttpClient。
///
/// 换过来图的是:
///  - HTTP/2 多路复用:官方与 Plana 后端都在 Cloudflare 后面,并行出图、图库缩略图
///    共用一条连接,不再一张图一次 TLS 握手;
///  - 跟随系统网络设置:Wi-Fi 里配的 HTTP 代理 / PAC、用户装的描述文件证书,
///    dart:io 一概不认;
///  - 由系统调度省电,低数据模式、蜂窝网络策略照系统的来。
///
/// 怎么接进来:`main()` 用 [http.runWithClient] 把 [newUrlSessionClient] 设成
/// 整个 App 的默认客户端 —— 各处 `http.Client()` / `http.get(...)` 不用改,
/// 拿到的就是 URLSession 版。长驻的池子(出图、后端)用 [sharedUrlSessionClient]。
///
/// 只认**真实**平台([Platform.isIOS]),不认 `debugDefaultTargetPlatformOverride`:
/// 测试在 Linux 上把目标平台改成 iOS 时,照样得走 dart:io(那里没有 Foundation)。
library;

import 'dart:io' show Platform;

import 'package:cupertino_http/cupertino_http.dart';
import 'package:http/http.dart' as http;

/// 这台机器上 HTTP 走不走 URLSession。
final bool useUrlSession = Platform.isIOS;

URLSessionConfiguration _config() =>
    URLSessionConfiguration.ephemeralSessionConfiguration()
      // 出图流在排队时可能很久不来一个字节;URLSession 默认 60 秒没收到数据就
      // 判超时(dart:io 没有这道限制),整体超时仍由各调用点的 .timeout 管
      ..timeoutIntervalForRequest = const Duration(minutes: 5)
      // 行为对齐 dart:io:不走系统 HTTP 缓存(远端图有自己的磁盘缓存,见
      // RemoteImageStore),也不存 Cookie(鉴权都走 Bearer 头)
      ..cache = null
      ..requestCachePolicy =
          NSURLRequestCachePolicy.NSURLRequestReloadIgnoringLocalCacheData
      ..httpCookieAcceptPolicy =
          NSHTTPCookieAcceptPolicy.NSHTTPCookieAcceptPolicyNever;

/// 新开一个独立会话的客户端。`close()` 只作废它自己的会话 —— AI 助手等处靠
/// 关客户端来中断请求,所以 [http.runWithClient] 的工厂每次都要给新的。
///
/// [maxConnectionsPerHost]:同一主机最多开几条连接(系统默认 iOS 是 4);只对
/// HTTP/1.1 有意义,HTTP/2 本来就一条连接多路复用。
http.Client newUrlSessionClient({int? maxConnectionsPerHost}) {
  final config = _config();
  if (maxConnectionsPerHost != null) {
    config.httpMaximumConnectionsPerHost = maxConnectionsPerHost;
  }
  return CupertinoClient.fromSessionConfiguration(config);
}

/// 进程内共用的 URLSession 客户端(出图、后端请求)。`close()` 不生效,
/// 各处照常 close 不会把别人的会话一起关掉。
final http.Client sharedUrlSessionClient = _KeepOpen(newUrlSessionClient());

class _KeepOpen extends http.BaseClient {
  _KeepOpen(this._inner);

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() {}
}
