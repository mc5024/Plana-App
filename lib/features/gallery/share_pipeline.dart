import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart' show XFile;

import '../../core/store/cache_sweep.dart' show kShareCacheDir;
import 'gallery_store.dart';
import 'models.dart';
import 'save_pipeline.dart';
import 'save_settings.dart';

int _shareBatchSeq = 0;

/// 把这几张按保存设置处理好、落进分享缓存,返回可交给系统分享面板的文件。
/// 网格弹层的批量 / 单张分享与胶片条的上滑分享共用这一条路。
///
/// 写入 `cache/[kShareCacheDir]/batch_<timestamp>` 独立子目录，不影响同目录其他导出临时文件，
/// 文件名包含图片 id，避免同 seed 互相覆写。
///
/// `failed` 是读不出来 / 处理失败而跳过的张数。[onEach] 每处理完一张调一次
/// (批量进度用),返回 false 即中止剩余 —— 弹层已经关了那种。
Future<({List<XFile> files, int failed})> prepareShareFiles(
  List<ResultImage> items, {
  required GalleryStore store,
  required SaveSettings settings,
  bool Function(int done)? onEach,
}) async {
  final jpg = settings.format == SaveFormat.jpg;
  final ext = jpg ? 'jpg' : 'png';
  final files = <XFile>[];
  final usedNames = <String>{};
  var failed = 0;
  try {
    final batchTag =
        'batch_${DateTime.now().microsecondsSinceEpoch}_${++_shareBatchSeq}';
    final dir = Directory(
      '${(await getTemporaryDirectory()).path}/$kShareCacheDir/$batchTag',
    );
    await dir.create(recursive: true);
    for (var i = 0; i < items.length; i++) {
      final r = items[i];
      try {
        final bytes = r.bytes ?? await store.readImage(r.id);
        if (bytes == null) {
          failed++;
        } else {
          final out = await processForSave(bytes, settings);
          final safeId = r.id.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
          var name = 'plana_${safeId}_${r.seed}.$ext';
          if (!usedNames.add(name)) {
            name = 'plana_${safeId}_${r.seed}_$i.$ext';
            usedNames.add(name);
          }
          final f = File('${dir.path}/$name');
          await f.writeAsBytes(out, flush: true);
          files.add(XFile(f.path, mimeType: jpg ? 'image/jpeg' : 'image/png'));
        }
      } catch (_) {
        failed++;
      }
      if (onEach != null && !onEach(files.length + failed)) break;
    }
  } catch (_) {
    failed = items.length - files.length;
  }
  return (files: files, failed: failed);
}
