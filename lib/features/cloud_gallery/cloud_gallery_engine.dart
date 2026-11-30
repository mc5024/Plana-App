import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show compute, listEquals;

import '../../core/net/s3_client.dart';
import '../../core/store/atomic_file.dart';
import '../../core/store/blob_store.dart';
import '../../core/util/image_ops.dart' show makeThumb;
import '../../core/util/log.dart';
import '../../core/util/webp_to_png.dart' show isWebp;
import '../cloud_sync/cloud_sync_engine.dart' show cloudFileName;
import '../gallery/gallery_store.dart';
import '../gallery/models.dart';

/// 一轮同步走到哪一步。每段的总数从一开始就定死,进度条不往回跳。
enum CloudGalleryPhase { checking, uploading, pulling, freeing, downloading }

/// 一轮同步的结果。
class CloudGalleryReport {
  const CloudGalleryReport({
    this.uploaded = 0,
    this.pulled = 0,
    this.freed = 0,
    this.freedBytes = 0,
    this.vanished = 0,
    this.failed = 0,
    this.firstError,
  });

  /// 本轮传上去的张数(云端已有同一张、只是对上号的不算)。
  final int uploaded;

  /// 本轮从云端拉回图库的张数(只拉缩略图和参数,原图点开再拉)。
  final int pulled;

  /// 本轮从本机移走原图的张数与字节数(只留云端)。
  final int freed;
  final int freedBytes;

  /// 云端已经没有了(别的设备彻底删了)、本机也没原图,从图库拿掉的张数。
  final int vanished;
  final int failed;
  final String? firstError;

  bool get idle => uploaded == 0 && pulled == 0 && freed == 0 && vanished == 0;
}

/// 云端占用。
class CloudUsage {
  const CloudUsage({required this.bytes, required this.images});

  /// 前缀下全部对象的大小(原图 + 缩略图 + 参数 + 参考图)。
  final int bytes;

  /// 作品张数(按 meta 数)。
  final int images;
}

/// 拉回来的记录交给图库落盘、编号;返回与入参一一对应的新 id。
typedef CloudRestoreSink = Future<List<String>> Function(
  List<({ResultImage image, GalleryRestoreFiles files})> items,
);

/// 进度回调:`done / total` 是当前阶段内的计数。
typedef CloudGalleryProgress = void Function(
  CloudGalleryPhase phase,
  int done,
  int total,
);

/// 云端里的一张,本机账本记的。
class _Linked {
  const _Linked(this.name, this.sha, this.size, this.thumb);

  /// 原图文件名 `Plana_<时刻>_<哈希 16 位>.<png|webp>`(同 iCloud 同步的命名)。
  final String name;

  /// 原图完整 sha256。
  final String sha;
  final int size;

  /// 云端缩略图的扩展名(jpg / png);空 = 云端没传缩略图。
  final String thumb;

  String get base => cloudBaseOf(name);

  List<Object> toJson() => [name, sha, size, thumb];

  static _Linked? fromJson(Object? j) {
    if (j is! List || j.length < 4) return null;
    final name = j[0], sha = j[1], size = j[2], thumb = j[3];
    if (name is! String || sha is! String || size is! num || thumb is! String) {
      return null;
    }
    return _Linked(name, sha, size.toInt(), thumb);
  }
}

/// 把图库存进用户自己的 S3 兼容存储桶(Cloudflare R2 等),本机清空、换机后
/// 图库照样显示云端的作品。
///
/// **桶里的布局**(`<前缀>/` 下,前缀默认 `plana`):
/// - `images/<名字>`:原图,名字同 iCloud 同步 `Plana_<生成时刻>_<sha256 前 16 位>.png`,
///   同一张图在哪台设备算都同名,传过的不会再传;
/// - `thumbs/<名字去扩展名>.jpg|png`:缩略图(本机清空后图库靠它显示);
/// - `meta/<名字去扩展名>.json`:尺寸、种子、生成时刻、参数快照 —— **最后写**,
///   有它才算传完,列目录只列这一层;
/// - `blobs/<sha256>.bin`:参数快照引用的参考图,内容寻址、各图共用。
///
/// **本机账本**(`<support>/cloud_gallery/state.json`):本机图 id → 云端名字(和哈希、
/// 大小),以及不再自动拉回的名字(图库上限裁掉的)、待删的云端对象。换了桶或前缀
/// 账本整个作废。
///
/// **只留云端**:原图传上去、核对过 ETag 后从本机**挪进**原图缓存(有上限,最旧的
/// 先删),不另复制一份;本机只常驻缩略图和参数快照。点开时先查缓存,没有再拉。
///
/// **删除**:彻底删除(回收站清掉 / 过期)会删云端;移进回收站、图库上限裁剪、
/// 清空图库都只动本机 —— 清空后下一轮会把云端的作品重新拉回图库。
class CloudGalleryEngine extends GalleryRemote {
  CloudGalleryEngine({
    required this.gallery,
    required this.blobs,
    required Directory supportRoot,
    required Directory cacheRoot,
    int cacheCapBytes = kCloudCacheCapBytes,
  }) : _stateFile = File('${supportRoot.path}/cloud_gallery/state.json'),
       cache = OriginalCache(
         Directory('${cacheRoot.path}/$kCloudCacheDir'),
         capBytes: cacheCapBytes,
       );

