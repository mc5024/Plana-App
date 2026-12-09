import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:http/http.dart' as http;

import '../../l10n/l10n.dart';
import '../store/app_stores.dart' show prefsStoreProvider;

/// 只读写本 App 自己在云端硬盘里的隐藏数据(appDataFolder)。
const kDriveScope = 'https://www.googleapis.com/auth/drive.appdata';

/// Google Cloud 里登记的 Web 客户端,安卓端拿它当 serverClientId。
const _kServerClientId =
    '934083553055-oqqtetb6os7k69dl5ccll3sks0b04khc.apps.googleusercontent.com';

const _kEmailKey = 'google_drive_email';

class DriveException implements Exception {
  const DriveException(this.message, {this.status, this.quotaFull = false});

  final String message;
  final int? status;
  final bool quotaFull;

  @override
  String toString() => message;
}

final googleDriveAuthProvider = NotifierProvider<GoogleDriveAuth, String?>(
  GoogleDriveAuth.new,
);

/// 连着的 Google 账号(邮箱;null = 没连)。
class GoogleDriveAuth extends Notifier<String?> {
  static Future<void>? _init;
  int _sessionRevision = 0;

  @visibleForTesting
  static void resetInitForTest() => _init = null;

  void _checkRevision(int revision) {
    if (revision != _sessionRevision) {
      throw DriveException(l10nNow.googleAccountChanged);
    }
  }

  /// 当前已连账号对应的本机备份作用域标识。
  String? get backupScope => state?.trim().toLowerCase();

  @override
  String? build() => ref.read(prefsStoreProvider).get(_kEmailKey);

  Future<void> _ready() {
    final existing = _init;
    if (existing != null) return existing;
    late final Future<void> f;
    f = GoogleSignIn.instance
        .initialize(serverClientId: _kServerClientId)
        .catchError((Object e, StackTrace st) {
          if (identical(_init, f)) _init = null;
          Error.throwWithStackTrace(e, st);
        });
    return _init = f;
  }

  /// 选账号并授权;用户取消返回 false。
  Future<bool> connect() async {
    final revision = ++_sessionRevision;
    try {
      await _ready();
      final account = await GoogleSignIn.instance.authenticate(
        scopeHint: const [kDriveScope],
      );
      await account.authorizationClient.authorizeScopes(const [kDriveScope]);
      _checkRevision(revision);
      await ref
          .read(prefsStoreProvider)
          .write(key: _kEmailKey, value: account.email);
      state = account.email;
      return true;
    } on GoogleSignInException catch (e) {
      if (e.code == GoogleSignInExceptionCode.canceled ||
          e.code == GoogleSignInExceptionCode.interrupted) {
        return false;
      }
      throw DriveException(_signInError(e));
    }
  }

  /// 撤销授权并忘掉账号;云端硬盘里的备份不动。
  Future<void> disconnect() async {
    _sessionRevision++;
    try {
      await _ready();
      if (state != null) {
        try {
          await token(interactive: false);
        } catch (_) {}
      }
      await GoogleSignIn.instance.disconnect();
    } catch (_) {} // 撤销失败(如没网)也照样在本机断开
    await ref.read(prefsStoreProvider).delete(key: _kEmailKey);
    state = null;
  }

  /// 访问令牌。[interactive] = 需要时弹授权,只能在前台由用户操作触发。
  Future<String> token({bool interactive = false}) async {
    final email = state;
    if (email == null) throw DriveException(l10nNow.googleNotConnected);
    final ClientAuthorizationTokenData? t;
    try {
      await _ready();
      t = await GoogleSignInPlatform.instance
          .clientAuthorizationTokensForScopes(
            ClientAuthorizationTokensForScopesParameters(
              request: AuthorizationRequestDetails(
                scopes: const [kDriveScope],
                userId: null,
                email: email,
                promptIfUnauthorized: interactive,
              ),
            ),
          );
    } on GoogleSignInException catch (e) {
      throw DriveException(_signInError(e));
    }
    if (t == null) throw DriveException(l10nNow.googleAuthExpired);
    return t.accessToken;
  }

