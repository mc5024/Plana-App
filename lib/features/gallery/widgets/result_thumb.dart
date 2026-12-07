import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/store/app_stores.dart';
import '../../../core/theme/app_theme.dart' show Motion;
import '../../generate/widgets/common.dart' show StripeThumb;
import '../gallery_store.dart';
import '../models.dart';

/// 缩略图:内存有字节直接用;没有(重启水合/RAM 减负)按 id 懒读盘上
/// 缩略图,读到并解码出来之前垫斜纹占位。胶片条、网格、平板历史栏共用,
/// 尺寸由外部给定。按格子大小解码,不按原图 / 缩略图文件的尺寸。
///
/// 一律读缩略图,不读原图:缩略图是等比的(短边 512,不裁切),构图完整,
/// 平板历史栏那么大也够清楚。读原图的话,只留云端时每次重启历史栏都要把
/// 一张张原图从云端重新拉下来(放大过的一张几十 MB),本机有原图也要整张解码。
class ResultThumb extends ConsumerWidget {
  const ResultThumb({
    super.key,
    required this.result,
    required this.width,
    required this.height,
    this.radius = 10,
    this.fit = BoxFit.cover,
    this.maxDecodeWidth,
  });

  final ResultImage result;
  final double width;
  final double height;
  final double radius;
  final BoxFit fit;
  final int? maxDecodeWidth;

  /// 解码宽度按 64px 一档取整:捏合换列时不至于每一帧都换一份解码。
  static int _bucket(double px) => math.max(64, (px / 64).ceil() * 64);

  /// 这张缩略图在 [width]×[height] 格子里用的那份解码。格子外面(比如从格子
  /// 飞出去的动画)拿同样的参数调它,命中的是同一份 ImageCache,不用再解一次。
  ///
  /// [store] 只在内存里没有字节时才取(取它要 AppStores)。
  static ImageProvider imageFor(
    ResultImage result,
    GalleryStore Function() store, {
    required double width,
    required double height,
    required double dpr,
    BoxFit fit = BoxFit.cover,
    int? maxDecodeWidth,
  }) {
    final bytes = result.bytes;
    final ImageProvider base = bytes != null
        ? MemoryImage(bytes)
        : GalleryThumbImage(
            result.id,
            store(),
            width: result.width,
            height: result.height,
          );
    // cover:按图的长宽比算出铺满格子所需的解码宽度;contain 等只要放得下
    final w = result.width, h = result.height;
    final scale = w > 0 && h > 0
        ? (fit == BoxFit.cover
              ? math.max(width / w, height / h)
              : math.min(width / w, height / h))
        : math.max(width, height);
    final rawW = _bucket((w > 0 ? w * scale : scale) * dpr);
    final decodeW = maxDecodeWidth != null
        ? math.min(rawW, maxDecodeWidth)
        : rawW;
    return ResizeImage(base, width: decodeW);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: Image(
        image: imageFor(
          result,
          () => ref.watch(appStoresProvider).gallery,
          width: width,
          height: height,
          dpr: MediaQuery.devicePixelRatioOf(context),
          fit: fit,
          maxDecodeWidth: maxDecodeWidth,
        ),
        width: width,
        height: height,
        fit: fit,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) =>
            StripeThumb(width: width, height: height, radius: radius),
        // 解码出第一帧前仍垫着斜纹,出来后交叉淡入;缓存里现成的直接画
        frameBuilder: (context, child, frame, sync) => sync
            ? child
            : Stack(
                children: [
                  AnimatedOpacity(
                    opacity: frame == null ? 1 : 0,
                    duration: Motion.fast,
                    child: StripeThumb(
                      width: width,
                      height: height,
                      radius: radius,
                    ),
                  ),
                  AnimatedOpacity(
                    opacity: frame == null ? 0 : 1,
                    duration: Motion.fast,
                    child: child,
                  ),
                ],
              ),
      ),
    );
  }
}

/// 图库缩略图(按 id 认)。同一张反复进出视野直接命中 ImageCache,
/// 不再每次重读文件、换一份字节就换一份解码。
/// [width] / [height] 是这张图的尺寸(只用来认旧版方形裁切的缩略图,不进缓存键)。
class GalleryThumbImage extends ImageProvider<GalleryThumbImage> {
  const GalleryThumbImage(
    this.id,
    this.store, {
    this.width = 0,
    this.height = 0,
  });

  final String id;
  final GalleryStore store;
  final int width;
  final int height;

  @override
  Future<GalleryThumbImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    GalleryThumbImage key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(
    codec: _load(decode),
    scale: 1,
    debugLabel: 'gallery-thumb:$id',
  );

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    final bytes = await store.readThumb(id, width: width, height: height);
    if (bytes == null) throw StateError('缩略图读不到: $id');
    return decode(await ui.ImmutableBuffer.fromUint8List(bytes));
  }

  @override
  bool operator ==(Object other) =>
      other is GalleryThumbImage &&
      other.id == id &&
      identical(other.store, store);

  @override
  int get hashCode => Object.hash(id, identityHashCode(store));
}