  final GalleryStore gallery;
  final BlobStore blobs;
  final OriginalCache cache;
  final File _stateFile;

  S3Client? _client;
  String _prefix = 'plana';

  /// 只留云端(见类注释)。由设置页切换。
  bool cloudOnly = true;

  /// 账本或「哪些只在云端」变了(界面据此刷新)。
  void Function()? onChanged;

  String _fp = '';
  Map<String, _Linked> _linked = {};
  Set<String> _skip = {};
  Set<String> _dismissed = {};
  Set<String> _blobsUp = {};
  final _blobsInFlight = <String, Future<void>>{};
  Set<String> _deletes = {};
  int lastSyncAt = 0;
  bool _loaded = false;

  /// 清空图库 / 换桶时加一,在途的一轮据此丢掉手里的结果。
  int _epoch = 0;

  /// 账本里有、但本机没原图的 id(界面显示「云端加载中」用)。
  final Set<String> _remoteOnly = {};
  Set<String> get remoteOnlyIds => Set.unmodifiable(_remoteOnly);

  bool get attached => _client != null;
  int get linkedCount => _linked.length;

  String _imageKey(String name) => '$_prefix/images/$name';
  String _thumbKey(String base, String ext) => '$_prefix/thumbs/$base.$ext';
  String _metaKey(String base) => '$_prefix/meta/$base.json';
  String _blobKey(String hash) => '$_prefix/blobs/$hash.bin';

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      if (!await _stateFile.exists()) return;
      final j = jsonDecode(await _stateFile.readAsString());
      if (j is! Map) return;
      _fp = j['fp'] as String? ?? '';
      lastSyncAt = (j['lastSyncAt'] as num?)?.toInt() ?? 0;
      final linked = j['linked'];
      if (linked is Map) {
        _linked = {
          for (final e in linked.entries)
            if (e.key is String) e.key as String: ?_Linked.fromJson(e.value),
        };
      }
      Set<String> strs(Object? v) =>
          v is List ? {...v.whereType<String>()} : <String>{};
      _skip = strs(j['skip']);
      _dismissed = strs(j['dismissed']);
      _blobsUp = strs(j['blobs']);
      _deletes = strs(j['deletes']);
    } catch (e) {
      // 账本坏了按首轮:哈希对得上的不会重传,云端有的会重新对上号
      logd('[cloud-gallery] 账本读取失败,按首轮同步: $e');
    }
  }

  Future<void> _saving = Future.value();

  /// 落账本。排队写:几路上传同时记账时不会抢同一个临时文件。
  Future<void> _save() => _saving = _saving.then((_) => _write());

  Future<void> _write() async {
    try {
      await writeStringAtomic(
        _stateFile,
        jsonEncode({
          'v': 1,
          'fp': _fp,
          'lastSyncAt': lastSyncAt,
          'linked': {for (final e in _linked.entries) e.key: e.value.toJson()},
          'skip': _skip.toList(),
          'dismissed': _dismissed.toList(),
          'blobs': _blobsUp.toList(),
          'deletes': _deletes.toList(),
        }),
      );
    } catch (e) {
      logd('[cloud-gallery] 账本保存失败: $e');
    }
  }

  void _resetLedger() {
    _epoch++;
    _linked = {};
    _skip = {};
    _dismissed = {};
    _blobsUp = {};
    _deletes = {};
    lastSyncAt = 0;
    _remoteOnly.clear();
  }

  /// 连上一个桶。[fingerprint] 和账本记的不一样(换了桶或前缀)就作废账本。
  Future<void> attach(
    S3Client client, {
    required String prefix,
    required String fingerprint,
  }) async {
    await load();
    if (_fp != fingerprint) {
      _resetLedger();
      _fp = fingerprint;
      await _save();
    }
    if (!identical(_client, client)) _client?.close();
    _client = client;
    _prefix = prefix;
    // 列一遍本机原图目录就够,别逐张查文件:图多时那是几千次文件系统调用,
    // 启动时图库读不在本机的图都要等这一步
    final local = await gallery.localOriginalIds();
    _remoteOnly
      ..clear()
      ..addAll(_linked.keys.where((id) => !local.contains(id)));
    onChanged?.call();
  }

  /// 断开:不再从云端取图,账本留着(连回同一个桶接着用)。
  void detach() {
    _client?.close();
    _client = null;
    onChanged?.call();
  }

  /// 断开并忘掉这个桶:账本作废,原图缓存清掉。
  Future<void> forget() async {
    _client?.close();
    _client = null;
    _resetLedger();
    _fp = '';
    await _save();
    await cache.clear();
    onChanged?.call();
  }

  // ---- GalleryRemote ----

  @override
  bool has(String id) => _client != null && _linked.containsKey(id);

  @override
  String? sha256Of(String id) => _linked[id]?.sha;

  @override
  int? sizeOf(String id) => _linked[id]?.size;

  final Map<String, Future<Uint8List?>> _fetching = {};

  @override
  Future<Uint8List?> fetch(String id) {
    final running = _fetching[id];
    if (running != null) return running;
    final work = _fetch(id);
    _fetching[id] = work;
    return work.whenComplete(() => _fetching.remove(id));
  }

  Future<Uint8List?> _fetch(String id) async {
    final l = _linked[id];
    final client = _client;
    if (l == null || client == null) return null;
    try {
      final cached = await cache.read(l.name);
      // 有人正看着等:插到后台同步的请求前面
      final bytes =
          cached ?? await client.get(_imageKey(l.name), urgent: true);
      if (bytes == null) return null;
      if (cached == null && (await _digest(bytes)).sha != l.sha) {
        logd('[cloud-gallery] 原图校验不一致: ${l.name}');
        return null;
      }
      if (!_linked.containsKey(id)) return bytes; // 下载途中被删了
      if (!cloudOnly) {
        // 本机也留:拉下来就放回图库,缓存里那份让出来
        await gallery.restoreOriginal(id, bytes);
        if (cached != null) await cache.remove(l.name);
        if (_remoteOnly.remove(id)) onChanged?.call();
      } else if (cached == null) {
        // 落缓存(还要顺手裁上限、扫一遍目录)不挡显示
        unawaited(cache.put(l.name, bytes));
      }
      return bytes;
    } catch (e) {
      logd('[cloud-gallery] 拉原图失败 $id: $e');
      return null;
    }
  }

  final Map<String, Future<Uint8List?>> _thumbFetching = {};

  /// 同一张的缩略图同时只拉一次(画布垫图和历史栏常常同时要)。
  @override
  Future<Uint8List?> fetchThumb(String id) {
    final running = _thumbFetching[id];
    if (running != null) return running;
    final work = _fetchThumb(id);
    _thumbFetching[id] = work;
    return work.whenComplete(() => _thumbFetching.remove(id));
  }

  Future<Uint8List?> _fetchThumb(String id) async {
    final l = _linked[id];
    final client = _client;
    if (l == null || client == null) return null;
    try {
      if (l.thumb.isNotEmpty) {
        final bytes = await client.get(
          _thumbKey(l.base, l.thumb),
          urgent: true,
        );
        if (bytes != null) {
          await gallery.writeThumb(id, bytes, jpeg: l.thumb == 'jpg');
          return bytes;
        }
      }
      // 云端没有缩略图(老数据 / 传到一半):拉原图现做一张
      final src = await fetch(id);
      if (src == null) return null;
      final t = await makeThumb(src);
      await gallery.writeThumb(id, t.bytes, jpeg: t.jpeg);
      return t.bytes;
    } catch (e) {
      logd('[cloud-gallery] 拉缩略图失败 $id: $e');
      return null;
    }
  }

  @override
  void purged(List<String> ids) {
    var changed = false;
    for (final id in ids) {
      final l = _linked.remove(id);
      _skip.remove(id);
      if (l == null) continue;
      changed = true;
      _remoteOnly.remove(id);
      // meta 先删:别的设备列目录只认 meta,删到一半也不会再拉到半截的图
      _deletes.addAll([
        _metaKey(l.base),
        _imageKey(l.name),
        if (l.thumb.isNotEmpty) _thumbKey(l.base, l.thumb),
      ]);
      unawaited(cache.remove(l.name));
    }
    if (!changed) return;
    unawaited(_save());
    final client = _client;
    if (client != null) unawaited(_flushDeletes(client));
    onChanged?.call();
  }

  @override
  void forgotten(List<String> ids) {
    var changed = false;
    for (final id in ids) {
      final l = _linked.remove(id);
      _skip.remove(id);
      if (l == null) continue;
      changed = true;
      _remoteOnly.remove(id);
      _dismissed.add(l.base);
    }
    if (!changed) return;
    unawaited(_save());
    onChanged?.call();
  }

  @override
  void cleared() {
    _epoch++;
    _linked = {};
    _skip = {};
    _dismissed = {};
    _remoteOnly.clear();
    unawaited(_save());
    onChanged?.call();
  }

  // ---- 同步 ----

  Future<void>? _deleting;

  Future<void> _flushDeletes(S3Client client) {
    final running = _deleting;
    if (running != null) return running;
    final work = _runDeletes(client);
    // 队列是空的时 work 同步就跑完了,要在它之后才清,不能写在 work 里面
    _deleting = work;
    unawaited(
      work.whenComplete(() {
        if (identical(_deleting, work)) _deleting = null;
      }),
    );
    return work;
  }

  Future<void> _runDeletes(S3Client client) async {
    // 删的途中可能又有新的进来,一直删到空
    while (_deletes.isNotEmpty) {
      final batch = _deletes.toList(); // Set 保留插入顺序:meta 在最前
      final done = <String>[];
      for (final key in batch) {
        try {
          await client.delete(key);
          done.add(key);
        } catch (e) {
          logd('[cloud-gallery] 删除云端对象失败 $key: $e');
          if (e is S3Exception && e.transient) break;
          // 权限之类的硬错误:删不掉也别一直堵着队列
          done.add(key);
        }
      }
      _deletes.removeAll(done);
      await _save();
      if (done.length < batch.length) break; // 断网了,下一轮再删
    }
  }

  /// 跑一轮:删掉待删的 → 列云端 → 传本机新图 → 拉云端有、本机没有的 →
  /// (只留云端)把传好的原图从本机挪进缓存。
  ///
  /// [live]:图库当前的作品;[trashed]:回收站里的(不新传,已传的照常记着,
  /// 彻底删除时才删云端)。[restore] / [vanish] 是交给图库落盘、拿掉记录的出口。
  /// [restoreAll]:图库上限裁掉过的也拉回来。
  Future<CloudGalleryReport> sync({
    required List<ResultImage> Function() live,
    List<ResultImage> Function()? trashed,
    required CloudRestoreSink restore,
    required void Function(List<String> ids) vanish,
    bool restoreAll = false,
    CloudGalleryProgress? onProgress,
  }) async {
    final client = _client;
    if (client == null) throw const S3Exception('还没有连接云端');
    final epoch = _epoch;
    Set<String> alive() => {
      for (final r in live()) r.id,
      for (final r in trashed?.call() ?? const <ResultImage>[]) r.id,
    };
    onProgress?.call(CloudGalleryPhase.checking, 0, 0);
    await load();
    await _flushDeletes(client);

    final remote = <String>{};
    for (final o in await client.list('$_prefix/meta/')) {
      final file = o.key.substring(o.key.lastIndexOf('/') + 1);
      if (!file.endsWith('.json')) continue;
      final base = file.substring(0, file.length - 5);
      if (isCloudBase(base)) remote.add(base);
    }
    final byHash = {for (final b in remote) cloudBaseHash(b): b};
    var uploaded = 0, pulled = 0, failed = 0;
    String? firstError;
    void fail(Object e) {
      failed++;
      firstError ??= '$e';
    }

    // 1. 账本对云端:云端没了的,本机有原图就留着(不再上传),没原图就拿掉
    final vanished = <String>[];
    // 列出来一个都没有却记着一堆,多半是填错了桶 / 前缀,不能据此清本机
    if (remote.isNotEmpty) {
      for (final e in _linked.entries.toList()) {
        if (remote.contains(e.value.base)) continue;
        _linked.remove(e.key);
        _remoteOnly.remove(e.key);
        if (await gallery.hasLocalOriginal(e.key)) {
          _skip.add(e.key);
        } else {
          vanished.add(e.key);
        }
      }
    }
    if (vanished.isNotEmpty && epoch == _epoch) vanish(vanished);

    // 2. 上传本机还没对上号的,从旧到新,[kCloudUploadWorkers] 张一起传。
    // 重绘图的 meta 要记源图的云端名:源图排在前面、先开传,还没传完就等它
    final pending = [
      for (final r in live())
        if (!_linked.containsKey(r.id) && !_skip.contains(r.id)) r,
    ]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    var done = 0;
    if (pending.isNotEmpty) {
      onProgress?.call(CloudGalleryPhase.uploading, 0, pending.length);
    }
    final inFlight = <String, Future<void>>{};
    await _pool(pending, kCloudUploadWorkers, (r) async {
      if (epoch != _epoch) return;
      final finished = Completer<void>();
      inFlight[r.id] = finished.future;
      try {
        final bytes = await gallery.readImage(r.id, remote: false);
        if (bytes != null && bytes.isNotEmpty) {
          final d = await _digest(bytes);
          final existing = byHash[d.sha.substring(0, 16)];
          final l = existing != null
              ? await _adopt(client, existing, bytes, d.sha)
              : await _upload(
                  client,
                  r,
                  bytes,
                  d,
                  source: r.inpaintFrom == null
                      ? null
                      : inFlight[r.inpaintFrom],
                );
          if (epoch == _epoch) {
            _linked[r.id] = l;
            byHash[d.sha.substring(0, 16)] = l.base;
            remote.add(l.base);
            if (existing == null) uploaded++;
          }
        }
      } catch (e) {
        fail(e);
        logd('[cloud-gallery] 上传失败 ${r.id}: $e');
      } finally {
        finished.complete();
      }
      onProgress?.call(CloudGalleryPhase.uploading, ++done, pending.length);
      if (done % 10 == 0) await _save();
    });
    await _save();

    // 3. 拉回云端有、本机没对上号的(只拉缩略图 + 参数)
    if (epoch == _epoch) {
      final linkedBases = {for (final l in _linked.values) l.base};
      final toPull = [
        for (final b in remote)
          if (!linkedBases.contains(b) &&
              (restoreAll || !_dismissed.contains(b)) &&
              !_deletes.contains(_metaKey(b)))
            b,
      ]..sort(); // 名字以生成时刻开头,字典序就是从旧到新
      done = 0;
      if (toPull.isNotEmpty) {
        onProgress?.call(CloudGalleryPhase.pulling, 0, toPull.length);
      }
      final idByName = {for (final e in _linked.entries) e.value.name: e.key};
      for (var i = 0; i < toPull.length && epoch == _epoch; i += 24) {
        final chunk = toPull.sublist(i, math.min(i + 24, toPull.length));
        final got =
            <({_Linked l, ResultImage image, GalleryRestoreFiles files})>[];
        await _pool(chunk, kCloudUploadWorkers, (base) async {
          try {
            final entry = await _readEntry(client, base, idByName);
            if (entry != null) got.add(entry);
          } catch (e) {
            fail(e);
            logd('[cloud-gallery] 拉取失败 $base: $e');
          }
        });
        if (epoch != _epoch) break;
        got.sort((a, b) => a.l.name.compareTo(b.l.name));
        if (got.isNotEmpty) {
          final ids = await restore([
            for (final g in got) (image: g.image, files: g.files),
          ]);
          if (epoch != _epoch) break;
          // 插进去当场就被图库上限裁掉的,记成「不再自动拉」,免得每轮拉了又裁
          final kept = alive();
          for (var k = 0; k < ids.length && k < got.length; k++) {
            if (!kept.contains(ids[k])) {
              _dismissed.add(got[k].l.base);
              continue;
            }
            _linked[ids[k]] = got[k].l;
            idByName[got[k].l.name] = ids[k];
            _remoteOnly.add(ids[k]);
          }
          pulled += got.length;
          if (restoreAll) _dismissed.removeAll([for (final g in got) g.l.base]);
          await _save();
          onChanged?.call();
        }
        done += chunk.length;
        onProgress?.call(CloudGalleryPhase.pulling, done, toPull.length);
      }
    }

    // 4. 只留云端:传好的原图从本机挪进缓存
    var freed = (count: 0, bytes: 0);
    if (cloudOnly && epoch == _epoch) {
      freed = await _freeLocal(alive(), onProgress: onProgress);
    }

    // 账本只留图库里还在的
    final kept = alive();
    if (epoch == _epoch) {
      _linked.removeWhere((id, _) => !kept.contains(id));
      _skip.retainWhere(kept.contains);
      _remoteOnly.retainWhere(kept.contains);
      _dismissed.retainWhere(remote.contains);
    }
    lastSyncAt = DateTime.now().millisecondsSinceEpoch;
    await _save();
    onChanged?.call();
    return CloudGalleryReport(
      uploaded: uploaded,
      pulled: pulled,
      freed: freed.count,
      freedBytes: freed.bytes,
      vanished: vanished.length,
      failed: failed,
      firstError: firstError,
    );
  }

  /// 云端已有同一张(别的设备传的 / 账本丢了):读它的 meta 对上号,不重传。
  Future<_Linked> _adopt(
    S3Client client,
    String base,
    Uint8List bytes,
    String sha,
  ) async {
    final raw = await client.get(_metaKey(base));
    final meta = raw == null ? null : jsonDecode(utf8.decode(raw));
    final ext = isWebp(bytes) ? 'webp' : 'png';
    if (meta is Map) {
      final name = meta['image'] is String
          ? meta['image'] as String
          : '$base.$ext';
      final thumb = meta['thumb'] is String ? meta['thumb'] as String : '';
      return _Linked(name, sha, bytes.length, thumb);
    }
    return _Linked('$base.$ext', sha, bytes.length, '');
  }

  /// 传一张:参考图、原图、缩略图一起传,都到了再写 meta(有 meta 才算传完)。
  /// [source]:重绘图的源图这一轮也在传,写 meta 前等它传完。
  Future<_Linked> _upload(
    S3Client client,
    ResultImage r,
    Uint8List bytes,
    ({String sha, String md5}) d, {
    Future<void>? source,
  }) async {
    final ext = isWebp(bytes) ? 'webp' : 'png';
    final name = cloudFileName(r.createdAt, d.sha.substring(0, 16), ext);
    final base = cloudBaseOf(name);

    // 本机先补齐缩略图:只留云端时原图要挪走,图库全靠它显示
    var thumb = await gallery.readThumbFile(r.id);
    if (thumb == null) {
      final t = await makeThumb(bytes);
      await gallery.writeThumb(r.id, t.bytes, jpeg: t.jpeg);
      thumb = (bytes: t.bytes, jpeg: t.jpeg);
    }
    final thumbExt = thumb.jpeg ? 'jpg' : 'png';

    Object? input;
    final inputText = await gallery.readInputText(r.id);
    if (inputText != null) {
      try {
        input = jsonDecode(inputText);
      } catch (_) {}
    }
    String? etag;
    await Future.wait([
      client
          .put(
            _imageKey(name),
            bytes,
            contentType: ext == 'webp' ? 'image/webp' : 'image/png',
          )
          .then((t) => etag = t),
      client.put(
        _thumbKey(base, thumbExt),
        thumb.bytes,
        contentType: thumb.jpeg ? 'image/jpeg' : 'image/png',
      ),
      for (final ref in _refsOf(input).toSet())
        if (!_blobsUp.contains(ref)) _putBlobOnce(client, ref),
    ]);
    // 单段上传的 ETag 就是内容 MD5:对不上说明传坏了,原图绝不能挪走
    final tag = etag;
    if (tag != null &&
        RegExp(r'^[0-9a-f]{32}$').hasMatch(tag) &&
        tag != d.md5) {
      throw const S3Exception('上传后校验不一致，这张下次重传');
    }
    if (source != null) await source;
    final from = r.inpaintFrom == null ? null : _linked[r.inpaintFrom]?.name;
    final meta = {
      'v': 1,
      'image': name,
      'sha': d.sha,
      'size': bytes.length,
      'thumb': thumbExt,
      'w': r.width,
      'h': r.height,
      'seed': r.seed,
      'badge': r.badge.name,
      't': r.createdAt,
      if (r.batchIndex >= 0) 'bi': r.batchIndex,
      'from': ?from,
      'input': ?input,
    };
    await client.put(
      _metaKey(base),
      Uint8List.fromList(utf8.encode(jsonEncode(meta))),
      contentType: 'application/json',
    );
    return _Linked(name, d.sha, bytes.length, thumbExt);
  }

  /// 传一张参考图。几张图引用同一张、同时在传时只传一次。
  Future<void> _putBlobOnce(S3Client client, String ref) =>
      _blobsInFlight[ref] ??= () async {
        try {
          final blob = await blobs.get(ref);
          if (blob == null) return;
          await client.put(_blobKey(ref), blob);
          _blobsUp.add(ref);
        } finally {
          // 拿掉的就是正在跑的自己,等它的人各自 await 着
          unawaited(_blobsInFlight.remove(ref));
        }
      }();

  /// 读云端一条:meta + 缩略图 + 参数快照引用的参考图(本机没有的)。
  Future<({_Linked l, ResultImage image, GalleryRestoreFiles files})?>
  _readEntry(S3Client client, String base, Map<String, String> idByName) async {
    final raw = await client.get(_metaKey(base));
    if (raw == null) return null;
    final meta = jsonDecode(utf8.decode(raw));
    if (meta is! Map || meta['image'] is! String || meta['sha'] is! String) {
      return null;
    }
    final name = meta['image'] as String;
    final thumbExt = meta['thumb'] is String ? meta['thumb'] as String : '';
    Uint8List? thumb;
    if (thumbExt.isNotEmpty) {
      thumb = await client.get(_thumbKey(base, thumbExt));
    }
    final input = meta['input'];
    for (final ref in _refsOf(input)) {
      if (await blobs.has(ref)) continue;
      final blob = await client.get(_blobKey(ref));
      if (blob == null) continue;
      // 内容寻址:哈希对不上的绝不能进仓(会被当成那张参考图用)
      if ((await _digest(blob)).sha != ref) continue;
      await blobs.put(blob, known: ref);
      _blobsUp.add(ref);
    }
    ResultBadge badge = ResultBadge.none;
    for (final b in ResultBadge.values) {
      if (b.name == meta['badge']) badge = b;
    }
    int n(String k, [int fallback = 0]) =>
        (meta[k] as num?)?.toInt() ?? fallback;
    final from = meta['from'];
    final image = ResultImage(
      id: '',
      width: n('w'),
      height: n('h'),
      seed: n('seed'),
      badge: badge,
      createdAt: n('t'),
      batchIndex: n('bi', -1),
      inpaintFrom: from is String ? idByName[from] : null,
      hasInput: input is Map,
    );
    return (
      l: _Linked(
        name,
        meta['sha'] as String,
        n('size'),
        thumb == null ? '' : thumbExt,
      ),
      image: image,
      files: (
        thumb: thumb,
        thumbJpeg: thumbExt != 'png',
        input: input is Map ? jsonEncode(input) : null,
      ),
    );
  }

  /// 只留云端:账本里已对上号、本机还有原图的,原图挪进缓存。
  Future<({int count, int bytes})> _freeLocal(
    Set<String> alive, {
    CloudGalleryProgress? onProgress,
  }) async {
    final todo = <String>[];
    for (final id in _linked.keys.toList()) {
      if (alive.contains(id) && await gallery.hasLocalOriginal(id)) {
        todo.add(id);
      }
    }
    if (todo.isEmpty) return (count: 0, bytes: 0);
    onProgress?.call(CloudGalleryPhase.freeing, 0, todo.length);
    var count = 0, bytes = 0, done = 0;
    for (final id in todo) {
      final l = _linked[id];
      if (l != null && cloudOnly) {
        try {
          // 缩略图在才挪:挪走之后图库只靠它显示
          if (await gallery.readThumbFile(id) == null) {
            final src = await gallery.readImage(id, remote: false);
            if (src != null) {
              final t = await makeThumb(src);
              await gallery.writeThumb(id, t.bytes, jpeg: t.jpeg);
            }
          }
          if (await gallery.readThumbFile(id) != null &&
              await gallery.moveOriginalTo(id, cache.fileOf(l.name))) {
            count++;
            bytes += l.size;
            _remoteOnly.add(id);
          }
        } catch (e) {
          logd('[cloud-gallery] 移走本机原图失败 $id: $e');
        }
      }
      onProgress?.call(CloudGalleryPhase.freeing, ++done, todo.length);
    }
    await cache.trim();
    onChanged?.call();
    return (count: count, bytes: bytes);
  }

  /// 只留云端的张数与占用(切回「本机也留」时提示要下载多少)。
  ({int count, int bytes}) get remoteOnlyTotal {
    var bytes = 0;
    for (final id in _remoteOnly) {
      bytes += _linked[id]?.size ?? 0;
    }
    return (count: _remoteOnly.length, bytes: bytes);
  }

  /// 把只在云端的原图全部下载回本机(切回「本机也留」、断开之前用)。
  Future<({int done, int failed})> downloadAll({
    CloudGalleryProgress? onProgress,
  }) async {
    final client = _client;
    if (client == null) throw const S3Exception('还没有连接云端');
    final todo = [
      for (final id in _remoteOnly)
        if (_linked.containsKey(id)) id,
    ];
    var ok = 0, failed = 0, done = 0;
    if (todo.isNotEmpty) {
      onProgress?.call(CloudGalleryPhase.downloading, 0, todo.length);
    }
    await _pool(todo, 4, (id) async {
      final l = _linked[id];
      try {
        if (l != null) {
          var bytes = await cache.read(l.name);
          bytes ??= await client.get(_imageKey(l.name));
          if (bytes != null && (await _digest(bytes)).sha == l.sha) {
            await gallery.restoreOriginal(id, bytes);
            await cache.remove(l.name);
            _remoteOnly.remove(id);
            ok++;
          } else {
            failed++;
          }
        }
      } catch (e) {
        failed++;
        logd('[cloud-gallery] 下载原图失败 $id: $e');
      }
      onProgress?.call(CloudGalleryPhase.downloading, ++done, todo.length);
    });
    onChanged?.call();
    return (done: ok, failed: failed);
  }

  /// 云端占用(列一遍前缀)。
  Future<CloudUsage> usage() async {
    final client = _client;
    if (client == null) throw const S3Exception('还没有连接云端');
    var bytes = 0, images = 0;
    for (final o in await client.list('$_prefix/')) {
      bytes += o.size;
      if (o.key.startsWith('$_prefix/meta/') && o.key.endsWith('.json')) {
        images++;
      }
    }
    return CloudUsage(bytes: bytes, images: images);
  }

  /// 试一下这个桶能不能用:列目录、写一个小文件、读回来、删掉。
  static Future<void> probe(S3Client client, String prefix) async {
    await client.list('$prefix/', limit: 1);
    final key = '$prefix/.plana-probe-${DateTime.now().microsecondsSinceEpoch}';
    final data = Uint8List.fromList(utf8.encode('plana'));
    await client.put(key, data, contentType: 'text/plain');
    final back = await client.get(key);
    await client.delete(key);
    if (back == null || !listEquals(back, data)) {
      throw const S3Exception('写进去的内容读回来对不上');
    }
  }
}