  /// 接口说令牌无效时丢掉缓存里的这个,下次重新取。
  Future<void> dropToken(String token) async {
    try {
      await GoogleSignInPlatform.instance.clearAuthorizationToken(
        ClearAuthorizationTokenParams(accessToken: token),
      );
    } catch (_) {}
  }

  static String _signInError(GoogleSignInException e) {
    final why = e.description ?? e.code.name;
    return switch (e.code) {
      GoogleSignInExceptionCode.canceled => l10nNow.cancelled,
      GoogleSignInExceptionCode.clientConfigurationError ||
      GoogleSignInExceptionCode.providerConfigurationError =>
        l10nNow.googleSignInUnavailable(why),
      _ => l10nNow.googleSignInFailed(why),
    };
  }
}

/// [props] 是建文件时附上的 appProperties。
typedef DriveFile = ({
  String id,
  String name,
  int size,
  Map<String, String> props,
});

abstract interface class DriveFiles {
  void close();
  Future<List<DriveFile>> list({String? nameContains});
  Future<int?> free();
  Future<String> createBytes(
    String name,
    Uint8List bytes, {
    String mime = 'application/octet-stream',
    Map<String, String>? props,
    void Function(int sent)? onSent,
  });
  Future<String> createFile(
    String name,
    File file, {
    String mime = 'application/octet-stream',
    void Function(int sent)? onSent,
  });
  Future<Uint8List> download(String id);
  Future<void> delete(String id);
}

/// 云端硬盘隐藏数据区的文件接口。令牌失效自动换一次。
class DriveClient implements DriveFiles {
  /// [interactive] = 第一次取令牌时允许弹授权(用户刚点过按钮)。
  DriveClient(this._auth, {this._interactive = false, http.Client? httpClient})
    : _revision = _auth._sessionRevision,
      _http = _NoRedirectDriveClient(httpClient ?? http.Client());

  final GoogleDriveAuth _auth;
  final int _revision;
  bool _interactive;
  String? _token;
  final http.Client _http;

  static const _api = 'https://www.googleapis.com/drive/v3';
  static const _upload = 'https://www.googleapis.com/upload/drive/v3/files';

  /// 超过这个大小分段续传。
  static const _single = 5 << 20;

  /// 每段大小(须是 256KB 的整数倍)。
  static const _chunk = 8 << 20;

  @override
  void close() => _http.close();

  Future<http.Response> _send(
    Future<http.Response> Function(Map<String, String> auth) request, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    for (var attempt = 0; ; attempt++) {
      _auth._checkRevision(_revision);
      final token = _token ??= await _auth.token(interactive: _interactive);
      _auth._checkRevision(_revision);
      _interactive = false;
      final http.Response r;
      try {
        r = await request({'Authorization': 'Bearer $token'}).timeout(timeout);
      } on TimeoutException {
        throw DriveException(l10nNow.googleConnectTimeout);
      } catch (_) {
        throw DriveException(l10nNow.googleUnreachable);
      }
      _auth._checkRevision(_revision);
      if (r.statusCode == 401 && attempt == 0) {
        await _auth.dropToken(token);
        _token = null;
        continue;
      }
      if ((r.statusCode >= 200 && r.statusCode < 300) || r.statusCode == 308) {
        return r;
      }
      final err = _errDetail(r);
      throw DriveException(
        err.message,
        status: r.statusCode,
        quotaFull: err.quotaFull,
      );
    }
  }

  static ({String message, bool quotaFull}) _errDetail(http.Response r) {
    var reason = '';
    try {
      final e = (jsonDecode(r.body) as Map)['error'] as Map;
      reason = '${((e['errors'] as List?)?.firstOrNull as Map?)?['reason']}';
    } catch (_) {}
    return switch (reason) {
      'storageQuotaExceeded' => (
        message: l10nNow.driveQuotaFull,
        quotaFull: true,
      ),
      'rateLimitExceeded' || 'userRateLimitExceeded' => (
        message: l10nNow.driveRateLimited,
        quotaFull: false,
      ),
      _ => (
        message: l10nNow.driveHttpError(r.statusCode),
        quotaFull: r.statusCode == 413,
      ),
    };
  }

  static Duration _sendTimeout(int bytes) =>
      Duration(seconds: 60 + bytes ~/ 50000);

