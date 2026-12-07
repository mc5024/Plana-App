/// 「图片显示在对话里」那一块:**一个图框**。在出图时是逐帧预览 + 进度条,出好了是
/// 这条消息最新的那张,右下角浮着一颗「重新生成」。
///
/// 开了这个设置之后用户就不会再切去图库了,所以图库那边有的东西这儿得补齐 ——
/// 逐帧预览、进度、以及不满意时再来一张。少了任何一样,用户还是得切页,
/// 那这个设置就白开了。
///
/// **再出一张不往下追加,就在这个框里换。** 原先每出一张多一格,不满意多点几次,
/// 对话里就堆起一列差不多的图。之前出的都还在图库里,这条消息也照样记着
/// ([AssistantMsg.imageIds]),只是不画。预览帧到之前垫着上一张(压暗),
/// 不闪一下斜纹。
///
/// 图**始终在图库里**,库里删掉的直接不画,不留一格破图 —— 最新那张删了就往前找一张。
///
/// 选着图像模型时出的图也画在这个框里;重新生成时没有逐帧预览和进度,只走一条细条,
/// 没出成的原因写在框下面,带「重试」。
///
/// 一轮出了几张的([AssistantMsg.imageBatch]、AI 排的连续出图)**平铺成网格**,不用一张张
/// 翻。连续出图跑着的时候整批的格子先排好:出好的是图,手上那张是逐帧预览加进度环,
/// 还没轮到的是浅浅的空格;按了停,空格收起来。
///
/// 点一张图:iPad 上直接回创作页、把这张图的参数填进当前画布(见 [openResult]);
/// 手机上切去图库看大图。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/store/app_stores.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/ui/gen_progress_frame.dart';
import '../../../core/util/haptics.dart';
import '../../../core/util/image_pick.dart' show PickedImage;
import '../../gallery/gallery_state.dart'
    show galleryImageProvider, galleryProvider, galleryThumbProvider;
import '../../gallery/models.dart' show ResultImage;
import '../../generate/canvas_state.dart' show canvasWorkspaceProvider;
import '../../generate/gen_jobs.dart' show GenJob;
import '../../generate/gen_modules.dart' show genModulesProvider;
import '../../generate/generate_state.dart' show generateProvider;
import '../../generate/generation_controller.dart' show generationProvider;
import '../../generate/models.dart' show GenerateState;
import '../../generate/widgets/common.dart' show StripeThumb, hintSnack;
import '../../import/import_prefs.dart' show importPrefsProvider;
import '../../shell/shell_state.dart';
import '../domain/conversation.dart';
import '../application/assistant_controller.dart';
import '../application/draft_images.dart';
import '../../../l10n/l10n.dart';

/// 单张最高多少。宽度撑满对话区,超过这个高度的竖图按高度回算宽度 ——
/// 不封顶的话一张 832×1216 能吃掉一整屏,往下翻不到按钮。
const _maxH = 340.0;

const _radius = 14.0;

/// 按引用逐项比对图库匹配结果,避免无关图库变更触发历史消息内联图重建。
class _InlineMatch {
  const _InlineMatch(this.items);

  final List<ResultImage> items;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _InlineMatch || other.items.length != items.length) {
      return false;
    }
    for (var i = 0; i < items.length; i++) {
      if (!identical(items[i], other.items[i])) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(items);
}

_InlineMatch _resolveShown(List<ResultImage> all, List<String> ids, int batch) {
  if (ids.isEmpty || all.isEmpty) return const _InlineMatch([]);
  final wanted = ids.toSet();
  final found = <String, ResultImage>{};
  for (final r in all) {
    if (wanted.contains(r.id)) {
      found[r.id] = r;
      if (found.length == wanted.length) break;
    }
  }
  if (found.isEmpty) return const _InlineMatch([]);
  final tail = ids.length - batch.clamp(0, ids.length);
  final shown = [for (final id in ids.skip(tail)) ?found[id]];
  if (shown.isNotEmpty) return _InlineMatch(shown);
  for (var i = tail - 1; i >= 0; i--) {
    if (found[ids[i]] case final r?) return _InlineMatch([r]);
  }
  return const _InlineMatch([]);
}