/// 参数快照 `{v, refs, state}` 里引用的参考图哈希。
Iterable<String> _refsOf(Object? input) sync* {
  if (input is! Map || input['refs'] is! List) return;
  for (final r in input['refs'] as List) {
    if (r is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(r)) yield r;
  }
}

/// 原图在缓存里的上限。只留云端时最近看过 / 刚传完的原图在这里,超了删最旧的。
const kCloudCacheCapBytes = 256 * 1024 * 1024;

/// 同时传(拉)几张。每张传原图、缩略图(和参考图)几个文件,请求总数由
/// [S3Client.maxInFlight] 兜住。
const kCloudUploadWorkers = 6;

/// 原图缓存目录名(在系统缓存目录下:不进 iCloud 备份,空间紧张时系统可以回收)。
const kCloudCacheDir = 'cloud_gallery';

final _baseRe = RegExp(r'^Plana_\d{8}_\d{6}_([0-9a-f]{16})$');

/// 云端名字去掉扩展名。
String cloudBaseOf(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 ? name.substring(0, dot) : name;
}

bool isCloudBase(String base) => _baseRe.hasMatch(base);

String cloudBaseHash(String base) => _baseRe.firstMatch(base)?.group(1) ?? '';

({String sha, String md5}) _digestSync(Uint8List bytes) =>
    (sha: sha256.convert(bytes).toString(), md5: md5.convert(bytes).toString());

