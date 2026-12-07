import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/util/log.dart';
import 'suggestions.dart';
import 'tag_index.dart';

/// 离线 Danbooru 标签库(源数据 `assets/danbooru.tsv`,**含中文翻译**,已按热度降序;
/// 进包的是构建期编好的索引,见 [TagIndex])。
/// 英文补全以它为准——**完全离线**,不碰网络,天然绕开 Cloudflare。
/// 行格式(tab 分隔):`tag<TAB>post_count<TAB>中文<TAB>alias1,alias2<TAB>category`;
/// tag 用下划线,app 内展示/插入转空格。
class LocalTagDb {
  Future<TagIndex?>? _index;
  Future<_TagSearchWorker>? _worker;

  /// 读进索引。Android 端这个 asset 不压缩存(见 android/app/build.gradle.kts),
  /// 引擎直接 mmap,拿到的 ByteData 就是那段映射 —— 不拷贝、不解析,几毫秒。
  ///
  /// 读不出来(不该发生)时各查询一律按查不到处理。
  Future<TagIndex?> get _ready => _index ??= () async {
    try {
      return TagIndex(await rootBundle.load(kTagIndexAsset));
    } catch (e) {
      logd('离线词库索引读取失败:$e');
      return null;
    }
  }();

  /// 索引本身;读不出来是 null。
  Future<TagIndex?> get index => _ready;

  /// 读进索引并装给注音层 / 词条栏的同步反查([translationOf] / [countOf])。
  /// 开机在 runApp 之前调,从第一帧起就查得到。
  Future<void> install() async {
    offlineTagMeta = await _ready;
  }

  /// 英文补全,口径同后端补全。取前 [limit] 条。见 [TagIndex.search]。
  Future<List<TagHit>> search(String query, {int limit = 15}) async {
    if (query.trim().length < 2) return const [];
    return _runWorker(0, query, limit);
  }

  /// 拼写纠错,口径同 Danbooru。见 [TagIndex.correct]。
  Future<List<TagHit>> correct(String query, {int limit = 15}) async {
    if (query.trim().length < 3) return const [];
    return _runWorker(1, query, limit);
  }

  Future<_TagSearchWorker> _ensureWorker(TagIndex idx) {
    final existing = _worker;
    if (existing != null) return existing;
    Future<_TagSearchWorker>? created;
    created = _TagSearchWorker.start(
      idx.rawBytes,
      onClosed: () {
        if (created != null && identical(_worker, created)) _worker = null;
      },
    );
    _worker = created;
    unawaited(
      created.catchError((Object _) {
        if (identical(_worker, created)) _worker = null;
        return Future<_TagSearchWorker>.error(const _WorkerClosed());
      }).then((_) {}, onError: (_) {}),
    );
    return created;
  }

  Future<List<TagHit>> _runWorker(int op, String query, int limit) async {
    final idx = await _ready;
    if (idx == null) return const [];
    try {
      final w = await _ensureWorker(idx);
      return await w.query(op, query, limit);
    } on _WorkerClosed {
      try {
        final w = await _ensureWorker(idx);
        return await w.query(op, query, limit);
      } catch (_) {
        return _syncFallback(idx, op, query, limit);
      }
    } catch (_) {
      return _syncFallback(idx, op, query, limit);
    }
  }

  List<TagHit> _syncFallback(TagIndex idx, int op, String query, int limit) =>
      op == 0
      ? idx.search(query, limit: limit)
      : idx.correct(query, limit: limit);

  /// 释放后台检索 worker(用于容器销毁)。
  void dispose() {
    final pending = _worker;
    _worker = null;
    pending?.then((w) => w.close(), onError: (_) {});
  }

  /// 中文联想:按中文叫法查英文标签。见 [TagIndex.searchZh]。
  Future<({List<TagHit> lead, List<TagHit> rest})> searchZh(
    String query, {
    int limit = 15,
  }) async =>
      (await _ready)?.searchZh(query, limit: limit) ??
      (lead: const <TagHit>[], rest: const <TagHit>[]);

  /// 拼音 / 首字母联想。见 [TagIndex.searchPinyin]。
  Future<({List<TagHit> whole, List<TagHit> prefix})> searchPinyin(
    String query, {
    int limit = 15,
  }) async =>
      (await _ready)?.searchPinyin(query, limit: limit) ??
      (whole: const <TagHit>[], prefix: const <TagHit>[]);

  // ---- 角色反查(离线) ----