class InlineImages extends ConsumerWidget {
  const InlineImages({super.key, required this.msg});

  final AssistantMsg msg;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jobId = ref.watch(assistantProvider.select((s) => s.jobs[msg.id]));
    final drawing = ref.watch(
      assistantProvider.select((s) => s.imageRuns.contains(msg.id)),
    );
    final error = ref.watch(
      assistantProvider.select((s) => s.imageErrors[msg.id]),
    );
    // 只盯自己这条任务:池子里哪条任务来一帧都会整份换掉,对话里每张图都
    // 跟着重建不值当。别的任务的帧不碰这条,它还是同一个对象,select 就挡掉了。
    final GenJob? job = jobId == null
        ? null
        : ref.watch(
            generationProvider.select((p) {
              for (final j in p.jobs) {
                if (j.id == jobId) return j;
              }
              return null;
            }),
          );
    // 在跑的连续出图(出的图显示在对话里时):格子按这一批排
    final batch = ref.watch(assistantProvider.select((s) => s.batches[msg.id]));
    final live = batch != null && batch.inline ? batch : null;
    // 最近一批里还在库里的;一张都不在了就往前找还在的最新那张
    var shown = const <ResultImage>[];
    final ids = msg.imageIds;
    if (live != null) {
      final all = ref.watch(galleryProvider).results;
      ResultImage? find(String id) => all.where((r) => r.id == id).firstOrNull;
      // 跑着的这一批只算这一批挂上的,上一批的不混进来
      final n = live.attached.clamp(0, ids.length);
      shown = [for (final id in ids.skip(ids.length - n)) ?find(id)];
    } else if (ids.isNotEmpty) {
      // 只盯这几张:图库别处的变动(出新图、删别的)不让历史消息里的图跟着重建
      shown = ref
          .watch(
            galleryProvider.select(
              (s) => _resolveShown(s.results, ids, msg.imageBatch),
            ),
          )
          .items;
    }
    final latest = shown.firstOrNull;
    final running = job;
    // 格子数:跑着时按整批排;按了停 / 出错就只剩出好的和手上那张
    final slots = live == null
        ? shown.length
        : live.stopping || live.failed
        ? shown.length + (running != null ? 1 : 0)
        : math.max(live.total, shown.length + (running != null ? 1 : 0));
    final tiled = slots > 1;
    final hasFrame = running != null || drawing || latest != null || tiled;

    // 开始出图、出完、失败时这一块的高度会变:让它长出来 / 收回去,不一下子顶开。
    // 没东西时也留着这层(零高),否则第一张出现时没有「从零长」的起点。
    return AnimatedSize(
      duration: Motion.medium,
      curve: Motion.emphasized,
      alignment: Alignment.topLeft,
      child: !hasFrame && error == null
          ? const SizedBox(width: double.infinity)
          : Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (hasFrame)
                    LayoutBuilder(
                      // 「正在出」和「出好的」在同一个框里交叉淡入。两张尺寸可能不同:
                      // 叠在左上角,长短交给外面那层 AnimatedSize,别居中了左右晃一下
                      builder: (context, box) => AnimatedSwitcher(
                        duration: Motion.medium,
                        layoutBuilder: (current, previous) => Stack(
                          alignment: Alignment.topLeft,
                          children: [...previous, ?current],
                        ),
                        child: tiled
                            ? _Grid(
                                key: const ValueKey('grid'),
                                msgId: msg.id,
                                results: shown,
                                slots: slots,
                                job: running,
                                live: live != null,
                                maxW: box.maxWidth,
                                imageGen: msg.imageGen != null,
                              )
                            : running != null
                            ? _Running(
                                key: ValueKey('running:${running.id}'),
                                job: running,
                                under: latest,
                                maxW: box.maxWidth,
                              )
                            : drawing
                            ? _Drawing(
                                key: const ValueKey('drawing'),
                                under: latest,
                                maxW: box.maxWidth,
                              )
                            : _Done(
                                key: ValueKey(latest!.id),
                                msgId: msg.id,
                                result: latest,
                                maxW: box.maxWidth,
                                imageGen: msg.imageGen != null,
                              ),
                      ),
                    ),
                  if (error != null)
                    _GenError(msgId: msg.id, error: error, below: hasFrame),
                ],
              ),
            ),
    );
  }
}

