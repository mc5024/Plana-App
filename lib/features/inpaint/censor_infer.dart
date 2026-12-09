/// 自动打码的推理层:图片字节 → letterbox 张量 → ORT → [CensorBox]。
///
/// 只有这一个文件知道用的是 ONNX Runtime。几何/解码/NMS 全在
/// [censor_detect.dart],换推理框架时这里重写、那边不动。
///
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

import '../../core/util/log.dart';
import 'censor_detect.dart';
import 'inpaint_ops.dart' show IntRect;

/// 模型资源键与输入输出名(与导出时一致,改模型要跟着改)。
const String _kAsset = 'assets/models/censor_n.ort';
const String _kInput = 'images';
const String _kOutput = 'output0';

/// letterbox 留边填充色。YOLO 训练时用的就是 114 灰,填别的会让边缘出幻觉框。
const int _kPadGray = 114;

/// 懒加载的会话。模型 3.2MB,加载有开销,常驻直到 [disposeCensorSession]。
OrtSession? _session;
Future<OrtSession>? _loading;
int _loadingGen = -1;
int _sessionGen = 0;
int _sessionRefs = 0;
int _inFlight = 0;
final List<OrtSession> _deferredClose = <OrtSession>[];
Future<void> _runGate = Future<void>.value();

Future<void> _closeSessionQuietly(OrtSession s) async {
  try {
    await s.close();
  } catch (_) {}
}

Future<void> _drainDeferredClose() async {
  if (_inFlight > 0 || _deferredClose.isEmpty) return;
  final list = List<OrtSession>.of(_deferredClose);
  _deferredClose.clear();
  for (final s in list) {
    await _closeSessionQuietly(s);
  }
}

Future<OrtSession> _ensureSession() {
  final s = _session;
  if (s != null) return Future.value(s);
  final existing = _loading;
  if (existing != null && _loadingGen == _sessionGen) return existing;
  final gen = _sessionGen;
  late final Future<OrtSession> created;
  created = OnnxRuntime()
      .createSessionFromAsset(_kAsset)
      .then(
        (s) async {
          if (identical(_loading, created)) _loading = null;
          if (gen != _sessionGen) {
            await _closeSessionQuietly(s);
            throw StateError('censor session disposed');
          }
          _session = s;
          return s;
        },
        onError: (Object e) {
          if (identical(_loading, created)) _loading = null;
          throw e;
        },
      );
  _loading = created;
  _loadingGen = gen;
  return created;
}

/// 提前把模型读进内存(进打码档时调,免得点「自动」才开始等)。
Future<void> warmUpCensorSession() async {
  try {
    await _ensureSession();
  } catch (_) {
    // 预热失败不打扰用户,真点「自动」时再报
  }
}

/// 声明持有自动打码会话（与 [releaseCensorSession] 成对使用，防面板实例替换误杀新会话）。
void acquireCensorSession() {
  _sessionRefs++;
}

/// 释放一次会话引用；引用计数归零时销毁全局 ONNX 会话。
Future<void> releaseCensorSession() async {
  if (_sessionRefs > 0) _sessionRefs--;
  if (_sessionRefs == 0) {
    await disposeCensorSession();
  }
}

Future<void> disposeCensorSession() async {
  _sessionGen++;
  _loading = null;
  final s = _session;
  _session = null;
  if (s != null) {
    if (_inFlight > 0) {
      _deferredClose.add(s);
    } else {
      await _closeSessionQuietly(s);
    }
  }
}

