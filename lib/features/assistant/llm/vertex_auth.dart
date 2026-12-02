/// Vertex 的 OAuth 令牌:服务账号在本机签一个 JWT(RS256)去换,gcloud 用户凭据拿
/// refresh token 去换。令牌一小时有效,按凭据缓存,快到期才重换。
///
/// RS256 自己做(PKCS#8 / PKCS#1 私钥解析 + PKCS#1 v1.5 签名):现有的 `cryptography`
/// 包纯 Dart 实现里没有 RSA,为一个签名再加依赖不值。实现只有签名这一个方向,
/// 测试拿 openssl 签出来的结果逐字节对过。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;

import '../../../l10n/l10n.dart';
import '../domain/agent_event.dart' show AgentFailure;
import '../vertex.dart';

/// 调 Vertex 要的权限范围。
const _scope = 'https://www.googleapis.com/auth/cloud-platform';

/// 令牌离到期不到这么久就重换,免得发出去的路上过期。
const _margin = Duration(minutes: 5);

typedef _Token = ({String token, DateTime expiry});

final _cache = <String, _Token>{};
final _pending = <String, Future<_Token>>{};

/// 换令牌的时钟。测试里换掉。
DateTime Function() vertexClock = DateTime.now;

/// 清掉缓存的令牌(测试用;凭据改了不用清,缓存按凭据原文分)。
void clearVertexTokens() {
  _cache.clear();
  _pending.clear();
}

/// 这份凭据现在能用的令牌。缓存里有、离到期还远就直接给;同一份凭据同时要的
/// (一批几张图一起出)只换一次。失败抛 [AgentFailure]。
Future<String> vertexAccessToken(
  VertexCredential cred,
  http.Client client,
) async {
  final key = cred.raw;
  final hit = _cache[key];
  if (hit != null && vertexClock().add(_margin).isBefore(hit.expiry)) {
    return hit.token;
  }
  var running = _pending[key];
  if (running == null) {
    running = _exchange(cred, client);
    _pending[key] = running;
  }
  try {
    final t = await running;
    _cache[key] = t;
    return t.token;
  } finally {
    _pending.removeWhere((k, v) => k == key && identical(v, running));
  }
}

Future<_Token> _exchange(VertexCredential cred, http.Client client) async {
  final now = vertexClock();
  final Map<String, String> form;
  switch (cred.kind) {
    case VertexCredentialKind.serviceAccount:
      final String assertion;
      try {
        assertion = signServiceAccountJwt(cred, now);
      } on FormatException {
        throw AgentFailure(l10nNow.vertexBadPrivateKey, retryable: false);
      }
      form = {
        'grant_type': 'urn:ietf:params:oauth:grant-type:jwt-bearer',
        'assertion': assertion,
      };
    case VertexCredentialKind.authorizedUser:
      form = {
        'grant_type': 'refresh_token',
        'client_id': cred.clientId,
        'client_secret': cred.clientSecret,
        'refresh_token': cred.refreshToken,
      };
  }
  final http.Response resp;
  try {
    resp = await client
        .post(Uri.parse(cred.tokenUri), body: form)
        .timeout(const Duration(seconds: 30));
  } catch (e) {
    throw AgentFailure(l10nNow.vertexTokenFailed('$e'));
  }
  final body = utf8.decode(resp.bodyBytes);
  Object? j;
  try {
    j = jsonDecode(body);
  } catch (_) {}
  if (resp.statusCode < 200 || resp.statusCode >= 300) {
    // {"error":"invalid_grant","error_description":"Invalid JWT Signature."}
    final why = j is Map
        ? [
            j['error'],
            j['error_description'],
          ].whereType<String>().where((s) => s.isNotEmpty).join(': ')
        : '';
    // 凭据本身不对(4xx)重试也没用
    throw AgentFailure(
      l10nNow.vertexTokenFailed(
        'HTTP ${resp.statusCode} · ${why.isNotEmpty ? why : body.trim()}',
      ),
      retryable: resp.statusCode >= 500 || resp.statusCode == 429,
    );
  }
  final token = j is Map ? j['access_token'] : null;
  if (token is! String || token.isEmpty) {
    throw AgentFailure(l10nNow.vertexTokenFailed(body));
  }
  final secs = j is Map && j['expires_in'] is num
      ? (j['expires_in'] as num).toInt()
      : 3600;
  return (token: token, expiry: now.add(Duration(seconds: secs)));
}

/// 服务账号换令牌用的断言:`header.claims.signature`,一小时有效。
/// `iat` 往前拨半分钟:手机时间比 Google 快一点就会被拒成「还没生效」。
String signServiceAccountJwt(VertexCredential cred, DateTime now) {
  final iat = now.toUtc().millisecondsSinceEpoch ~/ 1000 - 30;
  final header = {
    'alg': 'RS256',
    'typ': 'JWT',
    if (cred.privateKeyId.isNotEmpty) 'kid': cred.privateKeyId,
  };
  final claims = {
    'iss': cred.clientEmail,
    'scope': _scope,
    'aud': cred.tokenUri,
    'iat': iat,
    'exp': iat + 3600,
  };
  String part(Object o) => _b64url(utf8.encode(jsonEncode(o)));
  final input = '${part(header)}.${part(claims)}';
  final sig = RsaPrivateKey.parsePem(cred.privateKey)
      .signSha256(utf8.encode(input));
  return '$input.${_b64url(sig)}';
}