  /// 隐藏数据区的全部文件;[nameContains] 只列名字含它的。
  @override
  Future<List<DriveFile>> list({String? nameContains}) async {
    final out = <DriveFile>[];
    String? page;
    do {
      final q = {
        'spaces': 'appDataFolder',
        'fields': 'nextPageToken,files(id,name,size,appProperties)',
        'pageSize': '1000',
        if (nameContains != null) 'q': "name contains '$nameContains'",
        'pageToken': ?page,
      };
      final r = await _send(
        (h) => _http.get(
          Uri.parse('$_api/files').replace(queryParameters: q),
          headers: h,
        ),
      );
      final j = jsonDecode(r.body) as Map<String, dynamic>;
      for (final f in (j['files'] as List?) ?? const []) {
        if (f is! Map) continue;
        out.add((
          id: '${f['id']}',
          name: '${f['name']}',
          size: int.tryParse('${f['size']}') ?? 0,
          props: {
            for (final e in ((f['appProperties'] as Map?) ?? const {}).entries)
              '${e.key}': '${e.value}',
          },
        ));
      }
      page = j['nextPageToken'] as String?;
    } while (page != null);
    return out;
  }

  /// 剩余空间(字节);null = 不限。
  @override
  Future<int?> free() async {
    final r = await _send(
      (h) => _http.get(
        Uri.parse('$_api/about?fields=storageQuota(limit,usage)'),
        headers: h,
      ),
    );
    final q = (jsonDecode(r.body) as Map)['storageQuota'] as Map?;
    final limit = int.tryParse('${q?['limit']}');
    if (limit == null) return null;
    return limit - (int.tryParse('${q?['usage']}') ?? 0);
  }

  /// 新建文件,返回 id。[props] 附在文件上(列文件时能读到),[onSent] 报已传字节。
  @override
  Future<String> createBytes(
    String name,
    Uint8List bytes, {
    String mime = 'application/octet-stream',
    Map<String, String>? props,
    void Function(int sent)? onSent,
  }) => _create(
    name,
    bytes.length,
    (offset, n) async => Uint8List.sublistView(bytes, offset, offset + n),
    mime,
    props,
    onSent,
  );

  @override
  Future<String> createFile(
    String name,
    File file, {
    String mime = 'application/octet-stream',
    void Function(int sent)? onSent,
  }) async {
    final raf = await file.open();
    try {
      return await _create(
        name,
        await raf.length(),
        (offset, n) async {
          await raf.setPosition(offset);
          return raf.read(n);
        },
        mime,
        null,
        onSent,
      );
    } finally {
      await raf.close();
    }
  }

  Future<String> _create(
    String name,
    int size,
    Future<Uint8List> Function(int offset, int n) read,
    String mime,
    Map<String, String>? props,
    void Function(int sent)? onSent,
  ) async {
    final meta = jsonEncode({
      'name': name,
      'parents': ['appDataFolder'],
      'appProperties': ?props,
    });
    if (size <= _single) {
      final boundary = 'plana${DateTime.now().microsecondsSinceEpoch}';
      final body =
          (BytesBuilder(copy: false)
                ..add(
                  utf8.encode(
                    '--$boundary\r\n'
                    'Content-Type: application/json; charset=UTF-8\r\n\r\n'
                    '$meta\r\n'
                    '--$boundary\r\nContent-Type: $mime\r\n\r\n',
                  ),
                )
                ..add(await read(0, size))
                ..add(utf8.encode('\r\n--$boundary--')))
              .takeBytes();
      final r = await _send(
        (h) => _http.post(
          Uri.parse('$_upload?uploadType=multipart&fields=id'),
          headers: {
            ...h,
            'Content-Type': 'multipart/related; boundary=$boundary',
          },
          body: body,
        ),
        timeout: _sendTimeout(body.length),
      );
      return _done(r, size, onSent);
    }

    final init = await _send(
      (h) => _http.post(
        Uri.parse('$_upload?uploadType=resumable&fields=id'),
        headers: {
          ...h,
          'Content-Type': 'application/json; charset=UTF-8',
          'X-Upload-Content-Type': mime,
          'X-Upload-Content-Length': '$size',
        },
        body: meta,
      ),
    );
    final session = init.headers['location'];
    if (session == null) throw DriveException(l10nNow.driveNoUploadUrl);
    final sessionUri = validateUploadSessionUri(session);
    var offset = 0;
    var retries = 0;
    while (true) {
      final n = min(_chunk, size - offset);
      final chunk = await read(offset, n);
      final http.Response r;
      try {
        r = await _send(
          (h) => _http.put(
            sessionUri,
            headers: {
              ...h,
              'Content-Range': 'bytes $offset-${offset + n - 1}/$size',
            },
            body: chunk,
          ),
          timeout: _sendTimeout(n),
        );
      } on DriveException catch (e) {
        // 断网 / 超时:问一下传到哪了,从那接着传
        if (e.status != null || ++retries > 3) rethrow;
        final s = await _send(
          (h) => _http.put(
            sessionUri,
            headers: {...h, 'Content-Range': 'bytes */$size'},
          ),
        );
        if (s.statusCode != 308) return _done(s, size, onSent);
        offset = _rangeEnd(s.headers['range']);
        continue;
      }
      if (r.statusCode != 308) return _done(r, size, onSent);
      offset = _rangeEnd(r.headers['range']);
      onSent?.call(offset);
    }
  }

