import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/store/cache_sweep.dart' show kShareCacheDir;
import '../inspiration/codex/codex_favorites.dart';
import '../inspiration/tag_cloud_backup.dart';
import '../inspiration/tag_library.dart';
import '../inspiration/tag_models.dart';
import '../vibe_library/vibe_library.dart';

const kLocalBackupIdentifier = 'plana-app-backup';
const kLocalBackupVersion = 1;

const kMaxManifestBytes = 2 * 1024 * 1024;
const kMaxInspirationBytes = 64 * 1024 * 1024;
const kMaxPreviewBytes = 64 * 1024 * 1024;
const kMaxVibeBytes = 64 * 1024 * 1024;

/// 本地备份包(zip,一律不压缩:预览是 PNG / JPG,vibe 里也大多是 base64 的图):
/// ```
/// manifest.json         {identifier, version, createdAt, inspiration?: 条数, vibes?: 条数}
/// inspiration.json      {categories, custom, pools, codex_favorites},与云备份同形
/// previews/<sha256>     预览原图
/// vibes/<序号>.naiv4vibe 每条一个文件,带全部编码
/// ```
/// 条目里的预览写成和云端一样的引用(`/api/user-tag-previews/<sha>`):包里有的
/// 从包里取,没有的(打包时就只在云端)按云端预览去取。
final localBackupProvider = Provider<LocalBackup>(LocalBackup.new);

/// 带字节上限的内存输出流，流式解压超出阈值时立即中止。
class _BoundedOutputMemoryStream extends OutputMemoryStream {
  _BoundedOutputMemoryStream(this.maxBytes, {super.size});

  final int maxBytes;

  void _check(int add) {
    if (length + add > maxBytes) {
      throw const FormatException('备份条目超出允许大小上限');
    }
  }

  @override
  void writeByte(int value) {
    _check(1);
    super.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    _check(length ?? bytes.length);
    super.writeBytes(bytes, length: length);
  }

  @override
  void writeStream(InputStream stream) {
    _check(stream.length);
    super.writeStream(stream);
  }
}

/// 读取单个 zip 条目字节且不缓存在 ArchiveFile._content 中，同时限制最大解压字节数。
Uint8List _extractEntryUncached(ArchiveFile f, {required int maxBytes}) {
  if (f.size > maxBytes) {
    throw const FormatException('备份条目超出允许大小上限');
  }
  final initSize = f.size > 0
      ? (f.size < 256 * 1024 ? f.size : 256 * 1024)
      : null;
  final out = _BoundedOutputMemoryStream(maxBytes, size: initSize);
  f.writeContent(out, freeMemory: true);
  return out.getBytes();
}

Uint8List _verifyPreviewSha(String sha, Uint8List bytes) {
  final actual = sha256.convert(bytes).toString();
  if (actual != sha.toLowerCase()) {
    throw const FormatException('备份中的预览图校验失败');
  }
  return bytes;
}

/// 打开的备份包:目录和清单读进内存,条目内容按需流式读取且不驻留缓存。
class LocalBackupFile {
  LocalBackupFile._(
    this._input,
    this._zip,
    this._worker, {
    required this.manifest,
    required this.vibeFileCount,
  });

  final InputFileStream? _input;
  final Archive? _zip;
  final _ZipReaderWorker? _worker;
  final Map<String, dynamic> manifest;
  final int vibeFileCount;