/// 目标尺寸:宽度撑满,竖图按 [_maxH] 回算。
Size _box(int w, int h, double maxW) {
  final aspect = (w > 0 && h > 0) ? w / h : 1.0;
  final capped = maxW.isFinite ? math.max(0.0, maxW) : _maxH * aspect;
  final width = math.min(capped, _maxH * aspect);
  return Size(width, width / aspect);
}

/// 图框:描一圈边 + 圆角裁切。
///
/// 对话背景和浅色图片之间没有分界,不描边的话白底图会糊在气泡区里看不出边界。
Widget _frame(BuildContext context, Size size, List<Widget> children) =>
    Container(
      width: size.width,
      height: size.height,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(_radius),
        border: Border.all(color: context.scheme.outlineVariant),
      ),
      // 边框自己占 1px,裁切半径要小掉这 1px 才不会在圆角处露出一牙底色
      child: ClipRRect(
        borderRadius: BorderRadius.circular(_radius - 1),
        child: Stack(fit: StackFit.expand, children: children),
      ),
    );

/// 图的字节。**读原图,不读缩略图**:缩略图只有几百像素宽,在这个尺寸下重开 app 之后
/// 满屏都是糊的(内存里还留着 bytes 的那几张不糊,所以问题只在重启后出现,更难发现)。
/// 原图没读回来之前先垫缩略图,有个东西看总比空着强。
Uint8List? _bytesOf(WidgetRef ref, ResultImage r) =>
    r.bytes ??
    ref.watch(galleryImageProvider(r.id)).value ??
    ref.watch(galleryThumbProvider(r.id)).value;

/// 出好的那一张。一批几张的平铺在 [_Grid] 里,不走这里。
class _Done extends StatelessWidget {
  const _Done({
    super.key,
    required this.msgId,
    required this.result,
    required this.maxW,
    this.imageGen = false,
  });

  final String msgId;
  final ResultImage result;
  final double maxW;

  /// 这张是图像模型出的:「重新生成」再调一次图像模型。
  final bool imageGen;

  @override
  Widget build(BuildContext context) {
    final size = _box(result.width, result.height, maxW);
    return _frame(context, size, [
      _Shot(result: result, size: size),
      // 跑着的时候框里换成了进度,这颗跟着一起不在 —— 同一条消息连投两单,
      // 进度条只跟得住一单。
      Positioned(
        right: 10,
        bottom: 10,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _QuoteButton(result: result),
            const SizedBox(width: 8),
            _AgainButton(msgId: msgId, imageGen: imageGen),
          ],
        ),
      ),
    ]);
  }
}

/// 格子之间的缝。
const _gap = 6.0;

/// 格子的圆角。比单张的框小一号,一排排挨着不显得臃肿。
const _tileRadius = 10.0;

/// 一格最宽、最高。iPad 上对话区很宽,不封顶的话四列竖图能占满一屏。
const _maxTileW = 240.0;
const _maxTileH = 260.0;

/// 几张排几列:2、4 张两列,3、5、6、9 张三列,再多四列。窄屏一格不小于 96,最多三列。
int gridColumns(int n, double maxW) {
  if (n <= 1) return 1;
  final want = switch (n) {
    2 || 4 => 2,
    3 || 5 || 6 || 9 => 3,
    _ => 4,
  };
  final fit = ((maxW + _gap) / (96 + _gap)).floor().clamp(2, 4);
  return math.min(want, fit);
}

/// 一批几张平铺。格子大小按这一批的画幅(都一样大)算;每一格各自从空格 → 预览 → 成图
/// 交叉淡入、轻轻放大一点落定,整排不跳。点开([openResult]),长按引用到输入框。
class _Grid extends StatelessWidget {
  const _Grid({
    super.key,
    required this.msgId,
    required this.results,
    required this.slots,
    required this.maxW,
    this.job,
    this.live = false,
    this.imageGen = false,
  });

