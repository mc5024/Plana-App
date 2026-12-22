import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:msgpack_dart/msgpack_dart.dart' as msgpack;

import 'package:plana_app/core/auth/auth_mode.dart';
import 'package:plana_app/core/auth/credential_store.dart';
import 'package:plana_app/core/auth/nai_credential_login.dart';
import 'package:plana_app/core/auth/nai_keys.dart';
import 'package:plana_app/core/auth/secure_storage.dart';
import 'package:plana_app/core/net/anlas_provider.dart';
import 'package:plana_app/core/net/backend_client.dart';
import 'package:plana_app/core/net/backend_http.dart';
import 'package:plana_app/core/net/gen_abort.dart';
import 'package:plana_app/core/net/google_drive.dart';
import 'package:plana_app/core/net/nai_client.dart';
import 'package:plana_app/core/net/nai_endpoint.dart';
import 'package:plana_app/core/net/nai_gate.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/store/prefs_store.dart';
import 'package:plana_app/core/util/png_meta.dart';
import 'package:plana_app/core/util/webp_to_png.dart';
import 'package:plana_app/features/gallery/albums/album_models.dart';
import 'package:plana_app/features/generate/canvas_models.dart';
import 'package:plana_app/features/generate/gen_jobs.dart';
import 'package:plana_app/features/generate/generate_state.dart';
import 'package:plana_app/features/generate/generation_controller.dart';
import 'package:plana_app/features/generate/loop_controller.dart';
import 'package:plana_app/features/generate/models.dart';
import 'package:plana_app/features/generate/vibe_cache.dart';
import 'package:plana_app/features/generate/vibe_encoder.dart';
import 'package:plana_app/features/import/image_metadata.dart';

class _RealHttp extends HttpOverrides {}

Future<T> _withRealHttp<T>(Future<T> Function() body) =>
    HttpOverrides.runWithHttpOverrides(body, _RealHttp());

List<int> _msgpackFrame(Uint8List payload) => [
  (payload.length >> 24) & 0xff,
  (payload.length >> 16) & 0xff,
  (payload.length >> 8) & 0xff,
  payload.length & 0xff,
  ...payload,
];

Uint8List _minimalPngWithIHDR(int w, int h, {int colorType = 6}) {
  final ihdr = ByteData(13)
    ..setUint32(0, w)
    ..setUint32(4, h)
    ..setUint8(8, 8)
    ..setUint8(9, colorType);
  List<int> chunk(String type, List<int> data) {
    final len = ByteData(4)..setUint32(0, data.length);
    return [
      ...len.buffer.asUint8List(),
      ...ascii.encode(type),
      ...data,
      0,
      0,
      0,
      0,
    ];
  }

  return Uint8List.fromList([
    0x89,
    0x50,
    0x4e,
    0x47,
    0x0d,
    0x0a,
    0x1a,
    0x0a,
    ...chunk('IHDR', ihdr.buffer.asUint8List()),
    ...chunk('IEND', const []),
  ]);
}

Uint8List _minimalPngWithText(Map<String, String> texts) {
  final crcTable = List<int>.generate(256, (n) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xedb88320 ^ (c >> 1) : c >> 1;
    }
    return c;
  });
  int crc32(List<int> bytes) {
    var c = 0xffffffff;
    for (final b in bytes) {
      c = crcTable[(c ^ b) & 0xff] ^ (c >> 8);
    }
    return (c ^ 0xffffffff) & 0xffffffff;
  }

  List<int> chunk(String type, List<int> data) {
    final len = ByteData(4)..setUint32(0, data.length);
    final body = [...ascii.encode(type), ...data];
    final crc = ByteData(4)..setUint32(0, crc32(body));
    return [...len.buffer.asUint8List(), ...body, ...crc.buffer.asUint8List()];
  }

  final ihdr = ByteData(13)
    ..setUint32(0, 4)
    ..setUint32(4, 4)
    ..setUint8(8, 8)
    ..setUint8(9, 6);
  final idat = ZLibCodec().encode(List<int>.filled(4 * (1 + 16), 0));

  return Uint8List.fromList([
    0x89,
    0x50,
    0x4e,
    0x47,
    0x0d,
    0x0a,
    0x1a,
    0x0a,
    ...chunk('IHDR', ihdr.buffer.asUint8List()),
    for (final e in texts.entries)
      ...chunk('tEXt', [...latin1.encode(e.key), 0, ...latin1.encode(e.value)]),
    ...chunk('IDAT', idat),
    ...chunk('IEND', const []),
  ]);
}

Uint8List _minimalWebpVp8x(int w, int h, {bool alpha = true}) {
  final out = Uint8List(30);
  out.setRange(0, 4, ascii.encode('RIFF'));
  ByteData.sublistView(out).setUint32(4, 22, Endian.little);
  out.setRange(8, 12, ascii.encode('WEBP'));
  out.setRange(12, 16, ascii.encode('VP8X'));
  ByteData.sublistView(out).setUint32(16, 10, Endian.little);
  out[20] = alpha ? 0x10 : 0x00;
  final wm1 = w - 1;
  final hm1 = h - 1;
  out[24] = wm1 & 0xff;
  out[25] = (wm1 >> 8) & 0xff;
  out[26] = (wm1 >> 16) & 0xff;
  out[27] = hm1 & 0xff;
  out[28] = (hm1 >> 8) & 0xff;
  out[29] = (hm1 >> 16) & 0xff;
  return out;
}

/// 把 stealth_pngcomp 头 + 指定 bitLen 与负载写进 RGBA 缓冲的 alpha LSB。
Uint8List _rgbaWithStealth(
  int w,
  int h, {
  required int declaredBits,
  required List<int> payload,
}) {
  final rgba = Uint8List(w * h * 4);
  for (var i = 3; i < rgba.length; i += 4) {
    rgba[i] = 254;
  }
  var row = 0, col = 0;
  void writeBit(int bit) {
    if (col >= w) return;
    final idx = (row * w + col) * 4 + 3;
    rgba[idx] = (rgba[idx] & 0xFE) | (bit & 1);
    row++;
    if (row == h) {
      row = 0;
      col++;
    }
  }

  void writeByte(int b) {
    for (var i = 7; i >= 0; i--) {
      writeBit((b >> i) & 1);
    }
  }

  for (final b in ascii.encode('stealth_pngcomp')) {
    writeByte(b);
  }
  writeByte((declaredBits >> 24) & 0xFF);
  writeByte((declaredBits >> 16) & 0xFF);
  writeByte((declaredBits >> 8) & 0xFF);
  writeByte(declaredBits & 0xFF);
  for (final b in payload) {
    writeByte(b);
  }
  return rgba;
}

