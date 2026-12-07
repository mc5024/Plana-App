import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:photo_manager/photo_manager.dart' show AssetEntity;

import '../theme/theme_settings.dart';
import '../ui/gallery_picker_page.dart';
import 'harmony_compat.dart';
import 'log.dart';

/// 选中的图片:文件名 + 原始字节。
class PickedImage {
  const PickedImage(this.name, this.bytes);

  final String name;
  final Uint8List bytes;

  /// 去扩展名(入库命名/展示用)。
  String get baseName => name.replaceAll(RegExp(r'\.[^.]+$'), '');
}

/// 选单张图片,取消返回 null。
///
/// iOS:系统 Photos 选择器;Android:默认应用内图库选择器(直读媒体库,全部相册
/// 可达;系统照片选择器只放行固定分类且不看 app 权限),右上角可改走系统选择器
/// 兜底;设置里选了系统、或在卓易通这类容器里,直接走系统选择器,见
/// [_inAppGallery]。桌面端:原生文件对话框。
Future<PickedImage?> pickImageFile(BuildContext context) async {
  final list = await _pick(context, multiple: false);
  return list.isEmpty ? null : list.first;
}

/// 选多张图片,取消/空选返回空列表。[max] 可限制单次最多勾选张数。
Future<List<PickedImage>> pickImageFiles(BuildContext context, {int? max}) =>
    _pick(context, multiple: true, max: max);

/// [pickImagesOrFiles] 的结果:图库与文件浏览器二选一,同一次只有一支非空。
class PickedSources {
  const PickedSources.images(this.images) : files = const [];

  const PickedSources.files(this.files) : images = const [];

  const PickedSources.none() : images = const [], files = const [];

  /// 从照片选择器选的图,字节已读好。
  final List<PickedImage> images;

  /// 从系统文件浏览器选的文件,字节未读(见 `file_read.dart`)。
  final List<PlatformFile> files;

  bool get isEmpty => images.isEmpty && files.isEmpty;
}

/// 同 [pickImageFiles],但「从文件选」那支**不限扩展名**:图片之外的内容
/// (如 .naiv4vibe / .naiv4vibebundle)也挑得到,由调用方按内容自行分流。
/// 扩展名过滤在 Android 上会把这类自定义后缀直接挡住(没有对应 MIME),
/// 顺带也会漏掉文件管理器认不出 MIME 的图。
///
/// 文件那支不预读字节:整包 vibe 可能上百 MB(图是 base64),`withData` 会把
/// 整批堆进内存;交调用方按 `file_read.dart` 流式读。
Future<PickedSources> pickImagesOrFiles(
  BuildContext context, {
  int? max,
}) async {
  // iOS 不进入应用内 GalleryPickerPage。图片由 file_picker 转发到
  // PHPickerViewController,文件由 UIDocumentPickerViewController 处理。
  // 两者都是系统界面,这里仅用一个轻量的来源选择表保留原来「图片 / 文件」
  // 两种导入能力。
  if (Platform.isIOS) return _pickIOSImagesOrFiles(context, max: max);

  if (await _inAppGallery(context)) {
    if (!context.mounted) return const PickedSources.none();
    final out = await _gallery(context, multiple: true, max: max);
    if (out == null) return const PickedSources.none();
    if (!out.useFileBrowser) {
      return PickedSources.images(out.images);
    }
    // 用户点了「从文件选」→ 落到下方系统文件浏览器
  }
  final res = await FilePicker.platform.pickFiles(
    type: FileType.any,
    allowMultiple: true,
  );
  return PickedSources.files(res?.files ?? const []);
}

// 文件对话框的扩展名过滤(桌面端与移动端兜底共用)。
const _imageExts = ['png', 'jpg', 'jpeg', 'webp', 'gif'];

Future<List<PickedImage>> _pick(
  BuildContext context, {
  required bool multiple,
  int? max,
}) async {
  // FileType.image 在 iOS 上由 file_picker 使用 PHPickerViewController,
  // 而不是应用内图库。compressionQuality=0 且 withData=true 保留原始字节,
  // 包括 PNG 中的生成参数元数据。
  if (Platform.isIOS) return _pickSystemImages(multiple: multiple, max: max);

  if (await _inAppGallery(context)) {
    if (!context.mounted) return const [];
    final out = await _gallery(context, multiple: multiple, max: max);
    if (out == null) return const [];
    if (!out.useFileBrowser) return out.images;
    // 用户点了「从文件选」→ 落到下方系统文件浏览器
  }
  final res = await FilePicker.platform.pickFiles(
    type: FileType.custom, // 桌面端/Android 文件管理器兜底
    allowedExtensions: _imageExts,
    allowMultiple: multiple,
    withData: true,
    compressionQuality: 0, // 禁止重压缩:PNG 里的生成参数元数据必须原样保留
  );
  final out = [
    for (final f in res?.files ?? const <PlatformFile>[])
      if (f.bytes case final b? when b.isNotEmpty) PickedImage(f.name, b),
  ];
  if (max != null && out.length > max) return out.sublist(0, max);
  return out;
}