  final String msgId;
  final List<ResultImage> results;
  final int slots;
  final double maxW;

  /// 手上正在出的那张。
  final GenJob? job;

  /// 连续出图还在跑:不给「重新生成」,也不提示长按。
  final bool live;
  final bool imageGen;

  @override
  Widget build(BuildContext context) {
    final first = results.firstOrNull;
    final running = job;
    final (w, h) = first != null
        ? (first.width, first.height)
        : running != null
        ? (running.width, running.height)
        : (1, 1);
    final aspect = w > 0 && h > 0 ? w / h : 1.0;
    final cols = gridColumns(slots, maxW);
    final tileW = math.min(
      (maxW - _gap * (cols - 1)) / cols,
      math.min(_maxTileW, _maxTileH * aspect),
    );
    final size = Size(tileW, tileW / aspect);

    Widget slot(int i) {
      final Widget child;
      if (i < results.length) {
        child = _GridShot(
          key: ValueKey('shot:${results[i].id}'),
          result: results[i],
          size: size,
        );
      } else if (i == results.length && running != null) {
        child = _GridRunning(
          key: ValueKey('run:${running.id}'),
          job: running,
          size: size,
        );
      } else {
        child = _GridEmpty(key: const ValueKey('empty'), size: size);
      }
      return SizedBox.fromSize(
        size: size,
        child: AnimatedSwitcher(
          duration: Motion.medium,
          switchInCurve: Motion.emphasized,
          switchOutCurve: Curves.easeIn,
          transitionBuilder: (c, a) => FadeTransition(
            opacity: a,
            child: ScaleTransition(
              scale: Tween(begin: .94, end: 1.0).animate(a),
              child: c,
            ),
          ),
          layoutBuilder: (current, previous) =>
              Stack(fit: StackFit.expand, children: [...previous, ?current]),
          child: child,
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: tileW * cols + _gap * (cols - 1),
          child: Wrap(
            spacing: _gap,
            runSpacing: _gap,
            children: [for (var i = 0; i < slots; i++) slot(i)],
          ),
        ),
        // 跑完了才有:左边一行小字说怎么用,右边「重新生成」。跑着的时候收起来
        AnimatedSize(
          duration: Motion.medium,
          curve: Motion.emphasized,
          alignment: Alignment.topLeft,
          child: live
              ? const SizedBox(width: double.infinity)
              : Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: SizedBox(
                    width: tileW * cols + _gap * (cols - 1),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            // 图像模型出的没有参数可填,点开还是看大图
                            tapFillsCreate(context) && !imageGen
                                ? context.l10n.imageGridHintFill
                                : context.l10n.imageGridHint,
                            style: context.texts.labelSmall!.copyWith(
                              color: context.scheme.outline,
                            ),
                          ),
                        ),
                        _AgainButton(
                          msgId: msgId,
                          imageGen: imageGen,
                          compact: true,
                        ),
                      ],
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

/// 一格的边框和裁切,同 [_frame],圆角小一号。
Widget _tile(BuildContext context, Size size, Widget child) => Container(
  width: size.width,
  height: size.height,
  decoration: BoxDecoration(
    borderRadius: BorderRadius.circular(_tileRadius),
    border: Border.all(color: context.scheme.outlineVariant),
  ),
  child: ClipRRect(
    borderRadius: BorderRadius.circular(_tileRadius - 1),
    child: child,
  ),
);

/// 出好的一格。点开见 [openResult];长按引用到输入框,按下去时轻轻缩一下,认出长按就震一下。
class _GridShot extends ConsumerStatefulWidget {
  const _GridShot({super.key, required this.result, required this.size});

  final ResultImage result;
  final Size size;

  @override
  ConsumerState<_GridShot> createState() => _GridShotState();
}

class _GridShotState extends ConsumerState<_GridShot> {
  var _down = false;

  void _press(bool down) {
    if (_down != down) setState(() => _down = down);
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.result;
    final bytes = _bytesOf(ref, r);
    return GestureDetector(
      onTapDown: (_) => _press(true),
      onTapUp: (_) => _press(false),
      onTapCancel: () => _press(false),
      onTap: () => openResult(context, ref, r),
      onLongPressStart: (_) {
        _press(true);
        quoteResult(context, ref, r);
      },
      onLongPressEnd: (_) => _press(false),
      onLongPressCancel: () => _press(false),
      child: AnimatedScale(
        scale: _down ? .95 : 1,
        duration: Motion.fast,
        curve: Motion.emphasized,
        child: _tile(
          context,
          widget.size,
          bytes != null
              ? _Bitmap(bytes: bytes, size: widget.size)
              : StripeThumb(
                  width: widget.size.width,
                  height: widget.size.height,
                  radius: 0,
                ),
        ),
      ),
    );
  }
}

/// 手上正在出的那一格:逐帧预览 + 外框进度环,同单张的 [_Running],细一号。
class _GridRunning extends StatelessWidget {
  const _GridRunning({super.key, required this.job, required this.size});

  final GenJob job;
  final Size size;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final preview = job.preview;
    return GenProgressFrame(
      progress: job.progress,
      hasPreview: preview != null,
      radius: _tileRadius,
      innerRadius: _tileRadius - 1,
      inset: 1,
      strokeWidth: 2,
      trackColor: scheme.outlineVariant,
      progressColor: scheme.primary,
      child: preview != null
          ? Image.memory(preview, fit: BoxFit.cover, gaplessPlayback: true)
          : StripeThumb(width: size.width, height: size.height, radius: 0),
    );
  }
}

/// 还没轮到的一格:浅浅一块底,不抢已经出好的图。
class _GridEmpty extends StatelessWidget {
  const _GridEmpty({super.key, required this.size});

  final Size size;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      width: size.width,
      height: size.height,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: .45),
        borderRadius: BorderRadius.circular(_tileRadius),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: .6)),
      ),
    );
  }
}