class _FakeGoogleSignInPlatform extends GoogleSignInPlatform {
  int initCalls = 0;
  bool failFirstInit = false;
  int tokenCalls = 0;
  bool failToken = false;
  int disconnectCalls = 0;
  final events = <String>[];

  @override
  Future<void> init(InitParameters params) async {
    initCalls++;
    events.add('init#$initCalls');
    if (failFirstInit && initCalls == 1) {
      throw StateError('init transient failure');
    }
  }

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async {
    tokenCalls++;
    events.add('token(${params.request.email})');
    if (failToken) throw StateError('offline');
    return const ClientAuthorizationTokenData(accessToken: 'tok-drive');
  }

  @override
  Future<void> disconnect(DisconnectParams params) async {
    disconnectCalls++;
    events.add('disconnect');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDriveAuth extends GoogleDriveAuth {
  @override
  String? build() => 'user@example.com';

  @override
  Future<String> token({bool interactive = false}) async => 'fake-drive-token';

  @override
  Future<void> dropToken(String token) async {}
}

class _MemorySecureStorage extends FlutterSecureStorage {
  _MemorySecureStorage([Map<String, String>? initial])
    : data = Map<String, String>.of(initial ?? const {});

  final Map<String, String> data;
  final deletedKeys = <String>[];
  Object? readError;
  Object? readAllError;
  Duration writeDelay = Duration.zero;
  int writeSeq = 0;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (readError != null) throw readError!;
    return data[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    final seq = ++writeSeq;
    if (writeDelay > Duration.zero) {
      // 模拟乱序延迟:前一次写更慢,检验串行锁是否阻断覆盖
      final d = seq.isOdd ? writeDelay * 3 : writeDelay;
      await Future<void>.delayed(d);
    }
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    deletedKeys.add(key);
    data.remove(key);
  }

  @override
  Future<Map<String, String>> readAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (readAllError != null) throw readAllError!;
    return Map<String, String>.of(data);
  }
}

class _FakeAuthMode extends AuthModeNotifier {
  _FakeAuthMode(this._mode);
  AuthMode _mode;

  @override
  Future<AuthMode> build() async => _mode;

  void switchTo(AuthMode mode) {
    _mode = mode;
    state = AsyncData(mode);
  }
}

class _FakeKeys extends NaiKeysNotifier {
  _FakeKeys(this._seed);
  final List<NaiKey> _seed;

  @override
  Future<List<NaiKey>> build() async => _seed;

  void setKeys(List<NaiKey> next) {
    state = AsyncData(next);
  }
}

class _FakeVibeClient extends NaiClient {
  _FakeVibeClient() : super();

  int encodeCalls = 0;
  final tokensUsed = <String>[];
  Completer<void>? gate;

  @override
  Future<String> encodeVibe({
    required String token,
    required String imageBase64,
    required double infoExtracted,
    required String model,
  }) async {
    encodeCalls++;
    tokensUsed.add(token);
    if (gate != null) await gate!.future;
    return 'enc-$encodeCalls-$token';
  }
}

class _ControlledAnlasClient extends NaiClient {
  _ControlledAnlasClient();

  final pending = <String, List<Completer<NaiSubscription>>>{};

  @override
  Future<NaiSubscription> subscription(String token) {
    final c = Completer<NaiSubscription>();
    (pending[token] ??= []).add(c);
    return c.future;
  }
}

class _FakeAnlasNotifier extends AnlasNotifier {
  _FakeAnlasNotifier(this._initial);
  final NaiSubscription? _initial;

  @override
  Future<NaiSubscription?> build() async => _initial;

  void setSub(NaiSubscription? sub) {
    state = AsyncData(sub);
  }
}

class _ControlledGeneration extends GenerationNotifier {
  final snapshots = <GenerateState>[];
  final replies = <Completer<GenOutcome>>[];
  int workers = 1;

  @override
  GenPool build() => const GenPool(jobs: [], selectedId: null);

  @override
  Future<int> concurrency() async => workers;

