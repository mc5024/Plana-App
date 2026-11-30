/// S3 兼容对象存储的最小客户端:Cloudflare R2、Backblaze B2、MinIO、AWS S3 都认。
///
/// 只做云端图库用得上的五个动作(上传 / 下载 / 查在不在 / 删除 / 列目录),
/// 请求用 AWS Signature V4 在本机签名 —— 密钥不经过任何中转服务器,
/// 只发给用户自己填的那个存储服务。
///
/// 一个 [S3Client] 从头到尾用同一个 HTTP 客户端:连接(和 TLS 握手)复用,
/// 不再每个请求重新握一次手 —— 离存储服务远、走代理时,握手比传图本身还慢。
/// iOS 上是 URLSession 版(见 url_session.dart),跟随系统代理与证书设置。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io' show SocketException, HttpException;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'url_session.dart';

/// 一个存储桶的连接参数。
class S3Config {
  const S3Config({
    required this.endpoint,
    required this.bucket,
    required this.accessKeyId,
    required this.secretAccessKey,
    this.region = 'auto',
    this.virtualHosted = false,
  });

  /// 服务地址,只含协议、主机与端口(R2:`https://<账户 ID>.r2.cloudflarestorage.com`)。
  final Uri endpoint;
  final String bucket;
  final String accessKeyId;
  final String secretAccessKey;

  /// R2 固定 `auto`;AWS 填桶所在区域(`us-east-1` 等)。
  final String region;

  /// 桶名放进主机名(`<桶>.s3.amazonaws.com`)而不是路径。AWS 新建的桶只认这种;
  /// R2 / B2 / MinIO 两种都认,默认走路径式。
  final bool virtualHosted;
}

/// 列目录的一项。
class S3Object {
  const S3Object(this.key, this.size);

  final String key;
  final int size;
}

/// 存储服务返回的错误(或连不上)。[message] 已经是给人看的中文。
class S3Exception implements Exception {
  const S3Exception(this.message, {this.statusCode = 0, this.code = ''});

  final String message;

  /// HTTP 状态码;0 = 没拿到响应(断网、超时、域名解析失败)。
  final int statusCode;

  /// 服务端的错误码(`AccessDenied`、`NoSuchBucket`…)。
  final String code;

  /// 换个时间重试可能就好了:断网、超时、限流、服务端 5xx。
  bool get transient =>
      statusCode == 0 || statusCode == 429 || statusCode >= 500;

  @override
  String toString() => message;
}

/// 一个桶同时在路上的请求上限(上传、下载、列目录合计)。
const kS3MaxInFlight = 8;

/// 空内容的 sha256(GET / DELETE / 列目录的载荷哈希)。
const _emptySha256 =
    'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';

class S3Client {
  S3Client(
    this.config, {
    http.Client? client,
    DateTime Function()? now,
    this.maxInFlight = kS3MaxInFlight,
    Duration Function(int attempt)? backoff,
  }) : _injected = client,
       _now = now ?? DateTime.now,
       _backoff = backoff ?? _defaultBackoff,
       _gate = _Gate(maxInFlight);

  final S3Config config;

  /// 同时在路上的请求最多几个;多出来的在这里排队,排队不算进超时。
  final int maxInFlight;

  final http.Client? _injected;
  final DateTime Function() _now;
  final Duration Function(int attempt) _backoff;
  final _Gate _gate;
  http.Client? _own;

  http.Client get _http =>
      _injected ??
      (_own ??= useUrlSession
          ? newUrlSessionClient(maxConnectionsPerHost: maxInFlight)
          : http.Client());

  /// 关掉自己开的连接。传进来的 client 归调用方管,不关。
  void close() {
    _own?.close();
    _own = null;
  }

  /// 第 [attempt] 次重试前等多久:0.5 s、1.5 s,外加一点随机,别让并发的
  /// 几个请求同一时刻一起撞上去。
  static Duration _defaultBackoff(int attempt) => Duration(
    milliseconds: 500 * math.pow(3, attempt - 1).toInt() + _jitter.nextInt(250),
  );
  static final _jitter = math.Random();