/// 框里的一张,点开见 [openResult]。
class _Shot extends ConsumerWidget {
  const _Shot({required this.result, required this.size});

  final ResultImage result;
  final Size size;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final bytes = _bytesOf(ref, result);
    return GestureDetector(
      onTap: () => openResult(context, ref, result),
      child: bytes != null
          ? _Bitmap(bytes: bytes, size: size)
          : StripeThumb(width: size.width, height: size.height, radius: 0),
    );
  }
}

/// 解码尺寸按显示尺寸来。原图是 1216×832 这个量级,一条长对话里几张全尺寸位图
/// 就能把内存吃穿 —— `cacheWidth` 让解码器直接出小图,清晰度按屏幕像素给足即可。
class _Bitmap extends StatelessWidget {
  const _Bitmap({required this.bytes, required this.size});

  final Uint8List bytes;
  final Size size;

  @override
  Widget build(BuildContext context) {
    final px = size.width * MediaQuery.devicePixelRatioOf(context);
    return Image.memory(
      bytes,
      fit: BoxFit.cover,
      gaplessPlayback: true,
      cacheWidth: px.isFinite ? math.max(1, px.round()) : 1,
    );
  }
}

/// 在跑的那一单:逐帧预览 + 外框进度环,与图库胶片条同款。
///
/// 预览帧没到的时候:这条消息出过图就垫着上一张(压暗,看得出不是结果),
/// 第一次出图才显斜纹。
class _Running extends ConsumerWidget {
  const _Running({
    super.key,
    required this.job,
    required this.maxW,
    this.under,
  });

  final GenJob job;
  final double maxW;