  /// 文件头是 zip 才可能是备份包。
  static Future<bool> isZip(String path) async {
    try {
      final raf = await File(path).open();
      try {
        final head = await raf.read(4);
        return head.length == 4 &&
            head[0] == 0x50 &&
            head[1] == 0x4b &&
            head[2] == 0x03 &&
            head[3] == 0x04;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  static Map<String, dynamic> _parseManifest(Archive zip) {
    final m = zip.findFile('manifest.json');
    final j = m == null
        ? null
        : jsonDecode(
            utf8.decode(_extractEntryUncached(m, maxBytes: kMaxManifestBytes)),
          );
    if (j is! Map<String, dynamic> ||
        j['identifier'] != kLocalBackupIdentifier) {
      throw const FormatException('不是 Plana 的备份文件');
    }
    if (j['version'] != kLocalBackupVersion) {
      throw FormatException('不支持的备份版本:${j['version']}');
    }
    return j;
  }

  /// 不是本 App 的备份包抛 [FormatException],消息可直接给用户看。
  static LocalBackupFile open(String path) {
    final input = InputFileStream(path);
    try {
      final zip = ZipDecoder().decodeStream(input);
      final j = _parseManifest(zip);
      final vibeN = zip.files
          .where((f) => f.isFile && f.name.startsWith('vibes/'))
          .length;
      return LocalBackupFile._(
        input,
        zip,
        null,
        manifest: j,
        vibeFileCount: vibeN,
      );
    } on FormatException {
      input.closeSync();
      rethrow;
    } catch (_) {
      input.closeSync();
      throw const FormatException('备份文件损坏或不完整');
    }
  }

  /// 在后台 isolate 打开备份包,后续异步读取均在 worker 内执行,不阻塞 UI 线程。
  static Future<LocalBackupFile> openAsync(String path) async {
    final worker = await _ZipReaderWorker.open(path);
    return LocalBackupFile._(
      null,
      null,
      worker,
      manifest: worker.manifest,
      vibeFileCount: worker.vibeFileCount,
    );
  }

  int get inspirationCount => (manifest['inspiration'] as num?)?.toInt() ?? 0;
  int get vibeCount => (manifest['vibes'] as num?)?.toInt() ?? 0;

  Map<String, dynamic>? inspiration() {
    final f = _zip?.findFile('inspiration.json');
    if (f == null) return null;
    final j = jsonDecode(
      utf8.decode(_extractEntryUncached(f, maxBytes: kMaxInspirationBytes)),
    );
    return j is Map<String, dynamic> ? j : null;
  }

  Future<Map<String, dynamic>?> readInspiration() async {
    final w = _worker;
    if (w != null) return w.readInspiration();
    return inspiration();
  }

  Uint8List? preview(String sha) {
    final f = _zip?.findFile('previews/$sha');
    if (f == null) return null;
    return _verifyPreviewSha(
      sha,
      _extractEntryUncached(f, maxBytes: kMaxPreviewBytes),
    );
  }

  Future<Uint8List?> readPreview(String sha) async {
    final w = _worker;
    if (w != null) return w.readPreview(sha);
    return preview(sha);
  }

  List<ArchiveFile> vibeFiles() => [
    for (final f in _zip?.files ?? const <ArchiveFile>[])
      if (f.isFile && f.name.startsWith('vibes/')) f,
  ];

  Future<Uint8List?> readVibeAt(int index) async {
    final w = _worker;
    if (w != null) return w.readVibeAt(index);
    final files = vibeFiles();
    if (index < 0 || index >= files.length) return null;
    return _extractEntryUncached(files[index], maxBytes: kMaxVibeBytes);
  }

  Future<void> close() async {
    await _worker?.close();
    await _input?.close();
  }
}

/// 后台 isolate 中的 ZIP 读取器:仅保留目录句柄,按需读取单个条目并释放内存。
class _ZipReaderWorker {
  _ZipReaderWorker._(
    this._recv,
    this._isolate,
    this._send,
    this.manifest,
    this.vibeFileCount,
  );

  final ReceivePort _recv;
  final Isolate _isolate;
  final SendPort _send;
  final Map<String, dynamic> manifest;
  final int vibeFileCount;
  final _pending = <int, Completer<Object?>>{};
  int _nextId = 1;
  bool _closed = false;

  static Future<_ZipReaderWorker> open(String path) async {
    final recv = ReceivePort();
    final ready = Completer<(SendPort, Map<String, dynamic>, int)>();
    _ZipReaderWorker? worker;
    recv.listen((msg) {
      if (msg is (SendPort, Map<String, dynamic>, int)) {
        if (!ready.isCompleted) ready.complete(msg);
        return;
      }
      if (msg case ('err', final String message)) {
        if (!ready.isCompleted) {
          ready.completeError(FormatException(message));
        }
        return;
      }
      if (msg == null) {
        if (!ready.isCompleted) {
          ready.completeError(const FormatException('备份文件损坏或不完整'));
        }
        worker?._failAll(closed: worker._closed);
        return;
      }
      if (msg case (final int id, 'err', final String message)) {
        final c = worker?._pending.remove(id);
        if (c != null && !c.isCompleted) {
          c.completeError(FormatException(message));
        }
        return;
      }
      if (msg is (int, Object?)) {
        final (id, payload) = msg;
        final c = worker?._pending.remove(id);
        if (c != null && !c.isCompleted) {
          c.complete(
            payload is TransferableTypedData
                ? payload.materialize().asUint8List()
                : payload,
          );
        }
      }
    });
    final iso = await Isolate.spawn(
      _zipReaderMain,
      (recv.sendPort, path),
      onExit: recv.sendPort,
    );
    try {
      final (send, manifest, vibeN) = await ready.future;
      worker = _ZipReaderWorker._(recv, iso, send, manifest, vibeN);
      return worker;
    } catch (_) {
      recv.close();
      iso.kill(priority: Isolate.immediate);
      rethrow;
    }
  }

  Future<Object?> _call(String op, [Object? arg]) {
    if (_closed) return Future.value(null);
    final id = _nextId++;
    final c = Completer<Object?>();
    _pending[id] = c;
    _send.send((id, op, arg));
    return c.future;
  }

  Future<Map<String, dynamic>?> readInspiration() async {
    final res = await _call('insp');
    return res is Map<String, dynamic> ? res : null;
  }

  Future<Uint8List?> readPreview(String sha) async {
    final res = await _call('preview', sha);
    return res is Uint8List ? res : null;
  }

  Future<Uint8List?> readVibeAt(int index) async {
    final res = await _call('vibe', index);
    return res is Uint8List ? res : null;
  }

  void _failAll({required bool closed}) {
    for (final c in _pending.values) {
      if (c.isCompleted) continue;
      if (closed) {
        c.complete(null);
      } else {
        c.completeError(const FormatException('备份读取意外中断'));
      }
    }
    _pending.clear();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _send.send(null);
    _recv.close();
    _failAll(closed: true);
    _isolate.kill(priority: Isolate.immediate);
  }
}

void _zipReaderMain((SendPort, String) init) {
  final (mainPort, path) = init;
  final input = InputFileStream(path);
  final Archive zip;
  final Map<String, dynamic> manifest;
  try {
    zip = ZipDecoder().decodeStream(input);
    manifest = LocalBackupFile._parseManifest(zip);
  } on FormatException catch (e) {
    input.closeSync();
    mainPort.send(('err', e.message));
    return;
  } catch (_) {
    input.closeSync();
    mainPort.send(('err', '备份文件损坏或不完整'));
    return;
  }
  final vibes = [
    for (final f in zip.files)
      if (f.isFile && f.name.startsWith('vibes/')) f,
  ];
  final inbox = ReceivePort();
  inbox.listen((msg) {
    if (msg == null) {
      inbox.close();
      input.closeSync();
      return;
    }
    if (msg is (int, String, Object?)) {
      final (id, op, arg) = msg;
      try {
        switch (op) {
          case 'insp':
            final f = zip.findFile('inspiration.json');
            if (f == null) {
              mainPort.send((id, null));
            } else {
              final j = jsonDecode(
                utf8.decode(
                  _extractEntryUncached(f, maxBytes: kMaxInspirationBytes),
                ),
              );
              mainPort.send((id, j is Map<String, dynamic> ? j : null));
            }
          case 'preview':
            final sha = arg as String;
            final f = zip.findFile('previews/$sha');
            if (f == null) {
              mainPort.send((id, null));
            } else {
              final bytes = _verifyPreviewSha(
                sha,
                _extractEntryUncached(f, maxBytes: kMaxPreviewBytes),
              );
              mainPort.send((id, TransferableTypedData.fromList([bytes])));
            }
          case 'vibe':
            final idx = arg as int;
            if (idx < 0 || idx >= vibes.length) {
              mainPort.send((id, null));
            } else {
              final bytes = _extractEntryUncached(
                vibes[idx],
                maxBytes: kMaxVibeBytes,
              );
              mainPort.send((id, TransferableTypedData.fromList([bytes])));
            }
        }
      } on FormatException catch (e) {
        mainPort.send((id, 'err', e.message));
      } catch (e) {
        mainPort.send((id, 'err', '$e'));
      }
    }
  });
  mainPort.send((inbox.sendPort, manifest, vibes.length));
}

class LocalBackup {
  LocalBackup(this.ref);

  final Ref ref;

  /// 打包,返回缓存目录里的 zip(交给系统保存对话框后即可丢弃)。
  ///
  /// 这里只收集要读哪些文件,读、编码、写 zip 都在后台 isolate 里做。
  Future<File> export({
    required bool inspiration,
    required bool vibes,
    void Function(String label, int done, int total)? onProgress,
  }) async {
    final dir = Directory(
      '${(await getTemporaryDirectory()).path}/$kShareCacheDir',
    );
    await dir.create(recursive: true);
    final out = File('${dir.path}/plana_backup.zip');
    final manifest = <String, dynamic>{
      'identifier': kLocalBackupIdentifier,
      'version': kLocalBackupVersion,
      'createdAt': DateTime.now().toIso8601String(),
    };
    final tags = inspiration ? await _inspirationSource(onProgress) : null;
    if (tags != null) manifest['inspiration'] = tags.count;
    final vibeSources = <VibeRawSource>[];
    if (vibes) {
      final list = await ref.read(vibeLibraryProvider.future);
      final lib = ref.read(vibeLibraryProvider.notifier);
      for (final e in list) {
        vibeSources.add(await lib.rawSourceOf(e));
      }
      manifest['vibes'] = list.length;
    }
    final port = ReceivePort();
    port.listen((m) {
      if (m case (final String label, final int done, final int total)) {
        onProgress?.call(label, done, total);
      }
    });
    try {
      await _writeZipInIsolate((
        out: out.path,
        progress: port.sendPort,
        manifest: manifest,
        inspiration: tags?.json,
        previews: tags?.previews ?? const [],
        vibes: vibeSources,
      ));
      return out;
    } catch (_) {
      try {
        await out.delete();
      } catch (_) {}
      rethrow;
    } finally {
      port.close();
    }
  }

  /// 灵感库要进包的内容:预览按内容哈希去重(哈希在后台 isolate 里算,有缓存),
  /// 条目里的预览写成引用。
  Future<
    ({
      int count,
      Map<String, dynamic> json,
      List<({String sha, String path})> previews,
    })
  >
  _inspirationSource(void Function(String, int, int)? onProgress) async {
    final state = await ref.read(tagLibraryProvider.future);
    await ref.read(codexFavoritesProvider.future);
    final lib = ref.read(tagLibraryProvider.notifier);
    final files = lib.localPreviewFiles().toList();
    final hashes = await PreviewHashes.open();
    await hashes.prime(
      files,
      onProgress: (d, t) => onProgress?.call('整理预览', d, t),
    );
    final refs = <String, String>{};
    final previews = <({String sha, String path})>[];
    final seen = <String>{};
    for (var i = 0; i < files.length; i++) {
      onProgress?.call('整理预览', i + 1, files.length);
      final String? sha;
      try {
        sha = await hashes.shaOf(files[i]);
      } catch (_) {
        continue; // 读不出的那张当没有
      }
      if (sha == null) continue;
      refs[files[i]] = previewRef(sha);
      if (seen.add(sha)) previews.add((sha: sha, path: files[i]));
    }
    await hashes.save();
    return (
      count: state.entries.length,
      json: {
        'categories': lib.encodeBackup(refs: refs),
        'custom': lib.encodeCustom(refs: refs),
        'pools': lib.encodePools(),
        'codex_favorites': ref
            .read(codexFavoritesProvider.notifier)
            .encodeBackup(),
      },
      previews: previews,
    );
  }

  static ArchiveFile _stored(ArchiveFile f) =>
      f..compression = CompressionType.none;

  static void _addBytes(ZipFileEncoder zip, String name, List<int> bytes) =>
      zip.addArchiveFile(_stored(ArchiveFile.bytes(name, bytes)));

  /// 灵感库并入本机:条目按 id 合并,预览先从包里取;标签池、法典收藏合并。
  /// → (每类新增 / 覆盖, 法典收藏新增)
  Future<
    ({Map<TagCategory, ({int added, int updated})> stat, int favoritesAdded})
  >
  importInspiration(
    LocalBackupFile file, {
    Map<String, dynamic>? preloaded,
    void Function(String label, int done, int total)? onProgress,
  }) async {
    final j = preloaded ?? await file.readInspiration();
    if (j == null) throw const FormatException('备份里没有灵感库');
    return mergeInspiration(
      j,
      source: file.readPreview,
      label: '导入预览',
      onProgress: onProgress,
    );
  }

  /// 把 `inspiration.json` 那份内容并入本机,预览先从 [source] 取。
  Future<
    ({Map<TagCategory, ({int added, int updated})> stat, int favoritesAdded})
  >
  mergeInspiration(
    Map<String, dynamic> j, {
    FutureOr<Uint8List?> Function(String sha)? source,
    bool strictSource = false,
    void Function()? beforeCommit,
    required String label,
    void Function(String label, int done, int total)? onProgress,
  }) async {
    final categories = j['categories'] is Map<String, dynamic>
        ? j['categories'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final custom = j['custom'] is Map<String, dynamic>
        ? j['custom'] as Map<String, dynamic>
        : null;
    await ref.read(codexFavoritesProvider.future);
    final total = TagLibrary.previewRefCount(categories, custom: custom);
    var done = 0;
    final stat = await ref
        .read(tagCloudBackupProvider)
        .withResolver(
          (resolve) => ref
              .read(tagLibraryProvider.notifier)
              .mergeBackup(
                categories,
                custom: custom,
                pools: j['pools'] is Map<String, dynamic>
                    ? j['pools'] as Map<String, dynamic>
                    : null,
                resolvePreview: resolve,
                beforeCommit: beforeCommit,
              ),
          source: source,
          strictSource: strictSource,
          onEach: () => onProgress?.call(label, ++done, total),
        );
    final favs = j['codex_favorites'];
    final added = favs is List
        ? await ref.read(codexFavoritesProvider.notifier).mergeBackup(favs)
        : 0;
    return (stat: stat, favoritesAdded: added);
  }

  /// Vibe 并入本机(同 id 覆盖)。→ (导入条数, 失败条数)
  Future<({int imported, int failed})> importVibes(
    LocalBackupFile file, {
    void Function(String label, int done, int total)? onProgress,
  }) {
    return importVibeBlobs(
      file.vibeFileCount,
      file.readVibeAt,
      label: '导入 Vibe',
      onProgress: onProgress,
    );
  }

  /// Vibe 并入本机(同 id 覆盖),[read] 取第 i 条的 .naiv4vibe 内容(null = 没有)。
  /// 分批落库，累计读取与解析失败数，暂缓容量上限裁剪。
  Future<({int imported, int failed})> importVibeBlobs(
    int count,
    Future<Uint8List?> Function(int i) read, {
    required String label,
    void Function(int start, int end)? beforeWrite,
    void Function(String label, int done, int total)? onProgress,
  }) async {
    final lib = ref.read(vibeLibraryProvider.notifier);
    var imported = 0;
    var failed = 0;
    for (var i = 0; i < count; i += 20) {
      final files = <Uint8List>[];
      for (var k = i; k < count && k < i + 20; k++) {
        Uint8List? bytes;
        try {
          bytes = await read(k);
        } catch (_) {
          bytes = null;
        }
        onProgress?.call(label, k + 1, count);
        if (bytes != null) {
          files.add(bytes);
        } else {
          failed++;
        }
      }
      if (files.isEmpty) continue;
      final end = (i + 20).clamp(0, count);
      final got = (await lib.importVibeFiles(
        files,
        applyCap: false,
        beforeWrite: beforeWrite == null ? null : () => beforeWrite(i, end),
      )).length;
      imported += got;
      failed += files.length - got;
    }
    return (imported: imported, failed: failed);
  }
}

typedef _ZipJob = ({
  String out,
  SendPort progress,
  Map<String, dynamic> manifest,
  Map<String, dynamic>? inspiration,
  List<({String sha, String path})> previews,
  List<VibeRawSource> vibes,
});

Future<void> _writeZipInIsolate(_ZipJob job) =>
    Isolate.run(() => _writeZip(job));

/// 后台 isolate:按 [job] 写出备份包。进度最多约 10 次每秒报给主线程。
Future<void> _writeZip(_ZipJob job) async {
  final clock = Stopwatch()..start();
  var reportedAt = -1000;
  void report(String label, int done, int total) {
    final ms = clock.elapsedMilliseconds;
    if (done < total && ms - reportedAt < 100) return;
    reportedAt = ms;
    job.progress.send((label, done, total));
  }

  final zip = ZipFileEncoder()..create(job.out);
  try {
    final previews = job.previews;
    for (var i = 0; i < previews.length; i++) {
      report('打包预览', i + 1, previews.length);
      final input = InputFileStream(previews[i].path);
      try {
        zip.addArchiveFile(
          LocalBackup._stored(
            ArchiveFile.stream('previews/${previews[i].sha}', input),
          ),
        );
      } finally {
        await input.close();
      }
    }
    if (job.inspiration case final j?) {
      LocalBackup._addBytes(
        zip,
        'inspiration.json',
        utf8.encode(jsonEncode(j)),
      );
    }
    final vibes = job.vibes;
    for (var i = 0; i < vibes.length; i++) {
      report('打包 Vibe', i + 1, vibes.length);
      LocalBackup._addBytes(
        zip,
        'vibes/$i.naiv4vibe',
        utf8.encode(jsonEncode(readRawMergedSync(vibes[i]))),
      );
    }
    LocalBackup._addBytes(
      zip,
      'manifest.json',
      utf8.encode(jsonEncode(job.manifest)),
    );
    await zip.close();
  } catch (_) {
    try {
      await zip.close();
    } catch (_) {}
    rethrow;
  }
}