  /// 上传。同一个 key 再传一次就是覆盖。返回服务端给的 ETag(去掉引号)。
  Future<String?> put(
    String key,
    Uint8List body, {
    String contentType = 'application/octet-stream',
  }) async {
    final res = await _send(
      'PUT',
      key,
      body: body,
      headers: {'content-type': contentType},
      timeout: _transferTimeout(body.length),
    );
    _check(res, key);
    return res.headers['etag']?.replaceAll('"', '');
  }

  /// 下载;对象不存在返回 null。[urgent]:有人正看着等(点开的大图、
  /// 历史栏的缩略图),排队时插到后台同步的请求前面。
  Future<Uint8List?> get(String key, {bool urgent = false}) async {
    final res = await _send(
      'GET',
      key,
      timeout: const Duration(minutes: 3),
      urgent: urgent,
    );
    if (res.statusCode == 404) return null;
    _check(res, key);
    return res.bodyBytes;
  }

  /// 对象大小;不存在返回 null。
  Future<int?> head(String key) async {
    final res = await _send('HEAD', key);
    if (res.statusCode == 404) return null;
    _check(res, key);
    return int.tryParse(res.headers['content-length'] ?? '') ?? 0;
  }

  /// 删除。本来就不存在也算成功(S3 对不存在的 key 删除也回 204)。
  Future<void> delete(String key) async {
    final res = await _send('DELETE', key);
    if (res.statusCode == 404) return;
    _check(res, key);
  }

  /// 列出 [prefix] 下的全部对象(自动翻页)。[limit] 给了就最多拿这么多。
  Future<List<S3Object>> list(String prefix, {int? limit}) async {
    final out = <S3Object>[];
    String? token;
    do {
      final query = <String, String>{
        'list-type': '2',
        'max-keys':
            '${limit == null ? 1000 : (limit - out.length).clamp(1, 1000)}',
        'prefix': prefix,
        'continuation-token': ?token,
      };
      final res = await _send('GET', null, query: query);
      _check(res, prefix);
      final page = parseListObjects(utf8.decode(res.bodyBytes));
      out.addAll(page.objects);
      token = page.nextToken;
      if (limit != null && out.length >= limit) break;
    } while (token != null);
    return out;
  }

  static Duration _transferTimeout(int bytes) =>
      Duration(seconds: 60 + bytes ~/ (64 * 1024));

  /// 请求地址:路径式 `<endpoint>/<桶>/<key>`,主机式 `<桶>.<host>/<key>`。
  /// [key] 为 null 时是桶本身(列目录)。
  Uri urlFor(String? key, [Map<String, String> query = const {}]) {
    final ep = config.endpoint;
    final host = config.virtualHosted ? '${config.bucket}.${ep.host}' : ep.host;
    final port = ep.hasPort ? ':${ep.port}' : '';
    final path = StringBuffer();
    if (!config.virtualHosted) path.write('/${s3Encode(config.bucket)}');
    if (key != null) {
      path.write('/${s3Encode(key, keepSlash: true)}');
    } else if (config.virtualHosted) {
      path.write('/');
    }
    final q = canonicalQuery(query);
    return Uri.parse('${ep.scheme}://$host$port$path${q.isEmpty ? '' : '?$q'}');
  }

  /// 给请求签名,返回要带上的头(含 Authorization)。公开给测试对照 botocore 的签名。
  Map<String, String> sign(
    String method,
    Uri url,
    String payloadSha256, {
    Map<String, String> query = const {},
  }) {
    final t = _now().toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    final date =
        '${t.year.toString().padLeft(4, '0')}${two(t.month)}${two(t.day)}';
    final amzDate = '${date}T${two(t.hour)}${two(t.minute)}${two(t.second)}Z';
    final host = url.hasPort ? '${url.host}:${url.port}' : url.host;
    final headers = <String, String>{
      'host': host,
      'x-amz-content-sha256': payloadSha256,
      'x-amz-date': amzDate,
    };
    final names = headers.keys.toList()..sort();
    final signedHeaders = names.join(';');
    final canonical = [
      method,
      url.path.isEmpty ? '/' : url.path,
      canonicalQuery(query),
      for (final n in names) '$n:${headers[n]!.trim()}',
      '',
      signedHeaders,
      payloadSha256,
    ].join('\n');
    final scope = '$date/${config.region}/s3/aws4_request';
    final toSign = [
      'AWS4-HMAC-SHA256',
      amzDate,
      scope,
      sha256.convert(utf8.encode(canonical)).toString(),
    ].join('\n');
    List<int> hmac(List<int> key, String data) =>
        Hmac(sha256, key).convert(utf8.encode(data)).bytes;
    var k = hmac(utf8.encode('AWS4${config.secretAccessKey}'), date);
    k = hmac(k, config.region);
    k = hmac(k, 's3');
    k = hmac(k, 'aws4_request');
    final signature = Hmac(sha256, k).convert(utf8.encode(toSign)).toString();
    return {
      'x-amz-content-sha256': payloadSha256,
      'x-amz-date': amzDate,
      'authorization':
          'AWS4-HMAC-SHA256 Credential=${config.accessKeyId}/$scope, '
          'SignedHeaders=$signedHeaders, Signature=$signature',
    };
  }