  /// 这条消息上一张出好的图。
  final ResultImage? under;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final size = _box(job.width, job.height, maxW);
    final preview = job.preview;
    final note = job.note;
    final last = under;
    final lastBytes = preview == null && last != null
        ? _bytesOf(ref, last)
        : null;
    final progress = job.progress;
    return SizedBox(
      width: size.width,
      height: size.height,
      child: GenProgressFrame(
        progress: progress,
        hasPreview: preview != null || lastBytes != null,
        radius: _radius,
        innerRadius: _radius - 1,
        inset: 1,
        strokeWidth: 2.5,
        trackColor: scheme.outlineVariant,
        progressColor: scheme.primary,
        // 排队位次、冷启动、限流倒计时 —— 这些只有文字说得清,进度环说不清
        overlay: note != null && note.isNotEmpty
            ? Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: .55),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    note,
                    style: context.texts.labelSmall!.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              )
            : null,
        child: preview != null
            ? Image.memory(preview, fit: BoxFit.cover, gaplessPlayback: true)
            : lastBytes != null
            ? Stack(
                fit: StackFit.expand,
                children: [
                  _Bitmap(bytes: lastBytes, size: size),
                  // 有准备进度(如拉 LoRA)时底图仍是上一张结果,轻压暗与新图区隔
                  if (progress != null)
                    ColoredBox(color: Colors.black.withValues(alpha: .25)),
                ],
              )
            : StripeThumb(width: size.width, height: size.height, radius: 0),
      ),
    );
  }
}

/// 图像模型在重新生成:没有逐帧预览也没有进度,走外框流光 + 斜向扫光。
/// 垫着上一张(压暗);上一张在图库里删了就是方框斜纹。
class _Drawing extends ConsumerWidget {
  const _Drawing({super.key, required this.maxW, this.under});

  final double maxW;
  final ResultImage? under;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final last = under;
    final (w, h) = last != null ? (last.width, last.height) : (1, 1);
    final size = _box(w, h, maxW);
    final lastBytes = last == null ? null : _bytesOf(ref, last);
    return SizedBox(
      width: size.width,
      height: size.height,
      child: GenProgressFrame(
        progress: null,
        hasPreview: lastBytes != null,
        radius: _radius,
        innerRadius: _radius - 1,
        inset: 1,
        strokeWidth: 2.5,
        trackColor: scheme.outlineVariant,
        progressColor: scheme.primary,
        child: lastBytes != null
            ? _Bitmap(bytes: lastBytes, size: size)
            : StripeThumb(width: size.width, height: size.height, radius: 0),
      ),
    );
  }
}

/// 图像模型没出成:原因原样写出来(审核拒、额度用完这些只有原话说得清),旁边一颗「重试」。
class _GenError extends ConsumerWidget {
  const _GenError({
    required this.msgId,
    required this.error,
    required this.below,
  });

  final String msgId;
  final String error;

  /// 挂在图框下面。
  final bool below;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    return Padding(
      padding: EdgeInsets.only(top: below ? 6 : 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Icon(Icons.error_outline, size: 16, color: scheme.error),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                error,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: context.texts.labelMedium!.copyWith(color: scheme.error),
              ),
            ),
          ),
          TextButton(
            onPressed: () =>
                ref.read(assistantProvider.notifier).generateImage(msgId),
            child: Text(context.l10n.retry),
          ),
        ],
      ),
    );
  }
}

/// 浮在图右下角的一颗圆按钮。
///
/// 摆图里而不是图下面:单独占一行太费地方,而它跟这张图是绑死的 —— 浮进去
/// 既省一行,也说清楚了「对的是这张」。底色带半透明,压在深色浅色图上都看得见。
/// 48 见方:它压在一整张可点的图上,点偏了就被带走(去图库或回创作页)。
class _ImageAction extends StatelessWidget {
  const _ImageAction({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Material(
      color: scheme.surface.withValues(alpha: .88),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        // 图本体点了会跳走,这颗要吃掉自己的点击,别顺着漏下去
        onTap: onTap,
        child: Tooltip(
          message: tooltip,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Icon(icon, size: 24, color: scheme.primary),
          ),
        ),
      ),
    );
  }
}

/// 点图回创作页填参数:iPad(窗口短边 ≥ 600,横竖屏都算)。手机,以及 iPad 分屏
/// 挤成手机宽时,点图还是切去图库看大图 —— 手机上创作页和大图不在一屏,填完看不见图。
bool tapFillsCreate(BuildContext context) =>
    MediaQuery.sizeOf(context).shortestSide >= 600;

