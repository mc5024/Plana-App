import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../store/atomic_file.dart';
import 'user_agent.dart';

/// 远端图片的磁盘缓存(`<support>/img_cache/<sha1(url)>`)。
///
/// **为什么必须自己做**:Flutter 的 `Image.network` 走 `NetworkImage` →
/// dart:io `HttpClient`,而 `HttpClient` **没有 HTTP 缓存实现** —— 响应头里的
/// `Cache-Control` / `ETag` 一概不生效。唯一的缓存是 `PaintingBinding.imageCache`
/// (内存,默认 1000 张 / 100 MiB,存的还是**解码后位图**),杀进程即空。
/// 结果就是:每次冷启动重下全部缩略图、来回滚动反复重下、离线完全不可用。
///
/// 目录由 [bind] 在 `AppStores.open()` 里挂上。用静态量而不是 provider,是因为
/// [RemoteImageProvider] 是 `ImageProvider`,拿不到 `ref`(同 `Haptics.enabled`)。
/// 没挂上时整层降级为「直连不缓存」,不影响功能。
abstract final class RemoteImageStore {
  static Directory? _dir;

  /// 磁盘缓存上限;超出时 [trim] 删最久未用的(启动后台维护里跑一次)。
  static const maxBytes = 512 << 20;

  /// 命中后回写 mtime 的最小间隔 —— 滚动列表每帧都 touch 一次太浪费,
  /// 天级粒度足够把「常看的」和「一年没碰的」区分开。
  static const _touchAfter = Duration(days: 1);

  /// 验证器旁文件的后缀。内容第一行 = 服务端给的 ETag **原样**(含引号,
  /// If-None-Match 要逐字回传,没给为空行),第二行 [_immutableMark] = 服务端
  /// 声明过 `Cache-Control: immutable`;它自己的 mtime = 上次验证的时刻。
  ///
  /// 单开一个文件而不是塞进主文件:主文件是喂给解码器的裸字节,
  /// 加个头就得所有读路径都先剥一层,还会把老缓存全作废。
  static const _validatorExt = '.v';

  static const _immutableMark = 'immutable';

  static String _validatorText(String? etag, {required bool immutable}) =>
      immutable ? '${etag ?? ''}\n$_immutableMark' : etag ?? '';

  /// 内容变了就给这个 URL 换一个**缓存键**(见 [RemoteImageProvider.version])。
  ///
  /// 只把磁盘那份换掉不够:内存层(`PaintingBinding.imageCache`)存的是解码后
  /// 位图,键里没有任何内容信息 —— 不换键的话屏幕上挂着的、以及重进页面拿到的
  /// 都还是旧图,只有杀进程或清缓存才会变。[revision] 变一次,所有 [RemoteImage]
  /// 跟着重建,新键自然从磁盘拿到新字节。
  static final revision = ValueNotifier<int>(0);
  static final _versions = <String, int>{};

  static int versionOf(String url) => _versions[url] ?? 0;

  /// 上次回源验证的时刻(按 URL)。
  ///
  /// ⚠ 这个和磁盘上的 ETag 旁文件是**两件事**,必须分开记:旁文件只有服务端
  /// 真给了 ETag 才有,而「验过没有」对不给 ETag 的服务端同样成立。原来把两者
  /// 合成一个判断(没旁文件 = 没验过),于是不发 ETag 的图**每次加载都回源**,
  /// 而回源必然 200 → 换缓存键 → 重建 → 再加载 → 再回源,直接转成死循环。
  ///
  /// **不落盘**:落盘要给每个 URL 多一个文件,而这个信息只值一个进程周期 ——
  /// 冷启动后每张图重验一次本来就是想要的。
  static final _checkedAt = <String, DateTime>{};

  static bool checkedRecently(String url, Duration within) {
    final at = _checkedAt[url];
    return at != null && DateTime.now().difference(at) < within;
  }

  static void markChecked(String url) => _checkedAt[url] = DateTime.now();