  /// 校验分段上传会话地址:只允许 HTTPS 且主机属于 googleapis.com。
  @visibleForTesting
  static Uri validateUploadSessionUri(String raw) {
    final uri = Uri.tryParse(raw);
    final host = uri?.host.toLowerCase() ?? '';
    final validHost =
        host == 'googleapis.com' ||
        (host.length > '.googleapis.com'.length &&
            host.endsWith('.googleapis.com') &&
            !host.startsWith('.'));
    if (uri == null ||
        !uri.hasScheme ||
        uri.scheme.toLowerCase() != 'https' ||
        uri.userInfo.isNotEmpty ||
        !validHost) {
      throw DriveException(l10nNow.driveBadUploadUrl);
    }
    return uri;
  }

  static String _done(
    http.Response r,
    int size,
    void Function(int sent)? onSent,
  ) {
    onSent?.call(size);
    return '${(jsonDecode(r.body) as Map)['id']}';
  }

  /// 「bytes=0-524287」→ 下一段起点;没有 = 一个字节都没收到。
  static int _rangeEnd(String? range) {
    final end = int.tryParse(range?.split('-').last ?? '');
    return end == null ? 0 : end + 1;
  }

  @override
  Future<Uint8List> download(String id) async => (await _send(
    (h) => _http.get(Uri.parse('$_api/files/$id?alt=media'), headers: h),
    timeout: const Duration(minutes: 5),
  )).bodyBytes;

  /// 使用 Drive v2 文件 ETag 条件替换密钥文件,避免并发修改口令互相覆盖。
  Future<void> replaceEnvelope(
    String id,
    Uint8List expected,
    Uint8List next,
  ) async {
    final metadata = await _send(
      (h) => _http.get(
        Uri.https('www.googleapis.com', '/drive/v2/files/$id', {
          'fields': 'etag',
        }),
        headers: h,
      ),
    );
    final etag = (jsonDecode(metadata.body) as Map)['etag'];
    if (etag is! String ||
        etag.isEmpty ||
        !listEquals(await download(id), expected)) {
      throw DriveException(l10nNow.driveSyncChanged, status: 412);
    }
    await _send(
      (h) => _http.put(
        Uri.https('www.googleapis.com', '/upload/drive/v2/files/$id', {
          'uploadType': 'media',
          'newRevision': 'false',
        }),
        headers: {
          ...h,
          'If-Match': etag,
          'Content-Type': 'application/octet-stream',
        },
        body: next,
      ),
    );
  }

  @override
  Future<void> delete(String id) async {
    try {
      await _send(
        (h) => _http.delete(Uri.parse('$_api/files/$id'), headers: h),
      );
    } on DriveException catch (e) {
      if (e.status != 404) rethrow;
    }
  }
}

class _NoRedirectDriveClient extends http.BaseClient {
  _NoRedirectDriveClient(this._inner);

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    request.followRedirects = false;
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}