/// 点开对话里的一张图。
///
/// iPad 上直接回创作页,把这张图的参数填进当前画布,提示条给撤销;图库也选中这张,
/// 横屏工作台右边那份画布就是它 —— 回去正好左边参数、右边这张图。
/// 没有参数快照的(图像模型出的)和手机上一样,切去图库看大图,放大、超分、存盘那些都在那边。
Future<void> openResult(
  BuildContext context,
  WidgetRef ref,
  ResultImage result,
) async {
  if (tapFillsCreate(context) && result.hasInput) {
    final input =
        result.input ??
        await ref
            .read(appStoresProvider)
            .gallery
            .readInput(
              result.id,
              presetFallback: ref.read(generateProvider).promptPresetId,
            );
    if (!context.mounted) return;
    if (input != null) {
      await _fillCreate(context, ref, result, input);
      return;
    }
  }
  ref.read(galleryProvider.notifier).select(result.id);
  ref.read(shellIndexProvider.notifier).revealGallery();
}

/// 参数填进当前画布、跳创作页。种子跟读图导入同一个开关,没开就不动。
Future<void> _fillCreate(
  BuildContext context,
  WidgetRef ref,
  ResultImage result,
  GenerateState input,
) async {
  final prefs = await ref.read(importPrefsProvider.future);
  final modules = await ref.read(genModulesProvider.future);
  if (!context.mounted) return;
  final before = ref.read(generateProvider);
  final canvasId = ref.read(canvasWorkspaceProvider).activeId;
  final canvases = ref.read(canvasWorkspaceProvider.notifier);
  ref
      .read(generateProvider.notifier)
      .reuseInput(
        input,
        modules,
        seed: prefs.useSeed ? '${result.seed}' : null,
      );
  ref.read(galleryProvider.notifier).select(result.id);
  Haptics.selection();
  hintSnack(
    context,
    context.l10n.importedToCreate,
    icon: Icons.download_done,
    actionLabel: context.l10n.undo,
    onAction: () => canvases.undoWrite(before, canvasId),
  );
  ref.read(shellIndexProvider.notifier).select(kTabCreate);
}

/// 把这张图加进输入框的附图,接着改或者拿去问。满了说一句。
Future<void> quoteResult(
  BuildContext context,
  WidgetRef ref,
  ResultImage result,
) async {
  final bytes =
      result.bytes ??
      await ref.read(appStoresProvider).gallery.readImage(result.id);
  if (bytes == null || !context.mounted) return;
  final added = ref.read(draftImagesProvider.notifier).add([
    PickedImage('image', bytes),
  ]);
  if (added > 0) {
    Haptics.selection();
  } else {
    hintSnack(
      context,
      context.l10n.imagesMax(kMaxAttach),
      icon: Icons.image_outlined,
    );
  }
}

/// 「引用」:把这张图加进输入框的附图。
class _QuoteButton extends ConsumerWidget {
  const _QuoteButton({required this.result});

  final ResultImage result;

  @override
  Widget build(BuildContext context, WidgetRef ref) => _ImageAction(
    icon: Icons.format_quote,
    tooltip: context.l10n.quoteImage,
    onTap: () => quoteResult(context, ref, result),
  );
}

/// 「重新生成」:图像模型出的再调一次图像模型,NAI 的照这条提议再出一张。
/// [compact] 是网格下面那一颗:不浮在图上,只是一个小文字按钮。
class _AgainButton extends ConsumerWidget {
  const _AgainButton({
    required this.msgId,
    this.imageGen = false,
    this.compact = false,
  });

  final String msgId;
  final bool imageGen;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final n = ref.read(assistantProvider.notifier);
    void again() => imageGen ? n.generateImage(msgId) : n.generateFrom(msgId);
    if (compact) {
      return TextButton.icon(
        onPressed: () {
          Haptics.selection();
          again();
        },
        icon: const Icon(Icons.refresh, size: 16),
        label: Text(context.l10n.regenerate),
        style: TextButton.styleFrom(
          minimumSize: const Size(0, 32),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.compact,
          textStyle: context.texts.labelMedium,
        ),
      );
    }
    return _ImageAction(
      icon: Icons.refresh,
      tooltip: context.l10n.regenerate,
      onTap: again,
    );
  }
}
