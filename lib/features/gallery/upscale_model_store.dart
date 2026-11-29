/// 本地超分模型的按需下载:第一次用到哪个模型才下哪个(用户 2026-11-29 选的,
/// 不随包,省下安装包里那 17MB)。
///
/// 模型托管在本仓库的预发布 Release `upscale-models-v1`(不是 App 安装包,也不会被
/// 「检查更新」认成新版:那边只认 `ios-v…` 的 tag 且跳过预发布)。每个文件是一个
/// `.mlpackage` 目录打的 zip,下载后先核 SHA-256 再解压 —— 哈希写死在这里,
/// 换模型就是发新 tag + 改这张表。
///
/// 落盘:支持目录 `upscale_models/<id>-<sha 前 8 位>/<id>.mlpackage/`。目录名带哈希,
/// 模型换代时新旧不会混;装好新的那一刻顺手删掉同 id 的旧目录。解压先进临时目录、
/// 校验通过再改名,半截文件永远不会被当成装好了。
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../../core/net/gen_abort.dart';
import '../../l10n/l10n.dart';

/// 支持目录下的模型目录名(存储管理按它统计、清理)。
const kUpscaleModelsDir = 'upscale_models';

/// 模型 Release 的下载前缀。
const kUpscaleModelsBaseUrl =
    'https://github.com/StingGrey/Plana-App-ios/releases/download/upscale-models-v1';

/// 一个可下载的模型包。
class UpscaleModelFile {
  const UpscaleModelFile({
    required this.id,
    required this.bytes,
    required this.sha256,
  });

  /// 也是 `.mlpackage` 的名字。
  final String id;

  /// zip 大小(面板上「需下载 x MB」用;以实际响应为准)。
  final int bytes;
  final String sha256;

  /// 落盘目录与编译缓存都按它区分版本。
  String get version => sha256.substring(0, 8);

  String get url => '$kUpscaleModelsBaseUrl/$id.mlpackage.zip';
}

/// 全部模型包。见 tool/coreml/convert_upscale.py。
const kUpscaleModelFiles = <String, UpscaleModelFile>{
  'waifu2x_cunet_2x': UpscaleModelFile(
    id: 'waifu2x_cunet_2x',
    bytes: 2386699,
    sha256: '2a39bc93e838f23d849289e285476ff61459d2162f99371541cce2a70b004d5f',
  ),
  'realcugan_2x': UpscaleModelFile(
    id: 'realcugan_2x',
    bytes: 2389251,
    sha256: 'ec14332198f96dee93b3e781ecb6a738664a5c302f879fdcc7001e6e6bc8c976',
  ),
  'realcugan_4x': UpscaleModelFile(
    id: 'realcugan_4x',
    bytes: 2620063,
    sha256: '581dae5b65994191889fdc7a1a2028253c9253db2cb171b72f2113b28aae4a98',
  ),
  'realesrgan_anime_4x': UpscaleModelFile(
    id: 'realesrgan_anime_4x',
    bytes: 8295434,
    sha256: '5c770088aefbe900730a25260d67eeb0bcbe8c93564003828878dc832481de7e',
  ),
};

/// 下载 / 校验失败。消息可直接给用户看。
class UpscaleModelDownloadException implements Exception {
  const UpscaleModelDownloadException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 下载进度:[received] / [total] 字节(total 不知道时取表里的大小)。
typedef UpscaleDownloadProgress = void Function(int received, int total);

class UpscaleModelStore {
  UpscaleModelStore({
    Future<Directory> Function()? root,
    http.Client Function()? client,
    this.idle = const Duration(seconds: 30),
  }) : _rootFn = root ?? _defaultRoot,
       _clientFn = client ?? http.Client.new;

  final Future<Directory> Function() _rootFn;
  final http.Client Function() _clientFn;

  /// 这么久没收到新字节就断开(弱网下整体可能慢,但不该一直不动)。
  final Duration idle;

  final _inflight = <String, Future<String>>{};

  static Future<Directory> _defaultRoot() async {
    final sup = await getApplicationSupportDirectory();
    return Directory('${sup.path}/$kUpscaleModelsDir');
  }

  Future<Directory> _root() async {
    final d = await _rootFn();
    await d.create(recursive: true);
    return d;
  }

  String _pkgPath(Directory root, UpscaleModelFile f) =>
      '${root.path}/${f.id}-${f.version}/${f.id}.mlpackage';

  /// 装好了就返回 `.mlpackage` 目录的路径,没装返回 null。
  Future<String?> installedPath(UpscaleModelFile f) async {
    final root = await _root();
    final p = _pkgPath(root, f);
    return File('$p/Manifest.json').existsSync() ? p : null;
  }

  /// 已装好的模型 id。
  Future<Set<String>> installed() async {
    final out = <String>{};
    for (final f in kUpscaleModelFiles.values) {
      if (await installedPath(f) != null) out.add(f.id);
    }
    return out;
  }

