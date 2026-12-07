import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../core/store/cache_sweep.dart' show kGallerySaveCacheDir;
import 'models.dart';
import 'phone_image_date.dart';
import 'save_settings.dart';

/// 保存顺序独立于历史的展示/分组/勾选顺序。未知日期放最后；同一毫秒
/// 生成的图片按入库序号排列，批次共用 seed 也不会丢失或打乱。
List<ResultImage> oldestFirstForSave(Iterable<ResultImage> images) =>
    images.toList()..sort((a, b) {
      final aKnown = a.createdAt > 0;
      final bKnown = b.createdAt > 0;
      if (aKnown != bKnown) return aKnown ? -1 : 1;
      final time = aKnown ? a.createdAt.compareTo(b.createdAt) : 0;
      return time != 0
          ? time
          : _imageOrderKey(a.id).compareTo(_imageOrderKey(b.id));
    });

String _imageOrderKey(String id) {
  final generated = RegExp(r'^gen(\d+)$').firstMatch(id);
  if (generated != null) return 'gen${generated[1]!.padLeft(12, '0')}';
  return id.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
}

/// 固定宽度的本地生成时间在种子号前，手机按名称升序也能按时间排列。
/// 包含入库 ID，避免同 seed / 同毫秒的不同图片撞名。不伪造未知时间。
String phoneGalleryImageName(ResultImage image) {
  var stamp = 'unknown';
  if (image.createdAt > 0) {
    final at = DateTime.fromMillisecondsSinceEpoch(image.createdAt);
    String pad(int value, [int width = 2]) =>
        value.toString().padLeft(width, '0');
    stamp =
        '${pad(at.year, 4)}${pad(at.month)}${pad(at.day)}_'
        '${pad(at.hour)}${pad(at.minute)}${pad(at.second)}_${pad(at.millisecond, 3)}';
  }
  return 'plana_${stamp}_${_imageOrderKey(image.id)}_${image.seed}';
}

int _lastSavedAt = 0;
int? _cachedAndroidSdk;
int _tempDirSeq = 0;

@visibleForTesting
void resetPhoneGallerySaveForTest() {
  _cachedAndroidSdk = null;
}

/// 保存时刻，逐张严格递增，批量保存在相册里仍按保存顺序排列。
int _nextSavedAt() {
  final now = DateTime.now().millisecondsSinceEpoch;
  return _lastSavedAt = now > _lastSavedAt ? now : _lastSavedAt + 1;
}

Future<int> _androidSdkInt() async {
  if (_cachedAndroidSdk case final sdk?) return sdk;
  final sdk = int.tryParse(await PhotoManager.systemVersion()) ?? 0;
  if (sdk > 0) _cachedAndroidSdk = sdk;
  return sdk;
}

/// 创建本次写盘专用的临时目录，写完由调用方清理。
Future<Directory> createGalleryTempDir([String prefix = 'save']) async {
  Directory base;
  try {
    base = await getTemporaryDirectory();
  } on MissingPluginException {
    base = Directory.systemTemp;
  }
  final tag =
      '${prefix}_${DateTime.now().microsecondsSinceEpoch}_${++_tempDirSeq}';
  final dir = Directory('${base.path}/$kGallerySaveCacheDir/$tag');
  await dir.create(recursive: true);
  return dir;
}

/// 分块异步落盘，避免单次大缓冲拷贝。
Future<void> writeBytesChunked(File file, Uint8List bytes) async {
  const chunkSize = 512 * 1024;
  final raf = await file.open(mode: FileMode.write);
  try {
    var pos = 0;
    while (pos < bytes.length) {
      final next = pos + chunkSize < bytes.length
          ? pos + chunkSize
          : bytes.length;
      await raf.writeFrom(bytes, pos, next);
      pos = next;
    }
  } finally {
    await raf.close();
  }
}

/// 通过临时文件经 Gal 写入相册，避免大图字节跨越 MethodChannel。
Future<void> saveImageBytesWithGal(
  Uint8List bytes, {
  required String name,
  required String extension,
  String? album,
}) async {
  if (kIsWeb) {
    await Gal.putImageBytes(bytes, name: name, album: album);
    return;
  }
  final safeName = name.replaceAll(RegExp(r'[/\\]'), '_');
  final dir = await createGalleryTempDir('gal');
  try {
    final file = File('${dir.path}/$safeName.$extension');
    await writeBytesChunked(file, bytes);
    await Gal.putImage(file.path, album: album);
  } finally {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  }
}

/// 字节已经经过 processForSave；只补充拍摄日期（保存时刻），不修改像素及
/// PNG 提示词。日期写进 EXIF，通过临时文件路径交给原生流式写入 MediaStore。
/// 调用方先按原逻辑申请保存权限；写入异常直接交回，不能盲目重试而重复存图。
Future<int> saveProcessedImageToPhone(
  Uint8List bytes, {
  required ResultImage image,
  required SaveFormat format,
  String? album,
}) async {
  final name = phoneGalleryImageName(image);
  final savedAt = _nextSavedAt();
  if (kIsWeb) {
    Uint8List dated;
    try {
      dated = withPhoneCaptureDate(bytes, savedAt, format);
    } catch (_) {
      dated = bytes;
    }
    await Gal.putImageBytes(dated, name: name, album: album);
    return dated.length;
  }

  final filename = '$name.${format.name}';
  final dir = await createGalleryTempDir();
  try {
    final file = File('${dir.path}/$filename');
    int size;
    try {
      size = await writeWithPhoneCaptureDateToFile(
        bytes,
        savedAt,
        format,
        file,
      );
    } catch (_) {
      await file.writeAsBytes(bytes, flush: true);
      size = bytes.length;
    }
    if (defaultTargetPlatform == TargetPlatform.android) {
      final sdk = await _androidSdkInt();
      if (sdk >= 29) {
        await PhotoManager.editor.saveImageWithPath(
          file.path,
          title: filename,
          relativePath: album == null ? 'Pictures/' : 'Pictures/$album/',
          creationDate: DateTime.fromMillisecondsSinceEpoch(savedAt),
        );
        return size;
      }
    }
    await Gal.putImage(file.path, album: album);
    return size;
  } finally {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  }
}