/// 检测需要打码的区域。[rgba] 是 `ui.Image.toByteData(rawRgba)` 的裸字节。
///
/// 整图 RGBA 仅跨 isolate 传递一次,在单一后台 worker 内按需流水线生成整图与各分块张量,
/// 避免每块重复拷贝整张大图。
Future<List<CensorBox>> detectCensorBoxes(
  Uint8List rgba,
  int srcW,
  int srcH,
) async {
  if (srcW <= 0 || srcH <= 0 || rgba.length < srcW * srcH * 4) {
    return const [];
  }
  final prev = _runGate;
  final done = Completer<void>();
  _runGate = prev.catchError((_) {}).then((_) => done.future);
  await prev.catchError((_) {});
  try {
    final session = await _ensureSession();
    final gen = _sessionGen;
    _inFlight++;
    Future<Float32List>? pending;
    _PreprocWorker? worker;
    try {
      if (gen != _sessionGen) return const [];
      final sw = Stopwatch()..start();
      var msPre = 0, msRun = 0;
      var t0 = 0;

      final tiles = planTiles(srcW, srcH);
      final total = 1 + tiles.length;
      worker = await _PreprocWorker.start(rgba, srcW, srcH);
      if (gen != _sessionGen) return const [];

      final fullInput = await worker.preprocess(null);
      msPre += sw.elapsedMilliseconds;
      if (gen != _sessionGen) return const [];

      pending = tiles.isEmpty ? null : worker.preprocess(tiles[0]);

      final boxes = <CensorBox>[];
      t0 = sw.elapsedMilliseconds;
      boxes.addAll(
        decodeYolo(
          await _run(session, fullInput),
          lb: Letterbox.fit(srcW, srcH),
        ),
      );
      msRun += sw.elapsedMilliseconds - t0;

      for (var i = 0; i < tiles.length; i++) {
        if (gen != _sessionGen) return const [];
        t0 = sw.elapsedMilliseconds;
        final nextPending = pending!;
        pending = null;
        final ti = await nextPending;
        msPre += sw.elapsedMilliseconds - t0;
        if (gen != _sessionGen) return const [];
        pending = i + 1 < tiles.length ? worker.preprocess(tiles[i + 1]) : null;

        t0 = sw.elapsedMilliseconds;
        boxes.addAll(
          decodeYolo(await _run(session, ti), lb: Letterbox.tile(tiles[i])),
        );
        msRun += sw.elapsedMilliseconds - t0;
      }

      final out = nms(boxes);
      logd(
        '[censor] $total 遍 ${sw.elapsedMilliseconds}ms'
        ' (等预处理 $msPre / 推理 $msRun) → ${boxes.length} 框, NMS 后 ${out.length}',
      );
      return out;
    } finally {
      pending?.ignore();
      worker?.close();
      _inFlight--;
      await _drainDeferredClose();
    }
  } finally {
    if (!done.isCompleted) done.complete();
  }
}

/// 单次检测复用的预处理 worker:整图 RGBA 只传一次,按请求顺序回传 NCHW 张量。
class _PreprocWorker {
  _PreprocWorker._(this._recv, this._isolate, this._send);

  final ReceivePort _recv;
  final Isolate _isolate;
  final SendPort _send;
  final _pending = <int, Completer<Float32List>>{};
  int _nextId = 1;
  bool _closed = false;

  static Future<_PreprocWorker> start(
    Uint8List rgba,
    int srcW,
    int srcH,
  ) async {
    final recv = ReceivePort();
    final ready = Completer<SendPort>();
    _PreprocWorker? worker;
    recv.listen((msg) {
      if (msg is SendPort) {
        if (!ready.isCompleted) ready.complete(msg);
        return;
      }
      if (msg == null) {
        if (!ready.isCompleted) {
          ready.completeError(StateError('preproc worker exited'));
        }
        worker?._failAll();
        return;
      }
      if (msg is (int, TransferableTypedData)) {
        final (id, ttd) = msg;
        final c = worker?._pending.remove(id);
        if (c != null && !c.isCompleted) {
          c.complete(ttd.materialize().asFloat32List());
        }
      }
    });
    Isolate? iso;
    try {
      final ttd = TransferableTypedData.fromList([rgba]);
      iso = await Isolate.spawn(
        _preprocWorkerMain,
        (recv.sendPort, ttd, srcW, srcH),
        onExit: recv.sendPort,
      );
      final send = await ready.future;
      worker = _PreprocWorker._(recv, iso, send);
      return worker;
    } catch (_) {
      recv.close();
      iso?.kill(priority: Isolate.immediate);
      rethrow;
    }
  }

  Future<Float32List> preprocess(IntRect? tile) {
    if (_closed) return Future.error(StateError('preproc worker closed'));
    final id = _nextId++;
    final c = Completer<Float32List>();
    _pending[id] = c;
    _send.send((id, tile));
    return c.future;
  }

  void _failAll() {
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError('preproc worker closed'));
    }
    _pending.clear();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _send.send(null);
    _recv.close();
    _failAll();
    _isolate.kill(priority: Isolate.immediate);
  }
}