  Future<http.Response> _send(
    String method,
    String? key, {
    Uint8List? body,
    Map<String, String> headers = const {},
    Map<String, String> query = const {},
    Duration timeout = const Duration(seconds: 30),
    bool urgent = false,
  }) async {
    final url = urlFor(key, query);
    final payload = body ?? Uint8List(0);
    final hash = body == null || body.isEmpty
        ? _emptySha256
        : sha256.convert(body).toString();
    // 断网、超时、限流、5xx 最多再试两次,中间按 [_backoff] 等;五个动作都是
    // 幂等的,重放无害
    for (var attempt = 0; ; attempt++) {
      final last = attempt >= _retries;
      Duration? wait;
      Object? failure;
      await _gate.acquire(urgent: urgent);
      // 超时就真的掐掉这个请求,别让它在后台接着占带宽
      final abort = Completer<void>();
      try {
        final req =
            http.AbortableRequest(method, url, abortTrigger: abort.future)
              ..headers.addAll(headers)
              ..headers.addAll(sign(method, url, hash, query: query));
        if (payload.isNotEmpty) req.bodyBytes = payload;
        final res = await Future(
          () async => http.Response.fromStream(await _http.send(req)),
        ).timeout(timeout);
        if (last || !(res.statusCode == 429 || res.statusCode >= 500)) {
          return res;
        }
        wait = _retryAfter(res);
      } on TimeoutException {
        abort.complete();
        failure = const S3Exception('连接云端超时，请检查网络');
      } on SocketException catch (e) {
        failure = S3Exception('连不上云端：${e.message}');
      } on HttpException catch (e) {
        failure = S3Exception('连不上云端：${e.message}');
      } on http.ClientException catch (e) {
        failure = S3Exception('连不上云端：${e.message}');
      } finally {
        _gate.release();
      }
      if (failure != null && last) throw failure;
      await Future<void>.delayed(wait ?? _backoff(attempt + 1));
    }
  }

  static const _retries = 2;

  /// 429 / 503 带的 Retry-After(秒),最多听它等 10 秒。
  static Duration? _retryAfter(http.Response res) {
    final s = int.tryParse(res.headers['retry-after'] ?? '');
    if (s == null || s <= 0) return null;
    return Duration(seconds: math.min(s, 10));
  }

  void _check(http.Response res, String what) {
    if (res.statusCode >= 200 && res.statusCode < 300) return;
    final text = res.request?.method == 'HEAD'
        ? ''
        : utf8.decode(res.bodyBytes, allowMalformed: true);
    final code = _tag(text, 'Code') ?? '';
    final message = _tag(text, 'Message') ?? '';
    throw S3Exception(
      describeS3Error(res.statusCode, code, message),
      statusCode: res.statusCode,
      code: code,
    );
  }
}