  static void _bumpVersion(String url) {
    _versions[url] = versionOf(url) + 1;
    revision.value++;
  }

  static void bind(Directory supportRoot) =>
      _dir = Directory('${supportRoot.path}/img_cache');

  /// 缓存目录;没挂上为 null。
  static Directory? get dir => _dir;

  static File? _fileOf(String url) {
    final d = _dir;
    if (d == null) return null;
    return File('${d.path}/${sha1.convert(utf8.encode(url))}');
  }

  static File? _validatorOf(String url) {
    final f = _fileOf(url);
    return f == null ? null : File('${f.path}$_validatorExt');
  }

  /// 上次验证的结果:(ETag 原文, 验证时刻, 是否 immutable)。没有旁文件(老缓存/
  /// 服务端既没给 ETag 也没声明 immutable)返回 null —— 调用方按「该验一次」处理,
  /// 一次 200 回来就补上了。
  static Future<({String etag, DateTime at, bool immutable})?> validator(
    String url,
  ) async {
    final f = _validatorOf(url);
    if (f == null) return null;
    try {
      final st = await f.stat();
      if (st.type == FileSystemEntityType.notFound) return null;
      final lines = (await f.readAsString()).split('\n');
      final etag = lines.first.trim();
      final immutable = lines.skip(1).any((l) => l.trim() == _immutableMark);
      if (etag.isEmpty && !immutable) return null;
      return (etag: etag, at: st.modified, immutable: immutable);
    } catch (_) {
      return null;
    }
  }

  /// 304 之后刷新新鲜期:内容没变,但「刚验过」这件事要记下来。
  /// [immutable] = 这次响应声明了 immutable,补记进旁文件。
  static Future<void> touchValidator(
    String url, {
    bool immutable = false,
  }) async {
    final f = _validatorOf(url);
    if (f == null) return;
    try {
      if (!await f.exists()) return;
      if (immutable) {
        final etag = (await f.readAsString()).split('\n').first.trim();
        await writeBytesAtomic(
          f,
          utf8.encode(_validatorText(etag, immutable: true)),
        );
      } else {
        await f.setLastModified(DateTime.now());
      }
    } catch (_) {}
  }

  /// 已落盘的缓存文件路径;没有为 null。
  static Future<String?> cachedPath(String url) async {
    final f = _fileOf(url);
    if (f == null) return null;
    try {
      final st = await f.stat();
      return st.type == FileSystemEntityType.notFound || st.size == 0
          ? null
          : f.path;
    } catch (_) {
      return null;
    }
  }

  static Future<Uint8List?> read(String url) async {
    final f = _fileOf(url);
    if (f == null) return null;
    try {
      final st = await f.stat();
      if (st.type == FileSystemEntityType.notFound) return null;
      final bytes = await f.readAsBytes();
      if (bytes.isEmpty) return null;
      if (DateTime.now().difference(st.modified) > _touchAfter) {
        unawaited(_touch(f));
      }
      return bytes;
    } catch (_) {
      return null;
    }
  }

  /// 删除无法解码的旧缓存。修复热链请求后，用户设备上可能仍留着
  /// 之前误缓存的 HTML 错误页；仅 evict 内存缓存不足以触发重新下载。
  static Future<void> invalidate(String url) async {
    final f = _fileOf(url);
    final v = _validatorOf(url);
    try {
      if (f != null && await f.exists()) await f.delete();
      if (v != null && await v.exists()) await v.delete();
    } catch (_) {}
    _checkedAt.remove(url);
  }