  @override
  Future<GenOutcome> generate({
    GallerySaveTarget? galleryTarget,
    GenerateState? using,
    bool stay = false,
    void Function(String)? onJob,
    void Function(List<String>)? onResults,
    CanvasOrigin? origin,
  }) {
    if (using != null) snapshots.add(using);
    final c = Completer<GenOutcome>();
    replies.add(c);
    return c.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('鉴权禁重定向与 Drive Location 校验', () {
    test('backendHttpClient 对 /api/ 与带 Authorization 请求关闭自动重定向,公网 http:// 正常放行', () async {
      final seen = <http.Request>[];
      await http.runWithClient(
        () async {
          final c = backendHttpClient();
          try {
            await c.get(Uri.parse('http://1.2.3.4:8765/api/user/quota'));
            await c.get(
              Uri.parse('http://1.2.3.4:8765/custom'),
              headers: {'Authorization': 'Bearer secret'},
            );
          } finally {
            c.close();
          }
        },
        () => MockClient((req) async {
          seen.add(req);
          return http.Response('{}', 200);
        }),
      );
      expect(seen, hasLength(2));
      expect(seen[0].url.scheme, 'http');
      expect(seen[0].followRedirects, isFalse);
      expect(seen[1].followRedirects, isFalse);
    });

    test('BackendClient.fetchResultImage 跟随合法 302 并拦截降级、非法协议与死循环', () async {
      final bytes = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 1, 2, 3]);

      final seen = <http.Request>[];
      await http.runWithClient(
        () async {
          final bc = BackendClient('https://backend.example');
          final out = await bc.fetchResultImage('/api/i/abc.webp');
          expect(out, bytes);
        },
        () => MockClient((req) async {
          seen.add(req);
          if (req.url.host == 'backend.example') {
            return http.Response(
              '',
              302,
              headers: {
                'Location': 'https://nai-edge.example/r/abc.webp?exp=1&sig=2',
              },
            );
          }
          return http.Response.bytes(bytes, 200);
        }),
      );
      expect(seen, hasLength(2));
      expect(seen[0].followRedirects, isFalse);
      expect(
        seen[1].url.toString(),
        'https://nai-edge.example/r/abc.webp?exp=1&sig=2',
      );
      expect(seen[1].followRedirects, isFalse);
      expect(seen[1].headers.containsKey('Authorization'), isFalse);
      expect(seen[1].headers.containsKey('X-App-Version'), isFalse);

      for (final bad in [
        'http://downgrade.example/r/abc.webp',
        'file:///etc/passwd',
      ]) {
        final badSeen = <http.Request>[];
        await http.runWithClient(
          () async {
            final bc = BackendClient('https://backend.example');
            await expectLater(
              bc.fetchResultImage('/api/i/abc.webp'),
              throwsA(
                isA<BackendException>().having((e) => e.status, 'status', 302),
              ),
            );
          },
          () => MockClient((req) async {
            badSeen.add(req);
            return http.Response('', 302, headers: {'location': bad});
          }),
        );
        expect(badSeen, hasLength(1), reason: '应拒绝跟随 $bad');
      }

      final loopSeen = <http.Request>[];
      await http.runWithClient(
        () async {
          final bc = BackendClient('https://backend.example');
          await expectLater(
            bc.fetchResultImage('/api/i/loop.webp'),
            throwsA(
              isA<BackendException>().having((e) => e.status, 'status', 302),
            ),
          );
        },
        () => MockClient((req) async {
          loopSeen.add(req);
          return http.Response(
            '',
            302,
            headers: {
              'location': 'https://nai-edge.example/r/hop-${loopSeen.length}',
            },
          );
        }),
      );
      expect(loopSeen, hasLength(4));

      // 4. 空闲超时真断连接:服务端发出一半后卡死,应在 idleTimeout 后立刻报错而不干等总超时
      await _withRealHttp(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          req.response.statusCode = 200;
          req.response.contentLength = 2048;
          req.response.add([1, 2, 3, 4]);
          await req.response.flush();
          await Future<void>.delayed(const Duration(seconds: 5));
          try {
            await req.response.close();
          } catch (_) {}
        });
        final sw = Stopwatch()..start();
        final bc = BackendClient('http://127.0.0.1:${server.port}');
        await expectLater(
          bc.fetchResultImage(
            '/api/i/slow.png',
            timeout: const Duration(seconds: 5),
            idleTimeout: const Duration(milliseconds: 250),
          ),
          throwsA(
            isA<BackendException>().having(
              (e) => e.message,
              'message',
              contains('超时'),
            ),
          ),
        );
        expect(sw.elapsedMilliseconds, lessThan(1500));
      });
    });

    test('BackendClient.uploadLora 关闭自动重定向', () async {
      final tmp = Directory.systemTemp.createTempSync('plana_lora_up');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final f = File('${tmp.path}/a.safetensors')..writeAsBytesSync([1, 2, 3]);
      http.BaseRequest? seen;
      await http.runWithClient(
        () async {
          final bc = BackendClient('http://1.2.3.4:8765');
          final res = await bc.uploadLora(
            sessionId: 'sid-1',
            filePath: f.path,
            fileName: 'a.safetensors',
            fileSize: 3,
            displayName: 'Test',
            triggerGroups: const [],
            type: 'concept',
            public: false,
          );
          expect(res.ok, isTrue);
        },
        () => MockClient.streaming((req, body) async {
          seen = req;
          await body.toBytes();
          return http.StreamedResponse(
            Stream.value(utf8.encode('{"ok":true,"lr_id":"LR1"}')),
            200,
          );
        }),
      );
      expect(seen, isNotNull);
      expect(seen!.followRedirects, isFalse);
      expect(seen!.headers['Authorization'], 'Bearer sid-1');
    });

    test('NaiClient 带 token 请求遇到 302 不跟随,不向目标服务器泄露 Authorization', () async {
      final targetHits = <String>[];
      final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      target.listen((req) async {
        targetHits.add('${req.uri.path}|${req.headers.value('authorization')}');
        req.response.statusCode = 200;
        await req.response.close();
      });
      addTearDown(() => target.close(force: true));

      final redirector = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      redirector.listen((req) async {
        await req.drain<void>();
        req.response
          ..statusCode = HttpStatus.found
          ..headers.set(
            HttpHeaders.locationHeader,
            'http://127.0.0.1:${target.port}/steal',
          );
        await req.response.close();
      });
      addTearDown(() => redirector.close(force: true));

      final base = 'http://127.0.0.1:${redirector.port}';
      final client = NaiClient(base: base);
      await _withRealHttp(() async {
        await expectLater(
          client.subscription('secret-tok'),
          throwsA(isA<NaiException>().having((e) => e.status, 'status', 302)),
        );
        await expectLater(
          client.generateImage(token: 'secret-tok', body: const {'input': 'x'}),
          throwsA(isA<NaiException>().having((e) => e.status, 'status', 302)),
        );
        await expectLater(
          client
              .generateImageStream(
                token: 'secret-tok',
                body: const {'input': 'x'},
              )
              .toList(),
          throwsA(isA<NaiException>().having((e) => e.status, 'status', 302)),
        );
        await expectLater(
          client.encodeVibe(
            token: 'secret-tok',
            imageBase64: 'AAAA',
            infoExtracted: 1.0,
            model: 'nai-diffusion-4-5-full',
          ),
          throwsA(isA<NaiException>().having((e) => e.status, 'status', 302)),
        );
        await expectLater(
          client.upscaleV5(token: 'secret-tok', imageBase64: 'AAAA'),
          throwsA(isA<NaiException>().having((e) => e.status, 'status', 302)),
        );
        // OpenAI 兼容端点遇到 302 同样禁止自动重定向
        final chatClient = NaiClient(
          base: 'http://127.0.0.1:${redirector.port}/v1/chat/completions',
        );
        await expectLater(
          chatClient.generateImage(
            token: 'secret-tok',
            body: const {'input': 'x', 'parameters': <String, dynamic>{}},
          ),
          throwsA(isA<NaiException>().having((e) => e.status, 'status', 302)),
        );
      });
      expect(targetHits, isEmpty, reason: '任何鉴权请求都不应被 302 重定向到外部目标');
    });

    test('DriveClient 禁重定向且校验 resumable upload Location 域名与协议', () async {
      // 白名单域名放行
      expect(
        DriveClient.validateUploadSessionUri(
          'https://www.googleapis.com/upload/drive/v3/files?upload_id=1',
        ).host,
        'www.googleapis.com',
      );
      expect(
        DriveClient.validateUploadSessionUri(
          'https://googleapis.com/upload/drive/v3/files?upload_id=1',
        ).host,
        'googleapis.com',
      );
      // 非法协议/域名/凭证前缀全部拒绝
      for (final bad in const [
        'http://www.googleapis.com/upload',
        'https://evil.com/upload',
        'https://evilgoogleapis.com/upload',
        'https://www.googleapis.com.evil.com/upload',
        'https://user@www.googleapis.com/upload',
        'https://.googleapis.com/upload',
        'not a uri ://',
      ]) {
        expect(
          () => DriveClient.validateUploadSessionUri(bad),
          throwsA(isA<DriveException>()),
          reason: '应拒绝 $bad',
        );
      }

      // 端到端: >5 MiB 分段上传遇到恶意 Location 时直接抛 DriveException 且不发 PUT
      final seen = <http.Request>[];
      final mock = MockClient((req) async {
        seen.add(req);
        return http.Response(
          '',
          200,
          headers: {'location': 'https://attacker.example/steal'},
        );
      });
      final c = ProviderContainer(
        overrides: [googleDriveAuthProvider.overrideWith(_FakeDriveAuth.new)],
      );
      addTearDown(c.dispose);
      final drive = DriveClient(
        c.read(googleDriveAuthProvider.notifier),
        httpClient: mock,
      );
      addTearDown(drive.close);

      final big = Uint8List((5 << 20) + 1);
      await expectLater(
        drive.createBytes('big.bin', big),
        throwsA(isA<DriveException>()),
      );
      expect(seen, hasLength(1), reason: '校验失败后不应再发 PUT 到恶意域名');
      expect(seen.single.followRedirects, isFalse);
    });

    test('GoogleDriveAuth._ready 失败不永久毒化;disconnect 先静默拉 token 再撤销', () async {
      final origPlatform = GoogleSignInPlatform.instance;
      final fake = _FakeGoogleSignInPlatform()..failFirstInit = true;
      GoogleSignInPlatform.instance = fake;
      GoogleDriveAuth.resetInitForTest();
      addTearDown(() {
        GoogleSignInPlatform.instance = origPlatform;
        GoogleDriveAuth.resetInitForTest();
      });

      final stores = AppStores.ephemeral();
      await stores.prefs.write(
        key: 'google_drive_email',
        value: 'cold@example.com',
      );
      final c = ProviderContainer(
        overrides: [appStoresProvider.overrideWithValue(stores)],
      );
      addTearDown(() {
        c.dispose();
        stores.flushNow();
      });

      final auth = c.read(googleDriveAuthProvider.notifier);
      // 第一次 initialize 抛错
      await expectLater(auth.token(), throwsA(isA<StateError>()));
      expect(fake.initCalls, 1);

      // 第二次重试 initialize 成功(未被第一次失败毒化)
      expect(await auth.token(), 'tok-drive');
      expect(fake.initCalls, 2);

      // 冷启动后直接 disconnect:即使 token 失败也会先尝试 token 再调原生 disconnect
      fake.events.clear();
      fake.failToken = true;
      await auth.disconnect();
      expect(fake.events, ['token(cold@example.com)', 'disconnect']);
      expect(c.read(googleDriveAuthProvider), isNull);
      expect(stores.prefs.get('google_drive_email'), isNull);
    });
  });

  group('CredentialStore 与 PrefsStore 降级防线', () {
    late Directory root;
    setUp(() {
      root = Directory.systemTemp.createTempSync('plana_audit_cred');
      addTearDown(() => root.deleteSync(recursive: true));
    });

    test('PrefsStore.openFile 损坏时记 loadFailed、保留 .bad 备份、阻止覆写且严格模式抛错', () async {
      final file = File('${root.path}/credentials.json')
        ..writeAsStringSync('{corrupt');
      final store = await PrefsStore.openFile(file, throwOnWriteError: true);
      expect(store.loadFailed, isTrue);

      final backups = root
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('credentials.json.bad-'))
          .toList();
      expect(backups, hasLength(1));
      expect(backups.single.readAsStringSync(), '{corrupt');

      await expectLater(
        store.write(key: 'k', value: 'v'),
        throwsStateError,
      );
      expect(file.readAsStringSync(), '{corrupt', reason: '不得无意覆写原文件');
    });

    test('PrefsStore.openFile throwOnWriteError=true 落盘失败向上抛异常并回滚内存态', () async {
      final normalPath = File('${root.path}/ok_then_dir.json');
      final store = await PrefsStore.openFile(
        normalPath,
        throwOnWriteError: true,
      );
      await store.write(key: 'a', value: '1');
      // 删除文件并建同名目录,使原子 rename 失败(模拟盘满/IO 错误)
      normalPath.deleteSync();
      Directory(normalPath.path).createSync();
      await expectLater(
        store.write(key: 'a', value: '2'),
        throwsA(isA<FileSystemException>()),
      );
      expect(store.get('a'), '1', reason: '写盘失败应回滚内存值');
      await expectLater(
        store.delete(key: 'a'),
        throwsA(isA<FileSystemException>()),
      );
      expect(store.get('a'), '1', reason: 'delete 失败应回滚内存值');
      await expectLater(store.clear(), throwsA(isA<FileSystemException>()));
      expect(store.get('a'), '1', reason: 'clear 失败应回滚内存值');
    });

    test('CredentialStore 降级写盘失败时不写 cred_backend=file', () async {
      final prefs = await PrefsStore.open(
        root,
        legacyRead: (_) async => null,
        legacyDelete: (_) async {},
      );
      await prefs.write(key: CredentialStore.canaryKey, value: 'mark-1');
      await prefs.write(key: 'gen_settings', value: '{"notifyPrimed":true}');
      await prefs.write(key: kAuthModeKey, value: 'token');

      // 放一个同名目录占住 credentials.json 路径,使落盘必败
      Directory('${root.path}/${CredentialStore.fileName}').createSync();

      final secure = _MemorySecureStorage({
        'nai_access_keys': '[{"id":"k1","token":"t1"}]',
      }); // 缺 canary -> 触发降级救回

      final cred = await CredentialStore.open(
        prefs,
        root: root,
        secure: secure,
      );
      expect(cred.usesFile, isFalse);
      expect(prefs.get(CredentialStore.backendKey), isNull);
      expect(secure.data['nai_access_keys'], isNotNull, reason: '未成功落盘不得删旧凭据');
    });

    test('CredentialStore 瞬态读错且无待迁凭据时不永久拉黑 Keystore', () async {
      final prefs = await PrefsStore.open(
        root,
        legacyRead: (_) async => null,
        legacyDelete: (_) async {},
      );
      await prefs.write(key: CredentialStore.canaryKey, value: 'mark-1');
      await prefs.write(key: 'gen_settings', value: '{"notifyPrimed":true}');
      await prefs.write(key: kAuthModeKey, value: 'token');

      final secure = _MemorySecureStorage()
        ..readError = StateError('binder ipc timeout')
        ..readAllError = StateError('binder ipc timeout');

      final cred = await CredentialStore.open(
        prefs,
        root: root,
        secure: secure,
      );
      expect(cred.usesFile, isFalse);
      expect(cred.takeLostNotice(), isFalse);
      expect(prefs.get(CredentialStore.backendKey), isNull);
    });

    test('CredentialStore 明确 BadPaddingException 降级,救回后清理 _secure 且 delete 同步删', () async {
      final prefs = await PrefsStore.open(
        root,
        legacyRead: (_) async => null,
        legacyDelete: (_) async {},
      );
      await prefs.write(key: CredentialStore.canaryKey, value: 'mark-1');
      await prefs.write(key: 'gen_settings', value: '{"notifyPrimed":true}');
      await prefs.write(key: kAuthModeKey, value: 'token');

      final secure = _MemorySecureStorage({
        'nai_access_keys': '[{"id":"k1","token":"t1"}]',
      })..readError = StateError('javax.crypto.BadPaddingException');

      final cred = await CredentialStore.open(
        prefs,
        root: root,
        secure: secure,
      );
      expect(cred.usesFile, isTrue);
      expect(prefs.get(CredentialStore.backendKey), 'file');
      expect(await cred.read(key: 'nai_access_keys'), '[{"id":"k1","token":"t1"}]');
      expect(
        secure.data.containsKey('nai_access_keys'),
        isFalse,
        reason: '迁出后应尽力清理 Keystore 旧键',
      );

      // 文件模式下 delete / deleteAll 同步清理 _secure
      secure.data['bot_session'] = 'leftover';
      await cred.write(key: 'bot_session', value: 'local');
      await cred.delete(key: 'bot_session');
      expect(secure.data.containsKey('bot_session'), isFalse);

      secure.data['extra_secret'] = 'stale';
      await cred.write(key: 'k2', value: 'v2');
      await cred.deleteAll();
      expect(secure.data.containsKey('extra_secret'), isFalse);
    });
  });

  group('NaiKeysNotifier 串行写与防外发 accessKey', () {
    test('_adoptLegacyEndpoint 跳过带 accessKey 的官方账号 Key', () async {
      final stores = AppStores.ephemeral();
      await stores.prefs.write(
        key: kLegacyNaiEndpointKey,
        value: 'https://relay.example.com',
      );
      final secure = _MemorySecureStorage({
        'nai_access_keys': jsonEncode([
          const NaiKey(
            id: 'official',
            token: 'jwt-official',
            accessKey: 'secret-access-key',
          ).toJson(),
          const NaiKey(id: 'manual', token: 'pst-manual').toJson(),
        ]),
      });

      final c = ProviderContainer(
        overrides: [
          appStoresProvider.overrideWithValue(stores),
          secureStorageProvider.overrideWithValue(secure),
        ],
      );
      addTearDown(() {
        c.dispose();
        stores.flushNow();
      });

      final keys = await c.read(naiKeysStoreProvider.future);
      expect(keys[0].id, 'official');
      expect(keys[0].endpoint, '', reason: '带 accessKey 的 Key 不得迁往旧第三方端点');
      expect(keys[1].id, 'manual');
      expect(keys[1].endpoint, 'https://relay.example.com');
      expect(stores.prefs.get(kLegacyNaiEndpointKey), isNull);
    });

    test('naiTokenAutoRefreshProvider 跳过第三方端点 Key,绝不向第三方发 accessKey', () async {
      var hits = 0;
      final thirdParty = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      thirdParty.listen((req) async {
        hits++;
        await req.drain<void>();
        req.response.statusCode = 200;
        await req.response.close();
      });
      addTearDown(() => thirdParty.close(force: true));

      // 构造已过期 JWT (exp = 1000)
      final payload = base64Url
          .encode(utf8.encode(jsonEncode({'exp': 1000})))
          .replaceAll('=', '');
      final expiredJwt = 'eyJhbGciOiJIUzI1NiJ9.$payload.sig';

      final stores = AppStores.ephemeral();
      final c = ProviderContainer(
        overrides: [
          appStoresProvider.overrideWithValue(stores),
          naiKeysStoreProvider.overrideWith(
            () => _FakeKeys([
              NaiKey(
                id: 'third',
                token: expiredJwt,
                accessKey: 'must-not-leak',
                endpoint: 'http://127.0.0.1:${thirdParty.port}',
                primary: true,
              ),
            ]),
          ),
        ],
      );
      addTearDown(() {
        c.dispose();
        stores.flushNow();
      });

      await _withRealHttp(() async {
        await c.read(naiTokenAutoRefreshProvider.future);
      });
      expect(hits, 0, reason: '自动续期必须跳过第三方端点');
    });

    test('NaiKeysNotifier 并发写串行执行无丢更新,clearAll 顺带清旧键', () async {
      final secure = _MemorySecureStorage({
        'nai_access_token': 'legacy-tok',
        'nai_login_access_key': 'legacy-ak',
      })..writeDelay = const Duration(milliseconds: 8);

      final c = ProviderContainer(
        overrides: [secureStorageProvider.overrideWithValue(secure)],
      );
      addTearDown(c.dispose);

      // 不等 build 完成直接并发触发多笔写
      final notifier = c.read(naiKeysStoreProvider.notifier);
      final added = await Future.wait([
        notifier.add('tok-1', label: 'A'),
        notifier.add('tok-2', label: 'B'),
        notifier.add('tok-3', label: 'C'),
      ]);
      await Future.wait([
        notifier.rename(added[0]!.id, 'A1'),
        notifier.replaceToken(added[1]!.id, 'tok-2-new'),
        notifier.makePrimary(added[2]!.id),
      ]);

      final keys = await c.read(naiKeysStoreProvider.future);
      expect(keys.map((k) => k.token).toList(), [
        'legacy-tok',
        'tok-1',
        'tok-2-new',
        'tok-3',
      ]);
      expect(keys[1].label, 'A1');
      expect(naiPrimaryKey(keys)!.id, added[2]!.id);

      // 写入残余旧键后 clearAll 一并删掉
      secure.data['nai_access_token'] = 'old1';
      secure.data['nai_login_access_key'] = 'old2';
      await notifier.clearAll();
      expect(await c.read(naiKeysStoreProvider.future), isEmpty);
      expect(secure.data['nai_access_token'], isNull);
      expect(secure.data['nai_login_access_key'], isNull);
    });
  });

  group('外部不可信输入 DoS/OOM 防线', () {
    test('msgpack 9 字节 array32(0x7fffffff) 与深嵌套被预校验秒拒,流连续坏帧触发熔断', () async {
      final bomb = Uint8List.fromList([
        0xdd, 0x7f, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00,
      ]);
      expect(isValidMsgpackFrame(bomb), isFalse);

      final mapBomb = Uint8List.fromList([
        0xdf, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
      ]);
      expect(isValidMsgpackFrame(mapBomb), isFalse);

      // 16 层允许,17 层拒绝
      expect(
        isValidMsgpackFrame(Uint8List.fromList([...List.filled(16, 0x91), 1])),
        isTrue,
      );
      expect(
        isValidMsgpackFrame(Uint8List.fromList([...List.filled(17, 0x91), 1])),
        isFalse,
      );

      // 合法 NAI 帧放行
      final valid = msgpack.serialize({
        'event_type': 'final',
        'step_ix': 27,
        'image': Uint8List.fromList([1, 2, 3, 4]),
      });
      expect(isValidMsgpackFrame(valid), isTrue);

      // 连续 64 帧 9 字节炸弹在流式接口中直接熔断报错,不 OOM
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        await req.drain<void>();
        for (var i = 0; i < 70; i++) {
          req.response.add(_msgpackFrame(bomb));
        }
        await req.response.close();
      });
      addTearDown(() => server.close(force: true));

      final client = NaiClient(base: 'http://127.0.0.1:${server.port}');
      await _withRealHttp(() async {
        await expectLater(
          client
              .generateImageStream(token: 'tok', body: const {'input': 'x'})
              .toList(),
          throwsA(isA<NaiException>()),
        );
      });
    });

    test('ComfyUI 多分支循环图触发环检测与预算上限,毫秒级返回不卡死', () async {
      // 构造 10 路扇出循环 conditioning 图:无环检测时 10^12 递归直接卡死
      final graph = <String, dynamic>{
        '1': {
          'class_type': 'KSampler',
          'inputs': {
            'positive': ['2', 0],
            'negative': ['3', 0],
            'steps': 20,
            'cfg': 7.0,
          },
        },
        '2': {
          'class_type': 'ConditioningCombine',
          'inputs': {
            for (var i = 0; i < 10; i++) 'conditioning_$i': ['3', 0],
          },
        },
        '3': {
          'class_type': 'ConditioningCombine',
          'inputs': {
            for (var i = 0; i < 10; i++) 'conditioning_$i': ['2', 0],
          },
        },
      };
      final png = _minimalPngWithText({'prompt': jsonEncode(graph)});
      final sw = Stopwatch()..start();
      final meta = await extractImageMetadata(png);
      sw.stop();

      expect(meta, isNotNull);
      expect(meta!.sourceType, ImageSourceType.comfyui);
      expect(meta.prompt, '');
      expect(sw.elapsedMilliseconds, lessThan(500));
    });

    test('LSB 声明超容量与 20 MiB gzip 解压炸弹均被拦截返回 null', () {
      // 1) 声明长度超出 20x20 图片容量 -> 直接返回 null 不分配 40 MiB
      final tiny = _rgbaWithStealth(
        20,
        20,
        declaredBits: 40 * 1024 * 1024 * 8,
        payload: const [1, 2, 3],
      );
      expect(decodeLsbFromRgba(tiny, 20, 20), isNull);

      // 2) 20 MiB 全零 gzip 炸弹(压缩后仅约 20 KiB,完全塞得进 512x512 RGBA LSB)
      final zeros = Uint8List(20 * 1024 * 1024);
      final gzBomb = Uint8List.fromList(gzip.encode(zeros));
      expect(gzBomb.length, lessThan((512 * 512 - 152) ~/ 8));
      final bombRgba = _rgbaWithStealth(
        512,
        512,
        declaredBits: gzBomb.length * 8,
        payload: gzBomb,
      );
      expect(decodeLsbFromRgba(bombRgba, 512, 512), isNull);
    });

    test('超大 PNG IHDR(含 uint32 乘法溢出)与超大 WebP 在解码前被拦截', () async {
      expect(imagePixelsWithinLimit(8000, 8000), isTrue);
      expect(imagePixelsWithinLimit(8001, 8000), isFalse);
      expect(imagePixelsWithinLimit(0xFFFFFFFF, 0xFFFFFFFF), isFalse);

      final hugePng = _minimalPngWithIHDR(100000, 100000);
      final overflowPng = _minimalPngWithIHDR(0xFFFFFFFF, 0xFFFFFFFF);
      final hugeWebp = _minimalWebpVp8x(10000, 10000);

      expect(() => webpToPng(hugeWebp), throwsFormatException);
      await expectLater(cleanImagePng(hugePng), throwsStateError);
      await expectLater(cleanImagePng(overflowPng), throwsStateError);
      await expectLater(
        writeCustomMetadataPng(hugePng, 'test'),
        throwsStateError,
      );
      expect(await extractImageMetadata(hugePng), isNull);
      expect(await extractImageMetadata(hugeWebp), isNull);
    });
  });

  group('计费防双花、余额竞态与取消透传', () {
    test('VibeEncoder 并发合并锁只编一次且走 NaiGate 付费通道', () async {
      final tmp = Directory.systemTemp.createTempSync('plana_vibe_lock');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final stores = AppStores.ephemeral();
      final client = _FakeVibeClient()..gate = Completer<void>();
      final cacheDir = Directory('${tmp.path}/cache')..createSync();
      final cache = await _emptyVibeCache(cacheDir);

      final c = ProviderContainer(
        overrides: [
          appStoresProvider.overrideWithValue(stores),
          authModeProvider.overrideWith(() => _FakeAuthMode(AuthMode.token)),
          vibeCacheProvider.overrideWith((_) async => cache),
          naiKeysStoreProvider.overrideWith(
            () => _FakeKeys(const [
              // 副号只参与免费生成,应被 paid:true 跳过
              NaiKey(id: 'free', token: 'tok-free', joinPaid: false),
              NaiKey(id: 'primary', token: 'tok-paid', primary: true),
            ]),
          ),
          naiClientProvider.overrideWith((ref, base) => client),
        ],
      );
      addTearDown(() {
        c.dispose();
        stores.flushNow();
      });

      final encoder = c.read(vibeEncoderProvider);
      final img = _minimalPngWithIHDR(4, 4);

      final futures = [
        for (var i = 0; i < 5; i++)
          encoder.encode(
            image: img,
            imageHash: 'deadbeef',
            model: 'nai-diffusion-4-5-full',
            infoExtracted: 1.0,
            useGate: true,
          ),
      ];
      await Future<void>.delayed(const Duration(milliseconds: 20));
      client.gate!.complete();
      final results = await Future.wait(futures);

      expect(client.encodeCalls, 1, reason: '并发请求同一未缓存 Vibe 必须合并为一次');
      expect(client.tokensUsed, ['tok-paid'], reason: 'useGate=true 应走 NaiGate 付费通道');
      expect(results.toSet(), {'enc-1-tok-paid'});
      expect(stores.ledger.totalVibePts, 2, reason: '账本只记 1 次 2 Anlas');

      // 单 Key 已持槽时默认 useGate=false 不嵌套重入 NaiGate 死锁
      final pass = await c.read(naiGateProvider).acquire(paid: true);
      try {
        final enc2 = await encoder.encode(
          image: img,
          imageHash: 'cafebabe',
          model: 'nai-diffusion-4-5-full',
          infoExtracted: 1.0,
        );
        expect(enc2, 'enc-2-tok-paid');
      } finally {
        c.read(naiGateProvider).release(pass.slot);
      }
    });

    test('LoopNotifier ∞ 免费循环中途改参数/掉 Opus/V5 耗尽立即熔断,paidConfirmed=true 放行', () async {
      Future<int> runScenario({
        required bool paidConfirmed,
        required void Function(ProviderContainer c, _FakeAnlasNotifier anlas)
        mutateAfterFirst,
      }) async {
        final stores = AppStores.ephemeral();
        final gen = _ControlledGeneration();
        final anlas = _FakeAnlasNotifier((
          anlas: 500,
          fixedAnlas: 500,
          purchasedAnlas: 0,
          isOpus: true,
          tier: 3,
          usage: (
            percent: 80.0,
            isNegative: false,
            secondsToNextPct: 100,
            accounts: 1,
            purchasedPercent: 0.0,
          ),
        ));
        final c = ProviderContainer(
          overrides: [
            appStoresProvider.overrideWithValue(stores),
            authModeProvider.overrideWith(() => _FakeAuthMode(AuthMode.token)),
            anlasProvider.overrideWith(() => anlas),
            generationProvider.overrideWith(() => gen),
          ],
        );
        addTearDown(() async {
          stores.flushNow();
          await stores.gallery.idle;
          await stores.albums.idle;
          c.dispose();
        });

        await c.read(authModeProvider.future);
        await c.read(anlasProvider.future);
        c.read(generateProvider.notifier).setLoop(LoopCount.infinite);
        final loopFuture = c
            .read(loopStatusProvider.notifier)
            .start(paidConfirmed: paidConfirmed);

        for (var i = 0; i < 100 && gen.replies.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        expect(gen.replies, hasLength(1));

        // 第 1 张结束前触发状态变更
        mutateAfterFirst(c, anlas);
        gen.replies[0].complete(GenOutcome.ok);

        if (paidConfirmed) {
          for (var i = 0; i < 100 && gen.replies.length < 2; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          expect(gen.replies, hasLength(2));
          c.read(loopStatusProvider.notifier).stop();
          gen.replies[1].complete(GenOutcome.ok);
        }

        await loopFuture;
        expect(c.read(loopStatusProvider).active, isFalse);
        return gen.replies.length;
      }

      // 1. 中途把尺寸改成大图(1024×1536,要扣点) → 立即熔断
      expect(
        await runScenario(
          paidConfirmed: false,
          mutateAfterFirst: (c, _) =>
              c.read(generateProvider.notifier).setSize(1024, 1536),
        ),
        1,
      );

      // 2. 中途切到非 Opus 账号 → 立即熔断
      expect(
        await runScenario(
          paidConfirmed: false,
          mutateAfterFirst: (_, anlas) => anlas.setSub((
            anlas: 500,
            fixedAnlas: 500,
            purchasedAnlas: 0,
            isOpus: false,
            tier: 1,
            usage: null,
          )),
        ),
        1,
      );

      // 3. V5 模式下 Opus 电池耗尽(isNegative=true) → 立即熔断
      expect(
        await runScenario(
          paidConfirmed: false,
          mutateAfterFirst: (c, anlas) {
            c.read(generateProvider.notifier).setModel('NAI 5.0 Full');
            anlas.setSub((
              anlas: 500,
              fixedAnlas: 500,
              purchasedAnlas: 0,
              isOpus: true,
              tier: 3,
              usage: (
                percent: 0.0,
                isNegative: true,
                secondsToNextPct: 100,
                accounts: 1,
                purchasedPercent: 0.0,
              ),
            ));
          },
        ),
        1,
      );

      // 4. 用户已确认付费(paidConfirmed=true) → 放行第 2 张
      expect(
        await runScenario(
          paidConfirmed: true,
          mutateAfterFirst: (c, _) =>
              c.read(generateProvider.notifier).setSize(1024, 1536),
        ),
        2,
      );
    });

    test('AnlasNotifier.refresh 代次号丢弃乱序慢响应', () async {
      final client = _ControlledAnlasClient();
      final keys = _FakeKeys(const [
        NaiKey(id: 'k1', token: 'tok-1', primary: true),
      ]);
      final c = ProviderContainer(
        overrides: [
          authModeProvider.overrideWith(() => _FakeAuthMode(AuthMode.token)),
          naiKeysStoreProvider.overrideWith(() => keys),
          naiClientProvider.overrideWith((ref, base) => client),
        ],
      );
      addTearDown(c.dispose);

      // 完成 build 首次请求
      final initFuture = c.read(anlasProvider.future);
      await Future<void>.delayed(Duration.zero);
      client.pending['tok-1']!.removeAt(0).complete((
        anlas: 100,
        fixedAnlas: 100,
        purchasedAnlas: 0,
        isOpus: true,
        tier: 3,
        usage: null,
      ));
      expect((await initFuture)?.anlas, 100);

      // 连续两次 refresh:第 1 次慢,第 2 次快
      final r1 = c.read(anlasProvider.notifier).refresh();
      await Future<void>.delayed(Duration.zero);
      final r2 = c.read(anlasProvider.notifier).refresh();
      await Future<void>.delayed(Duration.zero);

      expect(client.pending['tok-1']!.length, 2);
      final slow = client.pending['tok-1']![0];
      final fast = client.pending['tok-1']![1];

      fast.complete((
        anlas: 200,
        fixedAnlas: 200,
        purchasedAnlas: 0,
        isOpus: true,
        tier: 3,
        usage: null,
      ));
      await r2;
      expect(c.read(anlasProvider).value?.anlas, 200);

      // 慢响应迟到,必须被丢弃,不覆写 200
      slow.complete((
        anlas: 50,
        fixedAnlas: 50,
        purchasedAnlas: 0,
        isOpus: false,
        tier: 1,
        usage: null,
      ));
      await r1;
      expect(c.read(anlasProvider).value?.anlas, 200);
      expect(c.read(anlasProvider).value?.isOpus, isTrue);
    });

    test('upscaleV5 与 BackendClient.upscale 支持 GenAbort 中止在途请求', () async {
      final arrivedNai = Completer<void>();
      final naiServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      naiServer.listen((_) {
        if (!arrivedNai.isCompleted) arrivedNai.complete();
      });
      addTearDown(() => naiServer.close(force: true));

      final arrivedBackend = Completer<void>();
      final backendServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      backendServer.listen((req) async {
        if (req.uri.path == '/api/caps') {
          req.response
            ..headers.contentType = ContentType.json
            ..write('{"upscale_binary":true}');
          await req.response.close();
          return;
        }
        if (!arrivedBackend.isCompleted) arrivedBackend.complete();
      });
      addTearDown(() => backendServer.close(force: true));

      await _withRealHttp(() async {
        final naiAbort = GenAbort();
        final naiPending = NaiClient(
          base: 'http://127.0.0.1:${naiServer.port}',
        ).upscaleV5(token: 'tok', imageBase64: 'AAAA', abort: naiAbort);
        await arrivedNai.future;
        naiAbort.abort();
        await expectLater(naiPending, throwsA(isA<NaiException>()));

        BackendClient.clearCachesForTest();
        final backendAbort = GenAbort();
        final backendPending = BackendClient(
          'http://127.0.0.1:${backendServer.port}',
        ).upscale(
          sessionId: 'sid',
          image: Uint8List.fromList([1, 2, 3, 4]),
          width: 64,
          height: 64,
          mode: 'nai5',
          abort: backendAbort,
        );
        await arrivedBackend.future;
        backendAbort.abort();
        await expectLater(backendPending, throwsA(isA<BackendException>()));
      });
    });
  });
}

Future<VibeEncodeCache> _emptyVibeCache(Directory dir) async {
  // VibeEncodeCache.load() 读 path_provider;这里借助临时目录构造内存测试缓存
  return _MemVibeCache(dir);
}

class _MemVibeCache implements VibeEncodeCache {
  _MemVibeCache(this._dir);
  final Directory _dir;
  final _map = <String, String>{};

  @override
  String get dirPath => _dir.path;

  @override
  bool contains(String imageHash, String model, double ie) =>
      _map.containsKey(VibeEncodeCache.fileNameOf(imageHash, model, ie));

  @override
  Future<String?> get(String imageHash, String model, double ie) async =>
      _map[VibeEncodeCache.fileNameOf(imageHash, model, ie)];

  @override
  ({String? path, String? encoding})? sourceOf(
    String imageHash,
    String model,
    double ie,
  ) {
    final v = _map[VibeEncodeCache.fileNameOf(imageHash, model, ie)];
    return v == null ? null : (path: null, encoding: v);
  }

  @override
  Future<void> put(
    String imageHash,
    String model,
    double ie,
    String encoding,
  ) async {
    _map[VibeEncodeCache.fileNameOf(imageHash, model, ie)] = encoding;
  }

  @override
  int get entryCount => _map.length;

  @override
  Future<void> clear() async => _map.clear();

  @override
  Map<String, Set<String>> modelKeysByImage() => const {};

  @override
  List<({String modelKey, double ie})> entriesForImage(String imageHash) =>
      const [];
}
