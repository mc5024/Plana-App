import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;

import 'package:plana_app/core/net/s3_client.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/features/cloud_gallery/cloud_gallery_config.dart';
import 'package:plana_app/features/cloud_gallery/cloud_gallery_engine.dart';
import 'package:plana_app/features/gallery/gallery_store.dart';
import 'package:plana_app/features/gallery/models.dart';

/// 内存里的一个 S3 桶(路径式地址),ETag 和真 S3 一样给内容 MD5。
class _FakeBucket {
  final objects = <String, Uint8List>{};
  int puts = 0;
  int gets = 0;
  bool offline = false;

  /// 每个请求在路上待多久;并发了几个记在 [peak]。
  Duration delay = Duration.zero;
  int _active = 0;
  int peak = 0;

  http.Client client() => MockClient((req) async {
    _active++;
    if (_active > peak) peak = _active;
    try {
      if (delay > Duration.zero) await Future<void>.delayed(delay);
      return _serve(req);
    } finally {
      _active--;
    }
  });

  http.Response _serve(http.Request req) {
    if (offline) throw http.ClientException('offline');
    expect(req.headers['authorization'], contains('AWS4-HMAC-SHA256'));
    final path = Uri.decodeComponent(req.url.path);
    expect(path, startsWith('/bucket'));
    final key = path.length > '/bucket/'.length
        ? path.substring('/bucket/'.length)
        : '';
    switch (req.method) {
      case 'PUT':
        puts++;
        objects[key] = req.bodyBytes;
        return http.Response(
          '',
          200,
          headers: {'etag': '"${md5.convert(req.bodyBytes)}"'},
        );
      case 'GET' when key.isEmpty:
        final prefix = req.url.queryParameters['prefix'] ?? '';
        final keys = objects.keys.where((k) => k.startsWith(prefix)).toList()
          ..sort();
        final b = StringBuffer(
          '<ListBucketResult><IsTruncated>false</IsTruncated>',
        );
        for (final k in keys) {
          b.write(
            '<Contents><Key>$k</Key><Size>${objects[k]!.length}</Size></Contents>',
          );
        }
        b.write('</ListBucketResult>');
        return http.Response(b.toString(), 200);
      case 'GET':
        gets++;
        final o = objects[key];
        return o == null
            ? http.Response('<Error><Code>NoSuchKey</Code></Error>', 404)
            : http.Response.bytes(o, 200);
      case 'HEAD':
        final o = objects[key];
        return http.Response('', o == null ? 404 : 200);
      case 'DELETE':
        objects.remove(key);
        return http.Response('', 204);
    }
    return http.Response('', 400);
  }

  List<String> keysUnder(String folder) => [
    for (final k in objects.keys)
      if (k.startsWith('plana/$folder/')) k.substring(folder.length + 7),
  ]..sort();
}

Uint8List _png(int seed) {
  final image = img.Image(width: 2, height: 2);
  image.setPixelRgb(0, 0, seed & 0xff, (seed >> 8) & 0xff, 7);
  return img.encodePng(image);
}

Future<Directory> _temp(String name) async {
  final dir = await Directory.systemTemp.createTemp(name);
  addTearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });
  return dir;
}

/// 一台设备:真的 GalleryStore + 引擎,图库列表自己维护(代替 GalleryNotifier)。
class _Device {
  _Device(this.stores, this.engine, this.root, this.cacheRoot);

  final AppStores stores;
  final CloudGalleryEngine engine;
  final Directory root;
  final Directory cacheRoot;
  final results = <ResultImage>[];
  final vanished = <String>[];
  var _restored = 0;

  GalleryStore get gallery => stores.gallery;

  static Future<_Device> open(
    String name,
    _FakeBucket bucket, {
    String prefix = 'plana',
    int cacheCap = kCloudCacheCapBytes,
  }) async {
    final root = await _temp('cg_$name');
    final cache = await _temp('cg_cache_$name');
    final stores = await AppStores.open(rootOverride: root);
    final engine = CloudGalleryEngine(
      gallery: stores.gallery,
      blobs: stores.blobs,
      supportRoot: root,
      cacheRoot: cache,
      cacheCapBytes: cacheCap,
    );
    stores.gallery.remote = engine;
    final d = _Device(stores, engine, root, cache);
    await d.attach(bucket, prefix: prefix);
    return d;
  }