  /// 确保模型在本机,返回 `.mlpackage` 路径。同一个模型同时只下一份:两条任务
  /// 一起要它时,后来的那条等同一个下载。
  ///
  /// [abort] 只断开**自己这一路**的等待;已经共享出去的下载照常下完(别的任务
  /// 可能还在等),只是这一条不再关心结果。
  Future<String> ensure(
    UpscaleModelFile f, {
    UpscaleDownloadProgress? onProgress,
    GenAbort? abort,
  }) async {
    final have = await installedPath(f);
    if (have != null) return have;
    final listeners = _listeners.putIfAbsent(f.id, () => {});
    final token = Object();
    if (onProgress != null) listeners[token] = onProgress;
    final job = _inflight[f.id] ??= _download(f).whenComplete(() {
      _inflight.remove(f.id);
      _listeners.remove(f.id);
    });
    try {
      if (abort == null) return await job;
      final cancelled = Completer<String>();
      abort.whenAbort(() {
        if (!cancelled.isCompleted) {
          cancelled.completeError(const UpscaleModelDownloadCancelled());
        }
      });
      return await Future.any([job, cancelled.future]);
    } finally {
      listeners.remove(token);
    }
  }

  final _listeners = <String, Map<Object, UpscaleDownloadProgress>>{};

  void _emit(String id, int got, int total) {
    final ls = _listeners[id];
    if (ls == null) return;
    for (final l in List.of(ls.values)) {
      l(got, total);
    }
  }

  Future<String> _download(UpscaleModelFile f) async {
    final root = await _root();
    final client = _clientFn();
    final stop = Completer<void>();
    var idleTimer = Timer(idle, () {
      if (!stop.isCompleted) stop.complete();
    });
    final Uint8List zip;
    try {
      final resp = await client.send(
        http.AbortableRequest('GET', Uri.parse(f.url), abortTrigger: stop.future),
      );
      if (resp.statusCode != 200) {
        throw UpscaleModelDownloadException(
          l10nNow.upscaleModelHttpError(resp.statusCode),
        );
      }
      final total = resp.contentLength ?? f.bytes;
      final out = BytesBuilder(copy: false);
      _emit(f.id, 0, total);
      await for (final chunk in resp.stream) {
        out.add(chunk);
        idleTimer.cancel();
        idleTimer = Timer(idle, () {
          if (!stop.isCompleted) stop.complete();
        });
        _emit(f.id, out.length, total);
      }
      zip = out.takeBytes();
    } on UpscaleModelDownloadException {
      rethrow;
    } catch (e) {
      throw UpscaleModelDownloadException(
        stop.isCompleted
            ? l10nNow.upscaleModelStalled
            : l10nNow.upscaleModelNetworkError('$e'),
      );
    } finally {
      idleTimer.cancel();
      if (!stop.isCompleted) stop.complete();
      client.close();
    }

    if (sha256.convert(zip).toString() != f.sha256) {
      throw UpscaleModelDownloadException(l10nNow.upscaleModelCorrupt);
    }

    // 解压进临时目录,确认 Manifest 在了再改名到位
    final tmp = Directory(
      '${root.path}/.tmp-${f.id}-${Random().nextInt(1 << 32).toRadixString(16)}',
    );
    try {
      try {
        await compute(_extract, (zip, tmp.path));
      } catch (_) {
        // 哈希对得上却解不开 / 条目不合法:当损坏处理,不把底层异常甩给用户
        throw UpscaleModelDownloadException(l10nNow.upscaleModelCorrupt);
      }
      if (!File('${tmp.path}/${f.id}.mlpackage/Manifest.json').existsSync()) {
        throw UpscaleModelDownloadException(l10nNow.upscaleModelCorrupt);
      }
      final dest = Directory('${root.path}/${f.id}-${f.version}');
      if (dest.existsSync()) await dest.delete(recursive: true);
      await tmp.rename(dest.path);
    } finally {
      if (tmp.existsSync()) {
        try {
          await tmp.delete(recursive: true);
        } catch (_) {}
      }
    }
    // 同一模型的旧版本(哈希不同的目录)一并清掉
    await for (final e in root.list(followLinks: false)) {
      final name = e.path.substring(e.path.lastIndexOf('/') + 1);
      if (e is Directory &&
          name.startsWith('${f.id}-') &&
          name != '${f.id}-${f.version}') {
        try {
          await e.delete(recursive: true);
        } catch (_) {}
      }
    }
    return _pkgPath(root, f);
  }

  /// 删掉全部已下载的模型(存储管理里点的)。正在下的那份不受影响。
  Future<void> clear() async {
    final d = await _rootFn();
    if (d.existsSync()) await d.delete(recursive: true);
  }
}

/// 等下载的这一路被取消了。
class UpscaleModelDownloadCancelled implements Exception {
  const UpscaleModelDownloadCancelled();
}

/// 后台 isolate:zip 解到 [dir]。只认相对路径,带 `..` 或绝对路径的条目一律拒绝。
void _extract((Uint8List, String) arg) {
  final (bytes, dir) = arg;
  final archive = ZipDecoder().decodeBytes(bytes);
  for (final e in archive) {
    final name = e.name;
    if (name.startsWith('/') || name.split('/').contains('..')) {
      throw const FormatException('bad entry');
    }
    final path = '$dir/$name';
    if (e.isFile) {
      final f = File(path);
      f.parent.createSync(recursive: true);
      f.writeAsBytesSync(e.content);
    } else {
      Directory(path).createSync(recursive: true);
    }
  }
}

final upscaleModelStoreProvider = Provider<UpscaleModelStore>(
  (ref) => UpscaleModelStore(),
);

/// 已下载的模型 id。下载完由调用方 invalidate。
final upscaleModelsInstalledProvider = FutureProvider<Set<String>>(
  (ref) => ref.read(upscaleModelStoreProvider).installed(),
);