  /// 提示词分词集合 → 命中的角色标签,**按热度降序**(库本身即热度序)。
  ///
  /// 分词用 `tokenizeSet`,与索引的键同走 `cleanPromptToken`,下划线/括号/权重
  /// 记号两边同归一。词库读不出来时得空表,调用方按「没有角色」处理即可,不必区分。
  Future<List<CharacterTag>> charactersIn(Set<String> tokens) async {
    if (tokens.isEmpty) return const [];
    return (await _ready)?.charactersIn(tokens) ?? const [];
  }

  // ---- 帖子数反查(图库归类加权用) ----

  /// 分词后的词(`cleanPromptToken` 口径)→ 词库帖子数;词库没收、或冷门到
  /// 建库时被滤掉的回 0。
  Future<Map<String, int>> postCountsOf(Iterable<String> tokens) async {
    final idx = await _ready;
    return {for (final t in tokens) t: idx?.postCountOf(t) ?? 0};
  }

  /// 分词后的词里词库标成画师的那些。图库按画风归类时拿它数一张图用了几个画师。
  Future<Set<String>> artistsIn(Iterable<String> tokens) async =>
      (await _ready)?.artistsIn(tokens) ?? const {};
}

class _WorkerClosed implements Exception {
  const _WorkerClosed();
}

/// 常驻按需拉起的后台词库检索 worker:索引字节仅在启动时传一次,空闲自动退出。
class _TagSearchWorker {
  _TagSearchWorker._(this._recv, this._onClosed);

  final ReceivePort _recv;
  final void Function() _onClosed;
  late final SendPort _send;
  late final Isolate _isolate;
  final _pending = <int, Completer<List<TagHit>>>{};
  int _nextId = 1;
  bool _closed = false;

  static Future<_TagSearchWorker> start(
    Uint8List rawBytes, {
    required void Function() onClosed,
  }) async {
    final recv = ReceivePort();
    final worker = _TagSearchWorker._(recv, onClosed);
    final ready = Completer<SendPort>();
    recv.listen((msg) {
      if (msg is SendPort) {
        if (!ready.isCompleted) ready.complete(msg);
        return;
      }
      if (msg == null) {
        if (!ready.isCompleted) ready.completeError(const _WorkerClosed());
        worker._handleExit();
        return;
      }
      if (msg is (int, List<TagHit>)) {
        final (id, hits) = msg;
        worker._pending.remove(id)?.complete(hits);
      }
    });
    try {
      final ttd = TransferableTypedData.fromList([rawBytes]);
      worker._isolate = await Isolate.spawn(
        _tagWorkerEntry,
        (recv.sendPort, ttd),
        onExit: recv.sendPort,
      );
      worker._send = await ready.future;
      return worker;
    } catch (_) {
      worker._handleExit();
      rethrow;
    }
  }

  Future<List<TagHit>> query(int op, String query, int limit) {
    if (_closed) return Future.error(const _WorkerClosed());
    final id = _nextId++;
    final c = Completer<List<TagHit>>();
    _pending[id] = c;
    _send.send((id, op, query, limit));
    return c.future;
  }

  void close() {
    if (_closed) return;
    _send.send(null);
    _handleExit();
    _isolate.kill(priority: Isolate.immediate);
  }

  void _handleExit() {
    if (_closed) return;
    _closed = true;
    _recv.close();
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(const _WorkerClosed());
    }
    _pending.clear();
    _onClosed();
  }
}

void _tagWorkerEntry((SendPort, TransferableTypedData) init) {
  final (mainPort, ttd) = init;
  final idx = TagIndex(ttd.materialize().asByteData());
  final inbox = ReceivePort();
  Timer? idle;

  void armIdle() {
    idle?.cancel();
    idle = Timer(const Duration(seconds: 45), () {
      idle = null;
      inbox.close();
    });
  }

  armIdle();
  inbox.listen((msg) {
    if (msg == null) {
      idle?.cancel();
      inbox.close();
      return;
    }
    armIdle();
    if (msg is (int, int, String, int)) {
      final (id, op, query, limit) = msg;
      final hits = op == 0
          ? idx.search(query, limit: limit)
          : idx.correct(query, limit: limit);
      mainPort.send((id, hits));
    }
  });
  mainPort.send(inbox.sendPort);
}

/// 全局单例。main 里开机就 new 一个、装好再注进来;没注的地方(测试)第一次查询时懒加载。
final localTagDbProvider = Provider<LocalTagDb>((ref) {
  final db = LocalTagDb();
  ref.onDispose(db.dispose);
  return db;
});