  /// [into]:接到另一个引擎上(模拟重启后新开的那个)。
  Future<void> attach(
    _FakeBucket bucket, {
    String prefix = 'plana',
    CloudGalleryEngine? into,
  }) {
    final cfg = CloudGalleryConfig(
      endpoint: 'https://acc.r2.cloudflarestorage.com',
      bucket: 'bucket',
      accessKeyId: 'AK',
      secretAccessKey: 'SK',
      prefix: prefix,
    );
    return (into ?? engine).attach(
      S3Client(
        cfg.toS3()!,
        client: bucket.client(),
        backoff: (_) => Duration.zero,
      ),
      prefix: cfg.cleanPrefix,
      fingerprint: cfg.fingerprint,
    );
  }

  Future<ResultImage> generate(
    String id,
    Uint8List bytes,
    int createdAt, {
    String? inpaintFrom,
  }) async {
    final r = ResultImage(
      id: id,
      width: 2,
      height: 2,
      seed: 42,
      createdAt: createdAt,
      bytes: bytes,
      inpaintFrom: inpaintFrom,
    );
    await gallery.persistResult(r);
    await gallery.idle;
    results.insert(0, r.stripped());
    return r;
  }

  Future<CloudGalleryReport> sync({bool restoreAll = false}) => engine.sync(
    live: () => results,
    restore: (items) async {
      final ids = <String>[];
      for (final it in items) {
        final id = 'r${_restored++}';
        await gallery.writeRestored(id, it.files);
        results.add(it.image.withId(id));
        ids.add(id);
      }
      return ids;
    },
    vanish: (ids) {
      vanished.addAll(ids);
      results.removeWhere((r) => ids.contains(r.id));
      gallery.deleteResultFiles(ids);
    },
    restoreAll: restoreAll,
  );

  /// 模拟「清空图库」:同 GalleryNotifier.clearAll。
  Future<void> clearAll() async {
    results.clear();
    gallery.remote?.cleared();
    await gallery.clearAllFiles(seq: 100);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('出图后上传原图、缩略图、meta;只留云端时本机原图挪进缓存', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('a', bucket);
    final t = DateTime(2026, 11, 29, 14, 1, 0).millisecondsSinceEpoch;
    final bytes = _png(1);
    await a.generate('gen0', bytes, t);

    final rep = await a.sync();
    expect(rep.uploaded, 1);
    expect(rep.freed, 1);
    final hash = sha256.convert(bytes).toString();
    final base = 'Plana_20261129_140100_${hash.substring(0, 16)}';
    expect(bucket.keysUnder('images'), ['$base.png']);
    expect(bucket.keysUnder('meta'), ['$base.json']);
    expect(bucket.keysUnder('thumbs'), hasLength(1));
    final meta = jsonDecode(
      utf8.decode(bucket.objects['plana/meta/$base.json']!),
    );
    expect(meta['sha'], hash);
    expect(meta['t'], t);
    expect(meta['seed'], 42);

    // 本机原图没了(挪进缓存),缩略图还在;读原图命中缓存,不走网络
    expect(await a.gallery.readImage('gen0', remote: false), isNull);
    expect(await a.gallery.readThumbFile('gen0'), isNotNull);
    expect(a.engine.remoteOnlyIds, {'gen0'});
    final gets = bucket.gets;
    expect(await a.gallery.readImage('gen0'), bytes);
    expect(bucket.gets, gets);

    // 缓存被系统清掉后从云端拉
    await a.engine.cache.clear();
    expect(await a.gallery.readImage('gen0'), bytes);
    expect(bucket.gets, gets + 1);

    // 再同步一轮什么都不用传
    final again = await a.sync();
    expect(again.idle, isTrue);
  });

