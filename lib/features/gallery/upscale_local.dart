/// 本地超分:waifu2x / Real-CUGAN / Real-ESRGAN 在设备上跑(iOS Core ML,神经网络引擎)。
///
/// 免费、不占 NAI 的并发槽。模型不随包,第一次用到时下载(见 upscale_model_store.dart,
/// 由 tool/coreml/convert_upscale.py 转出);切块、推理、拼图、编码全在原生侧
/// (tool/ios/SceneDelegate.swift 的 UpscaleModelBridge),这里只负责选模型和传话。
library;

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../core/net/gen_abort.dart';
import '../../l10n/l10n.dart';
import 'upscale_model_store.dart';

/// 三家模型。每家都给 2× / 4× 两档 —— 模型本身倍率不够的连跑两遍,
/// 跑过头的高质量缩回去,哪档怎么来的见 [modelFor] 与 [note]。
enum LocalUpscaleModel {
  /// waifu2x CUNet(art,noise0):最忠实原图,几乎不添东西。原生只有 2×,4× 连跑两遍。
  waifu2x,

  /// Real-CUGAN v3 conservative:线条自然,二次元综合最均衡。2× / 4× 各一个模型。
  realcugan,

  /// Real-ESRGAN x4plus anime 6B:最锐、去噪去压缩块最狠,细纹理会被抹平。
  /// 原生只有 4×,2× 是 4× 再缩一半(同官方 outscale)。
  realesrgan;

  String get label => switch (this) {
    waifu2x => 'waifu2x',
    realcugan => 'Real-CUGAN',
    realesrgan => 'Real-ESRGAN',
  };

  /// 一句话说清这家的脾气 —— 选之前最想知道的就是这个。
  String get blurb => switch (this) {
    waifu2x => l10nNow.localUpscaleWaifu2xBlurb,
    realcugan => l10nNow.localUpscaleCuganBlurb,
    realesrgan => l10nNow.localUpscaleEsrganBlurb,
  };

  /// 该倍率实际用哪个模型包(见 [kUpscaleModelFiles])。
  UpscaleModelFile fileFor(int scale) => kUpscaleModelFiles[switch (this) {
    waifu2x => 'waifu2x_cunet_2x',
    realcugan => scale >= 4 ? 'realcugan_4x' : 'realcugan_2x',
    realesrgan => 'realesrgan_anime_4x',
  }]!;

  /// 这档不是模型一遍直出时的说明;直出返回 null。
  String? note(int scale) => switch ((this, scale)) {
    (waifu2x, 4) => l10nNow.localUpscaleTwoPasses,
    (realesrgan, 2) => l10nNow.localUpscaleDownFrom4x,
    _ => null,
  };
}

/// 可选倍率。
const kLocalUpscaleScales = [2, 4];

/// 结果总像素上限。4× 的结果缓冲按 RGBA8 算,32MP 就是 128MB,再加 PNG 编码那一份,
/// 4GB 内存的手机上已经不宽裕;1024×1536 的 4×(25MP)在线内。
const kLocalUpscaleMaxPixels = 32 * 1000 * 1000;

/// 单边上限(CGImage / Flutter 解码都吃得下,也挡住极端长图)。
const kLocalUpscaleMaxSide = 16384;

({int w, int h}) localUpscaleTargetSize(int w, int h, int scale) =>
    (w: w * scale, h: h * scale);

/// 这一档结果会不会太大。
bool localUpscaleFits(int w, int h, int scale) {
  final t = localUpscaleTargetSize(w, h, scale);
  return t.w > 0 &&
      t.h > 0 &&
      t.w <= kLocalUpscaleMaxSide &&
      t.h <= kLocalUpscaleMaxSide &&
      t.w * t.h <= kLocalUpscaleMaxPixels;
}

/// 本机能不能跑。只有 iOS 带了 Core ML 原生桥;测试里可以改。
@visibleForTesting
bool? debugLocalUpscaleSupported;

bool get localUpscaleSupported =>
    debugLocalUpscaleSupported ?? (!kIsWeb && Platform.isIOS);

/// 进度回调:[done]/[total] 是块数(多遍放大时是各遍加起来);[preview] 偶尔带一张
/// 缩小的预览 JPEG —— 跑完的块清晰、没跑到的是插值垫底,画布上就是一块块「显影」。
typedef LocalUpscaleProgress =
    void Function(int done, int total, Uint8List? preview);

const _channel = MethodChannel('plana/upscale');
final _listeners = <String, LocalUpscaleProgress>{};
var _handlerInstalled = false;
var _seq = 0;

void _ensureHandler() {
  if (_handlerInstalled) return;
  _handlerInstalled = true;
  _channel.setMethodCallHandler((call) async {
    if (call.method != 'progress') return;
    final m = (call.arguments as Map).cast<String, Object?>();
    final cb = _listeners[m['id']];
    if (cb == null) return;
    cb(
      (m['done'] as num?)?.toInt() ?? 0,
      (m['total'] as num?)?.toInt() ?? 0,
      m['preview'] as Uint8List?,
    );
  });
}

/// 本次放大被取消(用户点了取消)。调用方据此静默收场,不报错。
class LocalUpscaleCancelled implements Exception {
  const LocalUpscaleCancelled();
}

/// 跑一次本地超分。[image] 是 PNG(或 ImageIO 认得的格式)字节;[modelPath] 是
/// 已下载好的 `.mlpackage` 目录(见 [UpscaleModelStore.ensure])。
/// 返回 (结果 PNG, 宽, 高)。[abort] 触发后原生侧在下一块之前停下。
///
/// [previewMax] 是进度预览的长边像素;0 = 不要预览。
Future<({Uint8List png, int width, int height})> upscaleLocal(
  Uint8List image, {
  required LocalUpscaleModel model,
  required int scale,
  required String modelPath,
  LocalUpscaleProgress? onProgress,
  GenAbort? abort,
  int previewMax = 1600,
}) async {
  _ensureHandler();
  final id = 'up${++_seq}';
  if (onProgress != null) _listeners[id] = onProgress;
  abort?.whenAbort(() {
    unawaited(_channel.invokeMethod<void>('cancel', id).catchError((_) {}));
  });
  try {
    final file = model.fileFor(scale);
    final r = await _channel.invokeMapMethod<String, Object?>('run', {
      'id': id,
      'model': file.id,
      'version': file.version,
      'path': modelPath,
      'scale': scale,
      'image': image,
      'previewMax': previewMax,
    });
    final png = r?['png'];
    if (png is! Uint8List || png.isEmpty) {
      throw StateError(l10nNow.localUpscaleNoOutput);
    }
    return (
      png: png,
      width: (r!['width'] as num).toInt(),
      height: (r['height'] as num).toInt(),
    );
  } on PlatformException catch (e) {
    if (e.code == 'cancelled' || (abort?.aborted ?? false)) {
      throw const LocalUpscaleCancelled();
    }
    throw Exception(e.message ?? e.code);
  } finally {
    _listeners.remove(id);
  }
}

/// 放掉原生侧常驻的模型(内存吃紧时原生也会自己放)。
Future<void> releaseLocalUpscaleModels() async {
  try {
    await _channel.invokeMethod<void>('release');
  } catch (_) {}
}