void _preprocWorkerMain((SendPort, TransferableTypedData, int, int) init) {
  final (mainPort, ttd, srcW, srcH) = init;
  final rgba = ttd.materialize().asUint8List();
  final inbox = ReceivePort();
  inbox.listen((msg) {
    if (msg == null) {
      inbox.close();
      return;
    }
    if (msg is (int, IntRect?)) {
      final (id, tile) = msg;
      final tensor = _preprocess(rgba, srcW, srcH, tile);
      mainPort.send((id, TransferableTypedData.fromList([tensor])));
    }
  });
  mainPort.send(inbox.sendPort);
}

/// 跑一遍推理,拿回展平的输出张量。
Future<Float32List> _run(OrtSession session, Float32List input) async {
  final tensor = await OrtValue.fromList(input, [
    1,
    3,
    kDetInputSize,
    kDetInputSize,
  ]);
  Map<String, OrtValue?>? out;
  try {
    out = await session.run({_kInput: tensor});
    final raw = out[_kOutput];
    if (raw == null) throw StateError('模型没有输出 $_kOutput');
    final flat = await raw.asFlattenedList();
    // 插件返回的就是 Float32List(Android 侧是 FloatArray,走 Flutter 的
    // typed-data 快路径)。逐元素抄一遍等于把 5.8 万个 double 装箱读一遍,
    // 白扔几十毫秒 —— 能直接用就直接用。
    if (flat is Float32List) return flat;
    return Float32List.fromList(
      flat.cast<num>().map((e) => e.toDouble()).toList(),
    );
  } finally {
    if (out != null) {
      for (final v in out.values) {
        if (v != null) {
          try {
            await v.dispose();
          } catch (_) {}
        }
      }
    }
    try {
      await tensor.dispose();
    } catch (_) {}
  }
}

/// 后台 isolate:从整图裸 RGBA 直接采样出 NCHW 张量。
///
/// 裁块、缩放、留边、归一化融成一个循环:对每个输出像素反算源坐标、双线性
/// 采样一次就写进三个通道平面,中间不落任何位图。
Float32List _preprocess(Uint8List rgba, int srcW, int srcH, IntRect? tile) {
  final tx = tile?.x ?? 0, ty = tile?.y ?? 0;
  final tw = tile?.w ?? srcW, th = tile?.h ?? srcH;
  final lb = Letterbox.fit(tw, th);

  const size = kDetInputSize;
  const n = size * size;
  final out = Float32List(3 * n);
  // 先整片铺灰,内容区随后覆盖 —— 比在循环里逐像素判边界快
  out.fillRange(0, 3 * n, _kPadGray / 255.0);

  // 内容区在输出图里的范围
  final ix0 = lb.padX.floor().clamp(0, size);
  final iy0 = lb.padY.floor().clamp(0, size);
  final ix1 = (lb.padX + tw * lb.scale).ceil().clamp(0, size);
  final iy1 = (lb.padY + th * lb.scale).ceil().clamp(0, size);

  final maxX = srcW - 1, maxY = srcH - 1;
  for (var oy = iy0; oy < iy1; oy++) {
    // 输出像素中心 → 块内坐标 → 整图坐标
    var sy = (oy + 0.5 - lb.padY) / lb.scale - 0.5 + ty;
    if (sy < 0) sy = 0;
    if (sy > maxY) sy = maxY.toDouble();
    final y0 = sy.floor();
    final y1 = y0 < maxY ? y0 + 1 : y0;
    final wy = sy - y0;
    final row0 = y0 * srcW, row1 = y1 * srcW;
    final dst = oy * size;
    for (var ox = ix0; ox < ix1; ox++) {
      var sx = (ox + 0.5 - lb.padX) / lb.scale - 0.5 + tx;
      if (sx < 0) sx = 0;
      if (sx > maxX) sx = maxX.toDouble();
      final x0 = sx.floor();
      final x1 = x0 < maxX ? x0 + 1 : x0;
      final wx = sx - x0;

      final i00 = (row0 + x0) * 4, i01 = (row0 + x1) * 4;
      final i10 = (row1 + x0) * 4, i11 = (row1 + x1) * 4;
      final w00 = (1 - wx) * (1 - wy), w01 = wx * (1 - wy);
      final w10 = (1 - wx) * wy, w11 = wx * wy;

      final o = dst + ox;
      for (var c = 0; c < 3; c++) {
        out[c * n + o] =
            (rgba[i00 + c] * w00 +
                rgba[i01 + c] * w01 +
                rgba[i10 + c] * w10 +
                rgba[i11 + c] * w11) /
            255.0;
      }
    }
  }
  return out;
}