  test('几张一起传;重绘图等源图传完,meta 记得上源图', () async {
    final bucket = _FakeBucket()..delay = const Duration(milliseconds: 20);
    final a = await _Device.open('par', bucket);
    final t = DateTime(2026, 11, 29, 14, 1, 0).millisecondsSinceEpoch;
    await a.generate('src', _png(1), t);
    await a.generate('re', _png(2), t + 1000, inpaintFrom: 'src');
    for (var i = 0; i < 10; i++) {
      await a.generate('g$i', _png(10 + i), t + 2000 + i * 1000);
    }

    final rep = await a.sync();
    expect(rep.uploaded, 12);
    expect(rep.failed, 0);
    expect(bucket.keysUnder('meta'), hasLength(12));
    expect(bucket.peak, greaterThan(3), reason: '多张同时在传');
    expect(bucket.peak, lessThanOrEqualTo(kS3MaxInFlight));

    final srcName = bucket
        .keysUnder('images')
        .firstWhere(
          (k) =>
              k.contains(sha256.convert(_png(1)).toString().substring(0, 16)),
        );
    final reHash = sha256.convert(_png(2)).toString().substring(0, 16);
    final reMeta = jsonDecode(
      utf8.decode(
        bucket.objects[bucket.objects.keys.firstWhere(
          (k) => k.startsWith('plana/meta/') && k.contains(reHash),
        )]!,
      ),
    );
    expect(reMeta['from'], srcName);
  });