  /// 原子写:文件名是 **URL** 的哈希而非内容的,半截文件没法自证损坏,
  /// 会被后续 [read] 当成有效缓存直接喂给解码器。
  ///
  /// [etag] 是服务端这次给的验证器,[immutable] 是这次响应声明了 immutable,
  /// 一并落到旁文件(见 [_validatorExt])。
  /// [replaced] = 这次是换掉了已有的内容(而不是首次下载),那就要给这个 URL
  /// 换一个缓存键,把内存里那份旧位图顶掉。
  static Future<void> write(
    String url,
    Uint8List bytes, {
    String? etag,
    bool immutable = false,
    bool replaced = false,
  }) async {
    final f = _fileOf(url);
    if (f == null) return;
    try {
      await writeBytesAtomic(f, bytes);
      final v = _validatorOf(url);
      if (v != null) {
        if ((etag != null && etag.isNotEmpty) || immutable) {
          await writeBytesAtomic(
            v,
            utf8.encode(_validatorText(etag, immutable: immutable)),
          );
        } else if (await v.exists()) {
          // 服务端这次没给 ETag:旧验证器已经对不上内容了,留着会误判 304
          await v.delete();
        }
      }
    } catch (_) {}
    if (replaced) _bumpVersion(url);
  }

  static Future<void> _touch(File f) async {
    try {
      await f.setLastModified(DateTime.now());
    } catch (_) {}
  }