String _b64url(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

/// RSA 私钥,只为签名。
class RsaPrivateKey {
  RsaPrivateKey({
    required this.n,
    required this.d,
    required this.p,
    required this.q,
    required this.dp,
    required this.dq,
    required this.qInv,
  });

  final BigInt n, d, p, q, dp, dq, qInv;

  /// 模数的字节数,签名就这么长。
  int get size => (n.bitLength + 7) >> 3;

  /// PEM:`BEGIN PRIVATE KEY`(PKCS#8,服务账号 JSON 里就是这种)或
  /// `BEGIN RSA PRIVATE KEY`(PKCS#1)。认不出抛 [FormatException]。
  static RsaPrivateKey parsePem(String pem) {
    final m = RegExp(
      r'-----BEGIN (RSA )?PRIVATE KEY-----([\s\S]*?)-----END (?:RSA )?PRIVATE KEY-----',
    ).firstMatch(pem);
    if (m == null) throw const FormatException('not a PEM private key');
    final Uint8List der;
    try {
      der = base64.decode(m.group(2)!.replaceAll(RegExp(r'\s'), ''));
    } on FormatException {
      throw const FormatException('bad base64 in private key');
    }
    return m.group(1) != null ? _fromPkcs1(der) : _fromPkcs8(der);
  }

  /// PrivateKeyInfo ::= SEQUENCE { version, AlgorithmIdentifier, OCTET STRING { RSAPrivateKey } }
  static RsaPrivateKey _fromPkcs8(Uint8List der) {
    final top = _Der(der).read(0x30);
    final r = _Der(top);
    r.read(0x02); // version
    final alg = r.read(0x30);
    // rsaEncryption 1.2.840.113549.1.1.1
    const rsaOid = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01];
    final oid = _Der(alg).read(0x06);
    if (oid.length != rsaOid.length ||
        !Iterable.generate(oid.length).every((i) => oid[i] == rsaOid[i])) {
      throw const FormatException('not an RSA key');
    }
    return _fromPkcs1(r.read(0x04));
  }

  /// RSAPrivateKey ::= SEQUENCE { version, n, e, d, p, q, dp, dq, qInv }
  static RsaPrivateKey _fromPkcs1(Uint8List der) {
    final r = _Der(_Der(der).read(0x30));
    BigInt next() => _unsigned(r.read(0x02));
    next(); // version
    final n = next();
    next(); // e
    return RsaPrivateKey(
      n: n,
      d: next(),
      p: next(),
      q: next(),
      dp: next(),
      dq: next(),
      qInv: next(),
    );
  }

  /// RSASSA-PKCS1-v1_5 + SHA-256。
  Uint8List signSha256(List<int> message) {
    const digestInfo = [
      0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, //
      0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20,
    ];
    final t = [...digestInfo, ...sha256.convert(message).bytes];
    final k = size;
    if (k < t.length + 11) throw const FormatException('key too short');
    final em = Uint8List(k)
      ..[1] = 0x01
      ..fillRange(2, k - t.length - 1, 0xff)
      ..setRange(k - t.length, k, t);
    final s = _crt(_unsigned(em));
    return _bytes(s, k);
  }

  /// m^d mod n,用中国剩余定理拆成两个一半长的模幂,快三四倍。
  BigInt _crt(BigInt m) {
    final m1 = m.modPow(dp, p);
    final m2 = m.modPow(dq, q);
    final h = (qInv * (m1 - m2)) % p;
    return m2 + h * q;
  }
}

BigInt _unsigned(List<int> bytes) {
  var v = BigInt.zero;
  for (final b in bytes) {
    v = (v << 8) | BigInt.from(b);
  }
  return v;
}

Uint8List _bytes(BigInt v, int length) {
  final out = Uint8List(length);
  var x = v;
  final mask = BigInt.from(0xff);
  for (var i = length - 1; i >= 0; i--) {
    out[i] = (x & mask).toInt();
    x = x >> 8;
  }
  return out;
}

/// 最小的 DER 读取:按次序取一个个 TLV,只看自己要的几种标签。
class _Der {
  _Der(this._b);

  final Uint8List _b;
  int _i = 0;

  /// 读下一项,标签不是 [tag] 抛 [FormatException]。返回内容部分。
  Uint8List read(int tag) {
    if (_i + 2 > _b.length || _b[_i] != tag) {
      throw const FormatException('malformed DER');
    }
    _i++;
    var len = _b[_i++];
    if (len & 0x80 != 0) {
      final n = len & 0x7f;
      if (n == 0 || n > 4 || _i + n > _b.length) {
        throw const FormatException('malformed DER');
      }
      len = 0;
      for (var k = 0; k < n; k++) {
        len = (len << 8) | _b[_i++];
      }
    }
    if (_i + len > _b.length) throw const FormatException('malformed DER');
    final v = Uint8List.sublistView(_b, _i, _i + len);
    _i += len;
    return v;
  }
}