/// 大图在后台 isolate 里算,不卡界面。
Future<({String sha, String md5})> _digest(Uint8List bytes) =>
    bytes.length > 256 * 1024
    ? compute(_digestSync, bytes)
    : Future.value(_digestSync(bytes));

/// 最多 [n] 个并发跑 [f]。
Future<void> _pool<T>(
  List<T> items,
  int n,
  Future<void> Function(T item) f,
) async {
  var next = 0;
  Future<void> worker() async {
    while (next < items.length) {
      await f(items[next++]);
    }
  }

  await Future.wait([
    for (var k = 0; k < math.min(n, items.length); k++) worker(),
  ]);
}

/// 只留云端时的原图缓存:按云端名字存,超过 [capBytes] 删最久没看的。
class OriginalCache {
  OriginalCache(this.dir, {required this.capBytes});

  final Directory dir;
  final int capBytes;

  File fileOf(String name) => File('${dir.path}/$name');

  Future<Uint8List?> read(String name) async {
    try {
      final f = fileOf(name);
      if (!await f.exists()) return null;
      // 摸一下修改时间,裁剪时按它排「最久没看」
      try {
        await f.setLastModified(DateTime.now());
      } catch (_) {}
      return await f.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  Future<void> put(String name, Uint8List bytes) async {
    try {
      await writeBytesAtomic(fileOf(name), bytes);
      await trim();
    } catch (e) {
      logd('[cloud-gallery] 写缓存失败: $e');
    }
  }

  Future<void> remove(String name) async {
    try {
      final f = fileOf(name);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  Future<List<(File, FileStat)>> _entries() async {
    final out = <(File, FileStat)>[];
    try {
      if (!await dir.exists()) return out;
      await for (final e in dir.list()) {
        if (e is File) out.add((e, await e.stat()));
      }
    } catch (_) {}
    return out;
  }

  Future<int> sizeBytes() async {
    var sum = 0;
    for (final (_, st) in await _entries()) {
      sum += st.size;
    }
    return sum;
  }

  /// 超上限时删最久没看的。返回删掉的字节数。
  Future<int> trim() async {
    final entries = await _entries();
    var total = 0;
    for (final (_, st) in entries) {
      total += st.size;
    }
    if (total <= capBytes) return 0;
    entries.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
    var freed = 0;
    for (final (f, st) in entries) {
      if (total <= capBytes) break;
      try {
        await f.delete();
        total -= st.size;
        freed += st.size;
      } catch (_) {}
    }
    return freed;
  }

  Future<void> clear() async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }
}