  /// 超出 [limit] 时按 mtime 从旧到新删到达标。
  static Future<void> trim({int limit = maxBytes}) async {
    final d = _dir;
    if (d == null) return;
    try {
      if (!await d.exists()) return;
      final files = <({File f, int size, DateTime at})>[];
      var total = 0;
      await for (final ent in d.list(followLinks: false)) {
        if (ent is! File) continue;
        // 验证器旁文件不单独参与淘汰:它几十字节,而且脱离主文件毫无意义
        if (ent.path.endsWith(_validatorExt)) continue;
        try {
          final st = await ent.stat();
          files.add((f: ent, size: st.size, at: st.modified));
          total += st.size;
        } catch (_) {}
      }
      if (total <= limit) return;
      files.sort((a, b) => a.at.compareTo(b.at));
      for (final e in files) {
        if (total <= limit) break;
        try {
          await e.f.delete();
          total -= e.size;
          // 主文件走了,验证器留着只会在下次下载后误判 304
          final v = File('${e.f.path}$_validatorExt');
          if (await v.exists()) await v.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// 清空(存储管理用)。删掉只是下次要重下,不丢任何用户数据。
  static Future<void> clear() async {
    final d = _dir;
    try {
      if (d != null && await d.exists()) {
        await for (final ent in d.list(followLinks: false)) {
          if (ent is File) {
            try {
              await ent.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
    // 内存那几份**无条件**倒掉:磁盘目录还不存在(没缓存过任何图)时,
    // 版本号和「验过」标记照样可能有本次会话攒下的条目 —— 早退会把它们漏下。
    // 内存层也要一起倒,否则刚清完的图还在屏幕上挂着,数字对不上观感。
    // imageCache.clear() 碰不到已经挂在 widget 上的那些(它们持有 live image),
    // 所以再动一下版本号,让 RemoteImage 重建、重新解析。
    PaintingBinding.instance.imageCache.clear();
    _versions.clear();
    _checkedAt.clear();
    revision.value++;
  }
}

/// 带磁盘缓存的网络图 provider。行为对齐 `NetworkImage`:同 URL 相等、
/// 走 `imageCache` 内存层、加载失败把自己从内存缓存里踢掉(否则错误态被缓存,
/// 网络恢复了也不会重试)。
@immutable
class RemoteImageProvider extends ImageProvider<RemoteImageProvider> {
  const RemoteImageProvider(
    this.url, {
    this.scale = 1.0,
    this.version = 0,
    this.headers,
  });

  final String url;
  final double scale;

  /// 内容版本(见 [RemoteImageStore.versionOf])。**只为缓存键存在**:
  /// 同一个 URL 换了内容时它 +1,于是内存里那份解码后的旧位图不再命中。
  /// 加载路径根本不看它 —— 字节永远以磁盘上那份为准。
  final int version;

  /// 附加请求头(如外站图床要求的 User-Agent)。不参与缓存键。
  final Map<String, String>? headers;

  static final _client = http.Client();
  static const _timeout = Duration(seconds: 30);

  /// 后台回源验证的超时。比首次下载短:它是锦上添花,拖着不放只是占连接。
  static const _revalidateTimeout = Duration(seconds: 15);

  /// 缓存命中后多久才值得再问一次服务端。
  ///
  /// 没声明 immutable 的图按 `Cache-Control: no-cache` 对待(每次都该验),但一屏
  /// 几十张图逐张验太吵;留一分钟的窗口,进出页面不会重复问,而作者改完图最多
  /// 一分钟就能在 app 上看见。声明了 immutable 的不再验。
  static const _revalidateAfter = Duration(minutes: 1);

  /// 正在回源验证的 URL。一张图会被多个 widget(或反复重建)同时解析,
  /// 不去重就是同一个 URL 并发问好几次。
  static final _validating = <String>{};

  /// 正在首次下载的 URL。同一张图按不同解码宽解析是不同的缓存键,
  /// 各自走一遍 [_load],不去重就是同一个 URL 并发下好几份。
  static final _downloading = <String, Future<Uint8List>>{};

  /// 首次下载后还没写完的落盘。解码失败要删缓存时得等它写完再删,
  /// 不然删在前、写在后,坏文件又落回去。
  static final _flushing = <String, Future<void>>{};

  @override
  Future<RemoteImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<RemoteImageProvider>(this);

  @override
  ImageStreamCompleter loadImage(
    RemoteImageProvider key,
    ImageDecoderCallback decode,
  ) {
    final chunks = StreamController<ImageChunkEvent>();
    return MultiFrameImageStreamCompleter(
      codec: _load(key, decode, chunks),
      chunkEvents: chunks.stream,
      scale: key.scale,
      debugLabel: key.url,
      informationCollector: () => [ErrorDescription('URL: ${key.url}')],
    );
  }

  Future<ui.Codec> _load(
    RemoteImageProvider key,
    ImageDecoderCallback decode,
    StreamController<ImageChunkEvent> chunks,
  ) async {
    try {
      final hit = await RemoteImageStore.read(key.url);
      if (hit != null) {
        // 旧版本可能把 Gelbooru 的 HTML 403 页面写进了缓存。缓存命中
        // 也必须经过解码；失败后删除旧文件并在本次请求中重新下载。
        // 过期的**在后台**回源验证 —— 阻塞等 304 会把「秒开」变成「每张图都先等
        // 一个来回」;真拿到新内容时 write(replaced: true) 会换掉缓存键。
        try {
          unawaited(_revalidate(key.url, headers: key.headers));
          return await decode(await ui.ImmutableBuffer.fromUint8List(hit));
        } catch (_) {
          await RemoteImageStore.invalidate(key.url);
        }
      }
      final bytes = await _shared(key.url, chunks, key.headers);
      try {
        return await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
      } catch (_) {
        // 热链保护的站点可能回 200 的 HTML 页。解不出来就别留在磁盘缓存里,
        // 不然请求头修好了,坏图照样从缓存里读出来
        await _flushing[key.url];
        await RemoteImageStore.invalidate(key.url);
        rethrow;
      }
    } catch (_) {
      // 与 NetworkImage 同款:微任务里踢缓存,让下次 build 能真的重试
      scheduleMicrotask(() {
        PaintingBinding.instance.imageCache.evict(key);
      });
      rethrow;
    } finally {
      unawaited(chunks.close());
    }
  }

  /// 首次下载,同一个 URL 正在下(或刚下完还没落盘)就跟着那一份。
  static Future<Uint8List> _shared(
    String url, [
    StreamController<ImageChunkEvent>? chunks,
    Map<String, String>? headers,
  ]) {
    if (_downloading[url] case final f?) return f;
    final f = _fetch(url, chunks, headers: headers);
    _downloading[url] = f;
    f.then((_) {}, onError: (_) {
      _downloading.remove(url);
    });
    return f;
  }

  /// 首次下载并落盘。进度只报给发起这次下载的那一路。
  static Future<Uint8List> _fetch(
    String url,
    StreamController<ImageChunkEvent>? chunks, {
    Map<String, String>? headers,
  }) async {
    final (:bytes, :etag, :immutable) = await _download(
      url,
      chunks,
      headers: headers,
    ).timeout(_timeout);
    // 落盘是旁路:写失败只是下次还得重下,不该连累这一次显示。
    // 落盘完成前别从 _downloading 里摘掉,这段时间里来要字节的直接拿这一份
    final flush = RemoteImageStore.write(
      url,
      bytes,
      etag: etag,
      immutable: immutable,
    );
    _flushing[url] = flush;
    unawaited(
      flush.whenComplete(() {
        _downloading.remove(url);
        _flushing.remove(url);
      }),
    );
    return bytes;
  }

  /// 回源验证:带 `If-None-Match` 问一次。
  ///
  /// 304 → 内容没变,刷一下新鲜期就完事(响应约 200 字节)。
  /// 200 → 拿字节和缓存比,**真的不一样才换缓存键**;一样就只记一下验过。
  /// 出错(离线/超时/非预期状态码)→ 什么也不做,继续用缓存。
  ///
  /// ⚠ 每一步都得防这条回路:换缓存键 → provider 相等性变化 → Flutter 重新
  /// resolve → 再走一次 _load → 又发起验证。只要有一步**无条件**换键,就是
  /// 死循环(不发 ETag 的服务端曾经就踩在这上面,预览图肉眼可见地反复刷新)。
  static Future<void> _revalidate(
    String url, {
    Map<String, String>? headers,
  }) async {
    if (!_validating.add(url)) return;
    try {
      // 新鲜期对「验过没有」生效,而不是对「有没有 ETag」生效
      if (RemoteImageStore.checkedRecently(url, _revalidateAfter)) return;
      final v = await RemoteImageStore.validator(url);
      if (v != null && v.immutable) return;
      if (v != null && DateTime.now().difference(v.at) < _revalidateAfter) {
        return; // 上个进程刚验过(旁文件的 mtime 跨启动还在)
      }
      final req = http.Request('GET', Uri.parse(url));
      req.headers.addAll(_headersForUrl(url));
      if (headers != null) req.headers.addAll(headers);
      if (v != null && v.etag.isNotEmpty) req.headers['If-None-Match'] = v.etag;
      final resp = await _client.send(req).timeout(_revalidateTimeout);
      // 拿到任何一个完整响应就算验过。放在分支之前:非 200 那条也得记,
      // 否则一个稳定报 403 的地址会被每次加载重试一遍。
      RemoteImageStore.markChecked(url);
      if (resp.statusCode == 304) {
        await resp.stream.drain<void>();
        await RemoteImageStore.touchValidator(
          url,
          immutable: _isImmutable(resp.headers),
        );
        return;
      }
      if (resp.statusCode != 200) {
        await resp.stream.drain<void>();
        return;
      }
      final contentType = (resp.headers['content-type'] ?? '').toLowerCase();
      if (contentType.startsWith('text/html') ||
          contentType.startsWith('text/plain')) {
        await resp.stream.drain<void>();
        return;
      }
      final bytes = await resp.stream.toBytes();
      if (bytes.isEmpty) return;
      // 不发 ETag、或者不认 If-None-Match 的服务端每次都回 200,内容却没变。
      // 无条件当成「换了」既白白重解码一次,也会把上面那条回路踩响。
      final same = _sameBytes(await RemoteImageStore.read(url), bytes);
      await RemoteImageStore.write(
        url,
        bytes,
        etag: resp.headers['etag'],
        immutable: _isImmutable(resp.headers),
        replaced: !same,
      );
    } catch (_) {
      // 离线照旧看缓存 —— 验证失败绝不该让已经能显示的图变成错误态
    } finally {
      _validating.remove(url);
    }
  }

  /// 先比长度再逐字节 —— 预览图都是几十 KB,这点开销远小于一次解码。
  static bool _sameBytes(Uint8List? a, Uint8List b) {
    if (a == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Some public galleries use hotlink protection. A plain `Image.network`
  /// request has neither a browser-like user agent nor a referrer, so
  /// Gelbooru returns its HTML listing page instead of the JPEG. Keep this
  /// small source-aware header set in the shared provider so cards, detail
  /// pages and the disk-cache revalidator behave identically.
  static Map<String, String> _headersForUrl(String url) {
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    // donmai 的图床也按站方要求带账号 ID(见 user_agent.dart)
    final headers = <String, String>{'User-Agent': userAgentFor(url)};
    if (host == 'gelbooru.com' || host.endsWith('.gelbooru.com')) {
      headers['Referer'] = 'https://gelbooru.com/';
    } else if (host == 'aitag.win' || host.endsWith('.aitag.win')) {
      headers['Referer'] = 'https://aitag.win/';
    } else if (host == 'ai-img.10118899.xyz') {
      headers['Referer'] = 'https://aitag.win/';
    } else if (host == 'danbooru.donmai.us' || host.endsWith('.donmai.us')) {
      headers['Referer'] = 'https://danbooru.donmai.us/';
    }
    return headers;
  }

  /// [chunks] = null:不关心进度([fetchRemoteImageBytes] 那条路会用到)。
  static bool _isImmutable(Map<String, String> headers) =>
      (headers['cache-control'] ?? '')
          .split(',')
          .any((d) => d.trim().toLowerCase() == 'immutable');

  static Future<({Uint8List bytes, String? etag, bool immutable})> _download(
    String url,
    StreamController<ImageChunkEvent>? chunks, {
    Map<String, String>? headers,
  }) async {
    final uri = Uri.parse(url);
    // 站点防盗链要的头在前,调用方显式给的(如外站图床要求的 User-Agent)覆盖它
    final req = http.Request('GET', uri)..headers.addAll(_headersForUrl(url));
    if (headers != null) req.headers.addAll(headers);
    final resp = await _client.send(req);
    if (resp.statusCode != 200) {
      throw NetworkImageLoadException(statusCode: resp.statusCode, uri: uri);
    }
    final contentType = (resp.headers['content-type'] ?? '').toLowerCase();
    if (contentType.startsWith('text/html') ||
        contentType.startsWith('text/plain')) {
      await resp.stream.drain<void>();
      throw NetworkImageLoadException(statusCode: resp.statusCode, uri: uri);
    }
    final total = resp.contentLength;
    final buf = BytesBuilder(copy: false);
    await for (final part in resp.stream) {
      buf.add(part);
      if (chunks != null && !chunks.isClosed) {
        chunks.add(
          ImageChunkEvent(
            cumulativeBytesLoaded: buf.length,
            expectedTotalBytes: total,
          ),
        );
      }
    }
    final bytes = buf.takeBytes();
    if (bytes.isEmpty) throw Exception('空响应');
    return (
      bytes: bytes,
      etag: resp.headers['etag'],
      immutable: _isImmutable(resp.headers),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is RemoteImageProvider &&
      other.url == url &&
      other.scale == scale &&
      other.version == version;

  @override
  int get hashCode => Object.hash(url, scale, version);

  @override
  String toString() => 'RemoteImageProvider("$url")';
}

/// 取一张远端图的原始字节，与 [RemoteImageProvider] 共用磁盘缓存。
/// 这条路径用于需要保留原始 PNG/JPEG 元数据的导入场景。
Future<Uint8List> fetchRemoteImageBytes(
  String url, {
  void Function(int received, int? total)? onProgress,
  Duration timeout = const Duration(seconds: 60),
}) async {
  final hit = await RemoteImageStore.read(url);
  if (hit != null) return hit;
  // 不要进度就和正在显示这张图的那一路共用下载
  if (onProgress == null) {
    return RemoteImageProvider._shared(url).timeout(timeout);
  }
  final chunks = StreamController<ImageChunkEvent>();
  final sub = chunks.stream.listen(
    (e) => onProgress(e.cumulativeBytesLoaded, e.expectedTotalBytes),
  );
  try {
    final (:bytes, :etag, :immutable) = await RemoteImageProvider._download(
      url,
      chunks,
    ).timeout(timeout);
    // 落盘是旁路:写失败只是下次还得重下,不该连累这一次
    unawaited(
      RemoteImageStore.write(url, bytes, etag: etag, immutable: immutable),
    );
    return bytes;
  } finally {
    unawaited(sub.cancel());
    unawaited(chunks.close());
  }
}

/// `Image.network` 的替代:磁盘缓存 + 按布局宽限制解码尺寸。
///
/// **解码尺寸为什么要限**:`imageCache` 存的是解码后位图,一张 1216×1824 就是
/// 8.9 MB,100 MiB 的默认上限只装得下 11 张 —— 网格一滚就雪崩式互相驱逐、
/// 反复重下。默认取布局约束宽 × dpr 作为解码宽(约束无界时不限,交给调用方给
/// [decodeWidth]),缩略图按格子大小解码,同样的内存能多装一个数量级。
class RemoteImage extends StatelessWidget {
  const RemoteImage(
    this.url, {
    super.key,
    this.fit,
    this.alignment = Alignment.center,
    this.width,
    this.height,
    this.decodeWidth,
    this.headers,
    this.filterQuality = FilterQuality.medium,
    this.gaplessPlayback = false,
    this.frameBuilder,
    this.loadingBuilder,
    this.errorBuilder,
  });

  final String url;
  final BoxFit? fit;

  /// 裁切时保留哪一侧(cover 裁瘦长竖图时偏上,人物的脸多在上半截)。
  final AlignmentGeometry alignment;
  final double? width;
  final double? height;

  /// 解码宽度上限(**逻辑像素**,内部乘 dpr);null = 取布局约束宽。
  final double? decodeWidth;

  /// 附加请求头(见 [RemoteImageProvider.headers])。
  final Map<String, String>? headers;

  final FilterQuality filterQuality;
  final bool gaplessPlayback;
  final ImageFrameBuilder? frameBuilder;
  final ImageLoadingBuilder? loadingBuilder;
  final ImageErrorWidgetBuilder? errorBuilder;

  Widget _image(int? cacheWidth) {
    final base = RemoteImageProvider(
      url,
      version: RemoteImageStore.versionOf(url),
      headers: headers,
    );
    return Image(
      image: cacheWidth == null
          ? base
          : ResizeImage(base, width: cacheWidth, policy: ResizeImagePolicy.fit),
      fit: fit,
      alignment: alignment,
      width: width,
      height: height,
      filterQuality: filterQuality,
      gaplessPlayback: gaplessPlayback,
      frameBuilder: frameBuilder,
      loadingBuilder: loadingBuilder,
      errorBuilder: errorBuilder,
    );
  }

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    int? px(double logical) {
      final n = (logical * dpr).round();
      return n >= 1 ? n : null;
    }

    // 跟着版本号重建:后台验证发现内容换了会把它 +1,这里换出新的缓存键,
    // 挂在屏幕上的那张图当场刷新 —— 否则只有杀进程或清缓存才看得到新图。
    // 全局一个计数器,任何一张更新都会让所有 RemoteImage 重建;但没变的 URL
    // 版本号照旧、键不变,不会引发重解码。
    return ValueListenableBuilder<int>(
      valueListenable: RemoteImageStore.revision,
      builder: (context, _, _) {
        final explicit = decodeWidth ?? width;
        if (explicit != null && explicit.isFinite) return _image(px(explicit));
        return LayoutBuilder(
          builder: (context, c) =>
              _image(c.hasBoundedWidth ? px(c.maxWidth) : null),
        );
      },
    );
  }
}
