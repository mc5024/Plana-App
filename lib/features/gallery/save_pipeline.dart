import 'dart:io';
import 'dart:isolate' show TransferableTypedData;

import 'package:flutter/foundation.dart'
    show TargetPlatform, compute, defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;

import '../../core/util/png_meta.dart';
import '../../core/util/webp_to_png.dart';
import 'phone_gallery_save.dart' show createGalleryTempDir, writeBytesChunked;
import 'save_settings.dart';

const _codecChannel = MethodChannel('plana/image_codec');

/// 按保存设置处理图片字节(对齐 web `processImageForSave`):
/// - PNG + 原始:原字节直出(图库里存的是 WebP 的无损还原成 PNG,像素 / 隐写 / 参数不变);
///   PNG + 清除/自定义:走 png_meta 写入端;
/// - JPG:重编码(透明合白底),有损无元数据,清除/自定义等同。
/// 估算大小 = 真实走一遍取长度,估算即实际。
Future<Uint8List> processForSave(Uint8List bytes, SaveSettings o) async {
  if (o.format == SaveFormat.jpg) {
    final quality = (o.quality * 100).round().clamp(10, 100);
    return _encodeJpg(bytes, quality);
  }
  return switch (o.meta) {
    SaveMeta.original =>
      isWebp(bytes)
          ? compute(_webpToPngTransfer, TransferableTypedData.fromList([bytes]))
          : bytes,
    SaveMeta.clean => cleanImagePng(bytes),
    SaveMeta.custom => writeCustomMetadataPng(bytes, o.customPrompt),
  };
}

Uint8List _webpToPngTransfer(TransferableTypedData data) =>
    webpToPng(data.materialize().asUint8List());

Future<Uint8List> _encodeJpg(Uint8List bytes, int quality) async {
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    final native = await _encodeJpgAndroid(bytes, quality);
    if (native != null) return native;
  }
  return compute(_encodeJpgDart, (
    TransferableTypedData.fromList([bytes]),
    quality,
  ));
}

/// Android 原生编解码：通过临时文件路径传递，避免大图字节经 MethodChannel 拷贝。
Future<Uint8List?> _encodeJpgAndroid(Uint8List bytes, int quality) async {
  final dir = await createGalleryTempDir('jpg');
  try {
    final inFile = File('${dir.path}/in.img');
    final outFile = File('${dir.path}/out.jpg');
    await writeBytesChunked(inFile, bytes);
    await _codecChannel.invokeMethod<void>('encodeJpg', {
      'inputPath': inFile.path,
      'outputPath': outFile.path,
      'quality': quality,
    });
    if (!await outFile.exists() || await outFile.length() <= 0) {
      return null;
    }
    return await outFile.readAsBytes();
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return null;
  } finally {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  }
}

/// 后台 isolate 兜底:解码 → 按需合白底(JPG 无透明)→ 按质量编码。
Uint8List _encodeJpgDart((TransferableTypedData, int) arg) {
  final (data, quality) = arg;
  final bytes = data.materialize().asUint8List();
  final src = img.decodeImage(bytes);
  if (src == null) throw StateError('图片解码失败');
  var hasTransparency = false;
  if (src.hasAlpha) {
    for (final p in src) {
      if (p.a < 255) {
        hasTransparency = true;
        break;
      }
    }
  }
  final img.Image target;
  if (!hasTransparency) {
    target = src;
  } else {
    target = img.Image(
      width: src.width,
      height: src.height,
      numChannels: 3,
    );
    img.fill(target, color: img.ColorRgb8(255, 255, 255));
    img.compositeImage(target, src);
  }
  return Uint8List.fromList(
    img.encodeJpg(target, quality: quality, chroma: img.JpegChroma.yuv420),
  );
}