/// iOS 系统 Photos 选择器。
///
/// `FileType.image` 是 file_picker 在 iOS 上切换到 PHPicker 的关键；不能用
/// `FileType.custom`,后者会打开系统 Files 文档选择器而不是照片库。
///
/// PHPicker 的勾选上限 file_picker 没有暴露,[max] 只能在选完后截断。
Future<List<PickedImage>> _pickSystemImages({
  required bool multiple,
  int? max,
}) async {
  final res = await FilePicker.platform.pickFiles(
    type: FileType.image,
    allowMultiple: multiple,
    withData: true,
    // 不让系统/插件重压缩,以免丢掉 PNG 元数据。
    compressionQuality: 0,
  );
  final out = _pickedImagesFromFiles(res?.files ?? const <PlatformFile>[]);
  if (max != null && out.length > max) return out.sublist(0, max);
  return out;
}

List<PickedImage> _pickedImagesFromFiles(Iterable<PlatformFile> files) => [
  for (final f in files)
    if (f.bytes case final b? when b.isNotEmpty) PickedImage(f.name, b),
];

/// iOS 混合导入入口的来源选择。图片与文件都继续交给系统原生界面,
/// 这个弹层不展示任何媒体内容,因此不会替代系统选择器。
enum _IOSPickSource { photos, files }

Future<PickedSources> _pickIOSImagesOrFiles(
  BuildContext context, {
  int? max,
}) async {
  final source = await showCupertinoModalPopup<_IOSPickSource>(
    context: context,
    builder: (ctx) => CupertinoActionSheet(
      title: const Text('导入图片或文件'),
      actions: [
        CupertinoActionSheetAction(
          onPressed: () => Navigator.of(ctx).pop(_IOSPickSource.photos),
          child: const Text('从照片选择'),
        ),
        CupertinoActionSheetAction(
          onPressed: () => Navigator.of(ctx).pop(_IOSPickSource.files),
          child: const Text('从文件选择'),
        ),
      ],
      cancelButton: CupertinoActionSheetAction(
        onPressed: () => Navigator.of(ctx).pop(),
        child: const Text('取消'),
      ),
    ),
  );

  switch (source) {
    case _IOSPickSource.photos:
      return PickedSources.images(
        await _pickSystemImages(multiple: true, max: max),
      );
    case _IOSPickSource.files:
      final res = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: true,
      );
      return PickedSources.files(res?.files ?? const <PlatformFile>[]);
    case null:
      return const PickedSources.none();
  }
}

/// 先进应用内图库吗:仅 Android;设置里选过就按设置,没选过默认进 ——
/// 鸿蒙的安卓兼容容器(卓易通 / 出境易)里默认不进,直接落到图库右上角那个
/// 入口(系统选择器 / 文件浏览器)。容器里的媒体库桥接在鸿蒙侧,应用内图库
/// 逐张查库、查文件都要跨过去一趟,进页比普通机慢得多。
Future<bool> _inAppGallery(BuildContext context) async {
  if (!Platform.isAndroid) return false;
  final system = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(themeSettingsProvider).systemPicker;
  return !(system ?? await isHarmonyCompatContainer);
}

/// 应用内图库选择器,返回 null = 用户取消。
Future<GalleryPickOutcome?> _gallery(
  BuildContext context, {
  required bool multiple,
  int? max,
}) => Navigator.of(context).push<GalleryPickOutcome>(
  MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => GalleryPickerPage(multiple: multiple, max: max),
  ),
);

/// 图库资产 → 原文件字节(PNG 元数据原样保留)。
/// 优先走 [AssetEntity.originFile] 直接在 Dart 侧读文件,减少原生侧内存拷贝与
/// MethodChannel 大字节传输;拿不到文件或读失败时回落 [AssetEntity.originBytes]。
Future<PickedImage?> readAssetImage(AssetEntity a) async {
  Uint8List? bytes;
  try {
    final file = await a.originFile;
    if (file != null && await file.exists()) {
      bytes = await file.readAsBytes();
    }
  } catch (e) {
    logd('[picker] originFile 读取失败(${a.id}),回落 originBytes: $e');
  }
  if (bytes == null || bytes.isEmpty) {
    try {
      bytes = await a.originBytes;
    } catch (e) {
      logd('[picker] originBytes 读取失败(${a.id}): $e');
      return null;
    }
  }
  if (bytes == null || bytes.isEmpty) return null;
  var name = a.title ?? '';
  if (name.isEmpty) {
    try {
      name = await a.titleAsync;
    } catch (_) {}
  }
  return PickedImage(name.isEmpty ? 'image' : name, bytes);
}