/// 把服务端的错误码翻成能照着改的中文。
String describeS3Error(int status, String code, String message) {
  switch (code) {
    case 'InvalidAccessKeyId':
      return 'Access Key ID 不对，或者这把密钥已经被删了';
    case 'SignatureDoesNotMatch':
      return 'Secret Access Key 不对（签名对不上）';
    case 'NoSuchBucket':
      return '找不到这个存储桶，检查一下桶名和账户 ID';
    case 'AccessDenied':
      return '这把密钥没有这个桶的读写权限（R2 里要选「对象读和写」）';
    case 'RequestTimeTooSkewed':
      return '手机时间和标准时间差太多，打开「自动设置时间」后再试';
    case 'AuthorizationHeaderMalformed':
    case 'InvalidRegionName':
      return '区域（Region）不对；R2 填 auto';
    case 'InvalidBucketName':
      return '桶名格式不对';
  }
  if (status == 401 || status == 403) {
    return '没有权限（$status）${message.isEmpty ? '' : '：$message'}';
  }
  if (status == 404) return '地址不对，服务端说找不到（404）';
  if (status == 429) return '请求太频繁，稍后再试';
  if (status >= 500) return '云端服务暂时出错（$status），稍后再试';
  final detail = [code, message].where((s) => s.isNotEmpty).join('：');
  return '云端拒绝了请求（$status）${detail.isEmpty ? '' : '：$detail'}';
}

/// RFC 3986 编码:只留 `A-Z a-z 0-9 - _ . ~`(签名要求的口径,和 encodeComponent
/// 不完全一样 —— 它会留 `!*'()`)。[keepSlash] 用于对象 key 里的路径分隔。
String s3Encode(String s, {bool keepSlash = false}) {
  final b = StringBuffer();
  for (final byte in utf8.encode(s)) {
    final unreserved =
        (byte >= 0x41 && byte <= 0x5a) ||
        (byte >= 0x61 && byte <= 0x7a) ||
        (byte >= 0x30 && byte <= 0x39) ||
        byte == 0x2d ||
        byte == 0x5f ||
        byte == 0x2e ||
        byte == 0x7e ||
        (keepSlash && byte == 0x2f);
    if (unreserved) {
      b.writeCharCode(byte);
    } else {
      b.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    }
  }
  return b.toString();
}

/// 签名用的查询串:按编码后的键排序,键值都按 RFC 3986 编码。
String canonicalQuery(Map<String, String> query) {
  final pairs = [
    for (final e in query.entries) (s3Encode(e.key), s3Encode(e.value)),
  ]..sort((a, b) => a.$1.compareTo(b.$1));
  return [for (final p in pairs) '${p.$1}=${p.$2}'].join('&');
}

/// ListObjectsV2 的 XML:对象(key + 大小)和下一页的令牌。
({List<S3Object> objects, String? nextToken}) parseListObjects(String xml) {
  final objects = <S3Object>[];
  for (final m in RegExp(
    r'<Contents>(.*?)</Contents>',
    dotAll: true,
  ).allMatches(xml)) {
    final body = m.group(1)!;
    final key = _tag(body, 'Key');
    if (key == null) continue;
    objects.add(S3Object(key, int.tryParse(_tag(body, 'Size') ?? '') ?? 0));
  }
  final truncated = _tag(xml, 'IsTruncated') == 'true';
  final token = _tag(xml, 'NextContinuationToken');
  return (objects: objects, nextToken: truncated ? token : null);
}

String? _tag(String xml, String name) {
  final m = RegExp('<$name>(.*?)</$name>', dotAll: true).firstMatch(xml);
  return m == null ? null : _unescapeXml(m.group(1)!);
}

String _unescapeXml(String s) => s.contains('&')
    ? s
          .replaceAll('&lt;', '<')
          .replaceAll('&gt;', '>')
          .replaceAll('&quot;', '"')
          .replaceAll('&apos;', "'")
          .replaceAll('&#39;', "'")
          .replaceAll('&amp;', '&')
    : s;

/// 最多 [max] 个同时进去;多的按先来后到排队。
class _Gate {
  _Gate(this.max);

  final int max;
  var _busy = 0;
  final _waiters = Queue<Completer<void>>();

  /// 前台等着看的(见 [acquire] 的 urgent),先于 [_waiters] 放行,彼此按先来后到。
  final _urgent = Queue<Completer<void>>();

  /// [urgent] 的先放:前台等着看的图不该排在一整轮后台上传后面。
  Future<void> acquire({bool urgent = false}) {
    if (_busy < max) {
      _busy++;
      return Future.value();
    }
    final c = Completer<void>();
    (urgent ? _urgent : _waiters).add(c);
    return c.future;
  }

  /// 放一个出来:有人排队就直接把名额交给他。
  void release() {
    if (_urgent.isNotEmpty) {
      _urgent.removeFirst().complete();
    } else if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete();
    } else {
      _busy--;
    }
  }
}
