import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../app_info.dart' show kAppVersion;
import 'url_session.dart';

/// 后端请求携带的客户端版本头。
const kAppVersionHeader = 'X-App-Version';

/// 进程内共用的后端连接池(出图、查任务、标签补全/翻译都走它)。空闲 50s 关,
/// 赶在后端 nginx 的 keepalive_timeout(60s)之前。
final http.Client _sharedHttp = _BackendClient(
  IOClient(HttpClient()..idleTimeout = const Duration(seconds: 50)),
  closeInner: false,
);

/// iOS:共用的 URLSession 客户端套一层同样的版本头与关重定向规则。
final http.Client _sharedUrlSessionBackend = _BackendClient(
  sharedUrlSessionClient,
  closeInner: false,
);

/// 后端请求用的客户端:iOS 上是共用的 URLSession 客户端(见 url_session.dart);
/// 其余平台 `http.runWithClient` 换进来的替身(测试)优先,否则是共用池。
/// 对 `/api/` 路径自动附带 [kAppVersionHeader]。
http.Client backendHttpClient() {
  if (useUrlSession) return _sharedUrlSessionBackend;
  final c = http.Client();
  if (c is IOClient) {
    c.close();
    return _sharedHttp;
  }
  return _BackendClient(c, closeInner: true);
}

class _BackendClient extends http.BaseClient {
  _BackendClient(this._inner, {required this.closeInner});

  final http.Client _inner;
  final bool closeInner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final isApi = request.url.path.startsWith('/api/');
    if (isApi &&
        !request.headers.keys.any((k) => k.toLowerCase() == 'x-app-version')) {
      request.headers[kAppVersionHeader] = kAppVersion;
    }
    if (isApi ||
        request.headers.keys.any((k) => k.toLowerCase() == 'authorization')) {
      request.followRedirects = false;
    }
    return _inner.send(request);
  }

  @override
  void close() {
    if (closeInner) _inner.close();
  }
}