  test('清空本机图库后,下一轮从云端拉回缩略图和记录', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('a', bucket);
    await a.generate('gen0', _png(1), 1000);
    await a.generate('gen1', _png(2), 2000);
    await a.sync();

    await a.clearAll();
    expect(a.results, isEmpty);
    final rep = await a.sync();
    expect(rep.pulled, 2);
    expect(a.results.map((r) => r.createdAt), [1000, 2000]);
    final r = a.results.first;
    expect(r.seed, 42);
    expect(await a.gallery.readThumbFile(r.id), isNotNull);
    expect(await a.gallery.readImage(r.id), _png(1));
    expect(a.engine.has(r.id), isTrue);
  });

  test('第二台设备连同一个桶:拉回作品;同一张图不重传', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('a', bucket);
    await a.generate('gen0', _png(1), 1000);
    await a.sync();

    final b = await _Device.open('b', bucket);
    // B 本机也有一张一模一样的(比如两边各自导入过)
    await b.generate('gen0', _png(1), 1000);
    await b.generate('gen1', _png(3), 3000);
    final puts = bucket.puts;
    final rep = await b.sync();
    expect(rep.uploaded, 1, reason: '只有 _png(3) 是新的');
    expect(rep.pulled, 0, reason: '_png(1) 已经对上号,不会再拉一份');
    expect(bucket.puts - puts, 3, reason: '一张新图 = 原图 + 缩略图 + meta');
    expect(bucket.keysUnder('meta'), hasLength(2));

    final rep2 = await a.sync();
    expect(rep2.pulled, 1);
    expect(a.results, hasLength(2));
  });

  test('彻底删除会删云端;另一台设备上只在云端的那张随之拿掉', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('a', bucket);
    await a.generate('gen0', _png(1), 1000);
    await a.generate('gen1', _png(2), 2000);
    await a.sync();
    final b = await _Device.open('b', bucket);
    await b.sync();
    expect(b.results, hasLength(2));

    a.engine.purged(['gen0']);
    a.results.removeWhere((r) => r.id == 'gen0');
    await a.sync();
    expect(bucket.keysUnder('meta'), hasLength(1));
    expect(bucket.keysUnder('images'), hasLength(1));

    final rep = await b.sync();
    expect(rep.vanished, 1);
    expect(b.results.map((r) => r.createdAt), [2000]);
  });

  test('图库上限裁掉的不自动拉回;「恢复全部」拉回', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('a', bucket);
    await a.generate('gen0', _png(1), 1000);
    await a.generate('gen1', _png(2), 2000);
    await a.sync();

    a.engine.forgotten(['gen0']);
    a.results.removeWhere((r) => r.id == 'gen0');
    expect((await a.sync()).pulled, 0);
    expect((await a.sync(restoreAll: true)).pulled, 1);
    expect(a.results, hasLength(2));
  });

  test('本机也留:不挪原图;拉回的作品点开后原图写回本机', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('a', bucket);
    a.engine.cloudOnly = false;
    await a.generate('gen0', _png(1), 1000);
    final rep = await a.sync();
    expect(rep.freed, 0);
    expect(await a.gallery.readImage('gen0', remote: false), isNotNull);

    final b = await _Device.open('b', bucket);
    b.engine.cloudOnly = false;
    await b.sync();
    final id = b.results.single.id;
    expect(await b.gallery.hasLocalOriginal(id), isFalse);
    expect(await b.gallery.readImage(id), _png(1));
    expect(await b.gallery.hasLocalOriginal(id), isTrue);
    expect(b.engine.remoteOnlyIds, isEmpty);
  });

  test('切回本机也留后「全部下载回本机」', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('a', bucket);
    await a.generate('gen0', _png(1), 1000);
    await a.generate('gen1', _png(2), 2000);
    await a.sync();
    expect(a.engine.remoteOnlyTotal.count, 2);

    a.engine.cloudOnly = false;
    final got = await a.engine.downloadAll();
    expect(got.done, 2);
    expect(await a.gallery.readImage('gen0', remote: false), _png(1));
    expect(a.engine.remoteOnlyIds, isEmpty);
  });

  test('原图缓存超上限删最旧的', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('a', bucket, cacheCap: 1);
    await a.generate('gen0', _png(1), 1000);
    await a.sync();
    expect(await a.engine.cache.sizeBytes(), 0);
    // 缓存装不下也照样能从云端读到
    expect(await a.gallery.readImage('gen0'), _png(1));
  });

  test('换了前缀就是另一套数据:账本作废,不会把旧桶的对应关系带过去', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('a', bucket);
    await a.generate('gen0', _png(1), 1000);
    await a.sync();
    expect(a.engine.linkedCount, 1);

    await a.attach(bucket, prefix: 'other');
    expect(a.engine.linkedCount, 0);
    expect(a.engine.has('gen0'), isFalse);
  });

  test('云端整个列不出东西时不动本机记录', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('a', bucket);
    await a.generate('gen0', _png(1), 1000);
    await a.sync();
    bucket.objects.clear();
    final rep = await a.sync();
    expect(rep.vanished, 0);
    expect(a.results, hasLength(1));
  });

  test('断网时拉原图返回 null,不抛', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('a', bucket);
    await a.generate('gen0', _png(1), 1000);
    await a.sync();
    await a.engine.cache.clear();
    bucket.offline = true;
    expect(await a.gallery.readImage('gen0'), isNull);
  });

  test('读不到本机缩略图时从云端拉缩略图,不拉原图', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('a', bucket);
    await a.generate('gen0', _png(1), 1000);
    await a.sync();
    await a.clearAll();
    await a.sync();
    final id = a.results.single.id;
    // 删掉本机缩略图,模拟只拉到 meta 的情况
    final thumb = await a.gallery.readThumbFile(id);
    expect(thumb, isNotNull);
    a.gallery.deleteResultFiles([id]);
    await a.gallery.idle;
    final gets = bucket.gets;
    expect(await a.gallery.readThumb(id), thumb!.bytes);
    expect(bucket.gets, gets + 1);
  });

  test('重启后认得出哪些只在云端;点开先读本机缓存,不再下载', () async {
    final bucket = _FakeBucket();
    final a = await _Device.open('restart', bucket);
    await a.generate('gen0', _png(1), 1000);
    await a.generate('gen1', _png(2), 2000);
    await a.sync();
    expect(a.engine.remoteOnlyIds, {'gen0', 'gen1'});

    // 模拟重启:新开一个引擎,读同一份账本和原图缓存
    final engine = CloudGalleryEngine(
      gallery: a.gallery,
      blobs: a.stores.blobs,
      supportRoot: a.root,
      cacheRoot: a.cacheRoot,
    );
    a.gallery.remote = engine;
    await a.attach(bucket, into: engine);
    expect(engine.remoteOnlyIds, {'gen0', 'gen1'});

    final gets = bucket.gets;
    expect(await a.gallery.readImage('gen1'), _png(2));
    expect(await a.gallery.readThumb('gen0'), isNotNull);
    expect(bucket.gets, gets, reason: '原图在缓存、缩略图在本机,一个请求都不发');
  });

  test('同一张的缩略图同时要两次只拉一次', () async {
    final bucket = _FakeBucket()..delay = const Duration(milliseconds: 20);
    final a = await _Device.open('thumb_once', bucket);
    await a.generate('gen0', _png(1), 1000);
    await a.sync();
    final gets = bucket.gets;
    final got = await Future.wait([
      a.engine.fetchThumb('gen0'),
      a.engine.fetchThumb('gen0'),
    ]);
    expect(got[0], isNotNull);
    expect(got[1], got[0]);
    expect(bucket.gets, gets + 1);
  });
}
