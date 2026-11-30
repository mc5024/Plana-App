import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:plana_app/core/net/s3_client.dart';

/// 签名的期望值由 botocore 1.44(AWS 官方 Python SDK)的 S3SigV4Auth 在同一时刻、
/// 同一把示例密钥下算出,用来钉住规范请求的每个细节(路径编码、查询排序、头)。
const _akid = 'AKIAIOSFODNN7EXAMPLE';
const _secret = 'wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY';
final _at = DateTime.utc(2026, 11, 29, 14, 5, 9);

S3Client _r2({http.Client? client}) => S3Client(
  S3Config(
    endpoint: Uri.parse('https://abc123.r2.cloudflarestorage.com'),
    bucket: 'my-bucket',
    accessKeyId: _akid,
    secretAccessKey: _secret,
  ),
  client: client,
  now: () => _at,
);

String _sigOf(Map<String, String> headers) =>
    RegExp(r'Signature=([0-9a-f]+)')
        .firstMatch(headers['authorization']!)!
        .group(1)!;

String _sha(List<int> b) => sha256.convert(b).toString();

void main() {
  group('SigV4 签名与 botocore 一致', () {
    test('GET 对象', () {
      final c = _r2();
      final url = c.urlFor(
        'plana/images/Plana_20261129_140100_0123456789abcdef.png',
      );
      expect(
        url.toString(),
        'https://abc123.r2.cloudflarestorage.com/my-bucket/plana/images/'
        'Plana_20261129_140100_0123456789abcdef.png',
      );
      final h = c.sign('GET', url, _sha([]));
      expect(h['x-amz-date'], '20261129T140509Z');
      expect(
        h['authorization'],
        startsWith(
          'AWS4-HMAC-SHA256 Credential=$_akid/20261129/auto/s3/aws4_request, '
          'SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=',
        ),
      );
      expect(
        _sigOf(h),
        '27594ec523234d3a389eadf6b6efe0ad91066d61037f40b2a206e9a0cf615a78',
      );
    });

    test('PUT 带内容', () {
      final c = _r2();
      final url = c.urlFor('plana/meta/a.json');
      final h = c.sign('PUT', url, _sha(utf8.encode('{"v":1}')));
      expect(
        _sigOf(h),
        'fad7a40ed504d0834c8d1d0cbc36aad62094c4c85d5a949bebb7f236bed55c2f',
      );
    });

    test('列目录:查询串排序、斜杠和等号要编码', () {
      final c = _r2();
      final query = {
        'list-type': '2',
        'max-keys': '1000',
        'prefix': 'plana/meta/',
        'continuation-token': '1/abc==',
      };
      final url = c.urlFor(null, query);
      expect(
        url.toString(),
        'https://abc123.r2.cloudflarestorage.com/my-bucket?'
        'continuation-token=1%2Fabc%3D%3D&list-type=2&max-keys=1000'
        '&prefix=plana%2Fmeta%2F',
      );
      final h = c.sign('GET', url, _sha([]), query: query);
      expect(
        _sigOf(h),
        '6b594a4ee2648964833063b87e904acaef6b7964a11282163340de50f57f57b5',
      );
    });

    test('DELETE', () {
      final c = _r2();
      final h = c.sign('DELETE', c.urlFor('plana/thumbs/a.jpg'), _sha([]));
      expect(
        _sigOf(h),
        'f0518276d2772c7e525b9de11a0678fc48c027bd1e19926feb2bf042b5f08726',
      );
    });

    test('key 里有中文、空格和加号', () {
      final c = _r2();
      final url = c.urlFor('图库 x/a+b.png');
      expect(url.path, '/my-bucket/%E5%9B%BE%E5%BA%93%20x/a%2Bb.png');
      final h = c.sign('GET', url, _sha([]));
      expect(
        _sigOf(h),
        'a3b6f8f89ea65d359ff2bf13325008ad985dddec7c60da70304ea57b371021f3',
      );
    });

    test('AWS 主机式地址 + 区域', () {
      final c = S3Client(
        S3Config(
          endpoint: Uri.parse('https://s3.us-west-2.amazonaws.com'),
          bucket: 'my-bucket',
          accessKeyId: _akid,
          secretAccessKey: _secret,
          region: 'us-west-2',
          virtualHosted: true,
        ),
        now: () => _at,
      );
      final url = c.urlFor('plana/x.png');
      expect(
        url.toString(),
        'https://my-bucket.s3.us-west-2.amazonaws.com/plana/x.png',
      );
      expect(
        _sigOf(c.sign('HEAD', url, _sha([]))),
        '18e90e301d7dd3e4edc7ee1acfa6c2c8adb0abe41762788a57cd59c78c1dd732',
      );
    });
  });

  test('列目录 XML:翻页令牌、转义的 key', () {
    const xml =
        '<?xml version="1.0" encoding="UTF-8"?><ListBucketResult>'
        '<IsTruncated>true</IsTruncated>'
        '<Contents><Key>plana/meta/a&amp;b.json</Key><Size>12</Size></Contents>'
        '<Contents><Key>plana/meta/c.json</Key><Size>34</Size></Contents>'
        '<NextContinuationToken>tok==</NextContinuationToken>'
        '</ListBucketResult>';
    final page = parseListObjects(xml);
    expect(
      [for (final o in page.objects) o.key],
      ['plana/meta/a&b.json', 'plana/meta/c.json'],
    );
    expect([for (final o in page.objects) o.size], [12, 34]);
    expect(page.nextToken, 'tok==');
    expect(
      parseListObjects('<IsTruncated>false</IsTruncated>').nextToken,
      isNull,
    );
  });

  test('请求带签名头;错误码翻成中文;404 当不存在', () async {
    final seen = <http.Request>[];
    final c = _r2(
      client: MockClient((req) async {
        seen.add(req);
        if (req.url.path.endsWith('/missing.png')) {
          return http.Response('<Error><Code>NoSuchKey</Code></Error>', 404);
        }
        if (req.url.path.endsWith('/denied.png')) {
          return http.Response(
            '<Error><Code>AccessDenied</Code><Message>no</Message></Error>',
            403,
          );
        }
        return http.Response.bytes([1, 2, 3], 200, headers: {'etag': '"abc"'});
      }),
    );
    expect(await c.put('k.png', Uint8List.fromList([9])), 'abc');
    expect(seen.last.method, 'PUT');
    expect(seen.last.headers['authorization'], contains('Signature='));
    expect(seen.last.headers['x-amz-content-sha256'], _sha([9]));
    expect(seen.last.headers['content-type'], 'application/octet-stream');
    expect(await c.get('missing.png'), isNull);
    expect(await c.get('ok.png'), [1, 2, 3]);
    await expectLater(
      c.get('denied.png'),
      throwsA(
        isA<S3Exception>()
            .having((e) => e.code, 'code', 'AccessDenied')
            .having((e) => e.message, 'message', contains('读写权限')),
      ),
    );
  });

  test('5xx 重试一次', () async {
    var calls = 0;
    final c = _r2(
      client: MockClient((req) async {
        calls++;
        return calls == 1
            ? http.Response('', 503)
            : http.Response.bytes([7], 200);
      }),
    );
    expect(await c.get('a'), [7]);
    expect(calls, 2);
  });

  S3Client fast(http.Client client, {int maxInFlight = kS3MaxInFlight}) =>
      S3Client(
        S3Config(
          endpoint: Uri.parse('https://abc123.r2.cloudflarestorage.com'),
          bucket: 'my-bucket',
          accessKeyId: _akid,
          secretAccessKey: _secret,
        ),
        client: client,
        now: () => _at,
        maxInFlight: maxInFlight,
        backoff: (_) => Duration.zero,
      );

  test('5xx / 断网最多再试两次,还不行才报错', () async {
    var calls = 0;
    var c = fast(
      MockClient((req) async {
        calls++;
        return calls < 3
            ? http.Response('', 503)
            : http.Response.bytes([7], 200);
      }),
    );
    expect(await c.get('a'), [7]);
    expect(calls, 3);

    calls = 0;
    c = fast(
      MockClient((req) async {
        calls++;
        return http.Response('', 500);
      }),
    );
    await expectLater(
      c.get('a'),
      throwsA(isA<S3Exception>().having((e) => e.statusCode, 'status', 500)),
    );
    expect(calls, 3);

    calls = 0;
    c = fast(
      MockClient((req) async {
        calls++;
        throw http.ClientException('reset');
      }),
    );
    await expectLater(
      c.get('a'),
      throwsA(
        isA<S3Exception>()
            .having((e) => e.transient, 'transient', isTrue)
            .having((e) => e.message, 'message', contains('reset')),
      ),
    );
    expect(calls, 3);
  });

  test('403 之类不重试', () async {
    var calls = 0;
    final c = fast(
      MockClient((req) async {
        calls++;
        return http.Response('<Error><Code>AccessDenied</Code></Error>', 403);
      }),
    );
    await expectLater(c.get('a'), throwsA(isA<S3Exception>()));
    expect(calls, 1);
  });

  test('同时在路上的请求不超过上限,多的排队', () async {
    var active = 0, peak = 0;
    final c = fast(
      MockClient((req) async {
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        active--;
        return http.Response.bytes([1], 200);
      }),
      maxInFlight: 3,
    );
    final got = await Future.wait([for (var i = 0; i < 10; i++) c.get('k$i')]);
    expect(got, everyElement([1]));
    expect(peak, 3);
  });

  test('前台等着看的 GET 插到排队的后台请求前面', () async {
    final started = <String>[];
    final c = fast(
      MockClient((req) async {
        started.add(req.url.pathSegments.last);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        return http.Response.bytes([1], 200);
      }),
      maxInFlight: 1,
    );
    await Future.wait([
      c.get('a'),
      c.get('b'),
      c.get('c'),
      c.get('x', urgent: true),
      c.get('y', urgent: true),
    ]);
    expect(started, ['a', 'x', 'y', 'b', 'c']);
  });

  test('列目录自动翻页', () async {
    final c = _r2(
      client: MockClient((req) async {
        final token = req.url.queryParameters['continuation-token'];
        if (token == null) {
          return http.Response(
            '<ListBucketResult><IsTruncated>true</IsTruncated>'
            '<Contents><Key>p/a</Key><Size>1</Size></Contents>'
            '<NextContinuationToken>t2</NextContinuationToken>'
            '</ListBucketResult>',
            200,
          );
        }
        expect(token, 't2');
        return http.Response(
          '<ListBucketResult><IsTruncated>false</IsTruncated>'
          '<Contents><Key>p/b</Key><Size>2</Size></Contents>'
          '</ListBucketResult>',
          200,
        );
      }),
    );
    final all = await c.list('p/');
    expect([for (final o in all) o.key], ['p/a', 'p/b']);
  });
}
