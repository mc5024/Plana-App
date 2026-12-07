import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';

import '../../../core/ui/app_modals.dart';
import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/ui/labeled_dropdown.dart';
import '../../../core/ui/param_help.dart';
import '../../generate/generate_state.dart';
import '../../generate/gen_modules.dart';
import '../../generate/canvas_state.dart';
import '../../generate/generation_controller.dart';
import '../../generate/models.dart';
import '../../generate/cost.dart' show estimateInpaintCost;
import '../../generate/widgets/common.dart'
    show ParamSlider, hintSnack, sharedAxisRoute;
import '../../import/import_panel.dart';
import '../../inpaint/inpaint_overlay.dart';
import '../../shell/shell_state.dart';
import '../../../core/net/anlas_provider.dart';
import '../../../core/store/app_stores.dart';
import '../../../core/store/storage_stats.dart' show fmtBytes;
import '../../../core/util/haptics.dart';
import '../../../core/util/image_ops.dart';
import '../../../core/util/image_scramble.dart';
import '../../../core/util/image_pick.dart';
import '../../../core/ui/fade_rise.dart';
import '../../../core/ui/press_scale.dart';
import '../gallery_state.dart';
import '../albums/album_state.dart';
import '../albums/album_ui.dart';
import '../models.dart';
import '../phone_gallery_save.dart';
import '../save_pipeline.dart';
import '../save_settings.dart';
import '../upscale_local.dart';
import '../upscale_model.dart';
import '../upscale_model_store.dart';
import 'save_sheet.dart';
import '../result_detail_page.dart';
import '../../../l10n/l10n.dart';
import '../../../core/ui/expressive/button_group.dart';
import '../../../core/ui/expressive/pressed_builder.dart';
import '../../../core/ui/expressive/wavy_progress.dart';

/// 持久大图层:有字节 → `Image.memory`(gaplessPlayback);否则画一个目标尺寸的空画框。
/// 生成/查看全程复用同一个 Image widget,借 gaplessPlayback 桥接逐帧预览与终图,消除切换闪烁。
///
/// 占位**不再用斜纹 CustomPaint**:斜纹是平行四边形路径,右端会伸出画布 size.height
/// 那么远,而 CustomPaint 默认不裁剪 —— 在 PageView 里横滑时整条纹直接糊到隔壁页上。
/// 现在这版只有 ColoredBox + Container,画不出界。
class GalleryImageLayer extends StatelessWidget {
  const GalleryImageLayer({
    super.key,
    required this.bytes,
    required this.width,
    required this.height,
  });

  final Uint8List? bytes;
  final int width;
  final int height;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    // 浮卡样式跟页面底色
    final bg = context.skin.float
        ? scheme.surface
        : scheme.surfaceContainerHigh;
    if (bytes != null) {
      return ColoredBox(
        color: bg,
        child: Center(
          child: Image.memory(
            bytes!,
            fit: BoxFit.contain,
            gaplessPlayback: true,
          ),
        ),
      );
    }
    // 空画框按目标宽高比撑到最大,落点与出图后 BoxFit.contain 的位置一致 ——
    // 图一到就在原地替换,不会跳位。尺寸未知(width/height 为 0)时只留底色。
    return ColoredBox(
      color: bg,
      child: (width > 0 && height > 0)
          ? Padding(
              padding: const EdgeInsets.all(28),
              child: Center(
                child: AspectRatio(
                  aspectRatio: width / height,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(
                        alpha: .55,
                      ),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: scheme.outlineVariant.withValues(alpha: .8),
                      ),
                    ),
                    child: Center(
                      child: Text(
                        '$width × $height',
                        style: mono(
                          context,
                          size: 20,
                          weight: FontWeight.w600,
                          color: scheme.onSurfaceVariant.withValues(alpha: .55),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            )
          : null,
    );
  }
}

/// 结果操作层:右侧竖排操作轨 + 左下新图保存相册入口。
class ResultChrome extends StatelessWidget {
  const ResultChrome({super.key, required this.result});

  final ResultImage result;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        Positioned(right: 12, bottom: 4, child: _ActionRail(result: result)),
        const Positioned(left: 12, bottom: 4, child: _SaveAlbumChip()),
      ],
    );
  }
}

/// 横屏平板的结果工具栏。作为画布下方的独立布局区域使用，不覆盖图片。
class TabletResultToolbar extends StatelessWidget {
  const TabletResultToolbar({super.key, required this.result});

  final ResultImage result;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      key: const ValueKey('tablet-result-toolbar'),
      width: double.infinity,
      constraints: const BoxConstraints(minHeight: 82),
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(top: BorderSide(color: scheme.outlineVariant)),
      ),
      child: Row(
        key: const ValueKey('tablet-result-toolbar-content'),
        children: [
          KeyedSubtree(
            key: const ValueKey('tablet-result-toolbar-seed'),
            child: _SeedChip(seed: result.seed),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              reverse: true,
              child: KeyedSubtree(
                key: const ValueKey('tablet-result-toolbar-actions'),
                child: _ActionRail(result: result, horizontal: true),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 浮动进度胶囊(浅色)。入场/离场的渐显渐隐由外层 AnimatedSwitcher 负责,这里只画静态样子。
///
/// 尾部那颗 × 取消**画布正跟随的这一条**(对齐 web:取消按钮长在状态条上)。
/// 早先试过把它做成胶片条任务卡右上角的小角标,22px 挤在 62px 高的缩略图上,
/// 和「点卡切换跟随」这个主手势离得太近 —— 想切图却取消掉一张的代价太大。
class ProgressPill extends StatelessWidget {
  const ProgressPill({super.key, required this.status, this.onCancel});

  final GenStatus status;
  final VoidCallback? onCancel;

  /// 胶囊上那行字:正在逐步出图 → `step/total`;其余(准备阶段、跑满之后的
  /// 收尾)→ 阶段文案,没有文案才退回「准备中」/「收尾中」。
  ///
  /// ⚠ 判据是 [GenStatus.sampling] 而不是「进度条有没有值」:准备阶段现在也
  /// 能借「拉 LoRA」的百分比画出条来,按有没有值判会在那几分钟里显示「0/0」。
  static String _label(GenStatus status) {
    if (status.sampling && status.step < status.total) {
      return '${status.step}/${status.total}';
    }
    return status.note ??
        (status.sampling ? l10nNow.finishing : l10nNow.preparing);
  }

  /// 胶囊那一套配套的数。**别单独动其中一个** —— 它们互相定死了:
  ///
  /// - [_h] 定圆角(`h/2`)和取消钮直径([_btn],上下各留 4)。
  /// - 右内衬要按 **× 的字形**算光学间距,不是按圆钮的外框:那 [_btn] 是点击
  ///   热区,静止时看不见,照它对齐的话右边会比左边紧 `(_btn-_icon)/2`。
  ///   [_padR] 就是把这段差补回去,让左右看起来一样宽。
  static const double _h = 38;
  static const double _pad = 16;
  static const double _btn = _h - 8;
  static const double _icon = 18;
  static const double _padR = _pad - (_btn - _icon) / 2;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final p = status.progress;
    return Container(
      height: _h,
      padding: EdgeInsets.only(
        left: _pad,
        right: onCancel == null ? _pad : _padR,
      ),
      decoration: BoxDecoration(
        color: scheme.surface.withValues(alpha: .95),
        borderRadius: BorderRadius.circular(_h / 2),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: .7)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: .18),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // M3 Expressive 波浪进度:出图这几十秒是全 app 最常盯着看的进度,
          // 已走的那段缓缓流动,一眼看得出「还在跑」。线宽仍是细的 4(原先 11
          // 粗时压过了旁边的读数),整体高 10,在 38 高的胶囊里居中。
          SizedBox(
            width: 108,
            child: WavyLinearProgressIndicator(
              value: p, // null = 准备中,走不确定动画
              trackColor: scheme.surfaceContainerHighest,
            ),
          ),
          const SizedBox(width: 10),
          Text(
            // 采样**跑满之后**还有一段(VAE 解码 / 存盘 / 跨境取图),那时
            // `36/36` 已经没有信息量了 —— 有阶段文案就换成文案,否则用户
            // 盯着一条满进度条不知道还在等什么。
            _label(status),
            // ⚠ 这行**会出现中文**(「加载模型」「取图中」「准备 LoRA」),
            // 所以不能走 mono():等宽字体里没有中文字,中文会掉到系统的 CJK
            // 回退上,和同一行里的等宽拉丁字母长得不像一家。
            // 最初这里只有纯数字,等宽没问题;接了阶段文案之后就不行了。
            // tabularFigures 留着 —— 数字仍然等宽,`9/36 → 10/36` 不会左右挤。
            // (web 同款教训,MainContent 那行注释里点名了这条。)
            style: context.texts.bodyMedium!.copyWith(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: scheme.onSurface,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          if (onCancel != null) ...[
            const SizedBox(width: 6),
            SizedBox(
              width: _btn,
              height: _btn,
              child: Material(
                color: Colors.transparent,
                shape: const CircleBorder(),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: onCancel,
                  child: Icon(
                    Icons.close_rounded,
                    size: _icon,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 「按住对比」正按着时要显示的**源图**字节;没按住为 null。
///
/// 提到 provider 是因为按钮在操作轨上、画面在图库画布上,两棵子树互不相干。
/// 只存本次按住的这一份,松手即清 —— 它是个瞬时姿态,不该活过这一次按压。
final compareBytesProvider = NotifierProvider<CompareBytesNotifier, Uint8List?>(
  CompareBytesNotifier.new,
);

class CompareBytesNotifier extends Notifier<Uint8List?> {
  @override
  Uint8List? build() => null;

  void show(Uint8List bytes) => state = bytes;
  void hide() => state = null;
}

/// 右侧操作轨的收合状态。
///
/// **提到 provider 而不是留在 widget 里**:切页、换图都会把画布那棵子树重建掉,
/// 局部 state 跟着没 —— 用户看到的就是「明明收起了,回来又自己展开」。
///
/// 同步读:PrefsStore 的内存表在 AppStores.open 时已经装满,所以这里没有
/// 「首帧还没读出来」那一档 —— 那正是放大面板记忆坏掉的成因,别再踩一遍。
final railCollapsedProvider = NotifierProvider<RailCollapsedNotifier, bool>(
  RailCollapsedNotifier.new,
);

class RailCollapsedNotifier extends Notifier<bool> {
  static const _key = 'gallery_rail_collapsed';

  @override
  bool build() {
    try {
      return ref.read(prefsStoreProvider).get(_key) == '1';
    } catch (_) {
      return false; // 没有 AppStores 的场合(测试)按摊开算
    }
  }

  Future<void> set(bool v) async {
    state = v;
    try {
      await ref.read(prefsStoreProvider).write(key: _key, value: v ? '1' : '0');
    } catch (_) {} // 写失败只影响下次恢复,不打扰这一次收合
  }
}

/// 手指还按在「对比」上没有?读盘是异步的,读完可能已经松手了。
final _holdingProvider = NotifierProvider<_HoldingNotifier, bool>(
  _HoldingNotifier.new,
);

class _HoldingNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  set on(bool v) => state = v;
}

class _ActionRail extends ConsumerStatefulWidget {
  const _ActionRail({required this.result, this.horizontal = false});

  final ResultImage result;
  final bool horizontal;

  @override
  ConsumerState<_ActionRail> createState() => _ActionRailState();
}

class _ActionRailState extends ConsumerState<_ActionRail> {
  ResultImage get result => widget.result;
  final Set<String> _savingIds = {};

  /// 收起 = 只留「重新生成」那一颗。四颗次要动作平时顺着右边缘占掉大半屏高,
  /// 挡的正好是竖图的主体;而看图的时候多半一颗都不用点。
  void _setCollapsed(bool v) {
    if (ref.read(railCollapsedProvider) == v) return;
    Haptics.selection();
    ref.read(railCollapsedProvider.notifier).set(v);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.horizontal) {
      final buttons = <Widget>[
        _RailButton(
          label: context.l10n.inpaint,
          icon: Icons.brush,
          compact: true,
          onTap: () => _inpaint(context, ref),
        ),
        _RailButton(
          label: context.l10n.upscale,
          icon: Icons.open_in_full,
          compact: true,
          onTap: () => _upscale(context, ref),
        ),
        _RailButton(
          label: result.saved ? context.l10n.savedLabel : context.l10n.save,
          icon: result.saved ? Icons.download_done : Icons.download,
          compact: true,
          onTap: () => _download(context, ref),
          onLongPress: () => _openSaveSheet(context, ref),
        ),
        _RailButton(
          label: context.l10n.importLabel,
          icon: Icons.input,
          compact: true,
          onTap: () => _import(context, ref),
        ),
        _RailButton(
          label: '详情',
          icon: Icons.info_outline,
          compact: true,
          onTap: () =>
              Navigator.of(context)
                  .push(sharedAxisRoute(ResultDetailPage(result: result))),
        ),
        _RailButton(
          label: '混淆',
          icon: Icons.shuffle_rounded,
          compact: true,
          onTap: () => _scramble(context, ref),
        ),
        if (result.inpaintFrom != null)
          _RailButton(
            label: context.l10n.compare,
            icon: Icons.compare,
            compact: true,
            onHold: (down) => _compare(context, ref, down),
            onTap: () {},
          ),
        _RailButton(
          label: context.l10n.regenerate,
          icon: Icons.refresh,
          primary: true,
          compact: true,
          onTap: () => _regenerate(context, ref),
        ),
      ];
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < buttons.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            buttons[i],
          ],
        ],
      );
    }

    final collapsed = ref.watch(railCollapsedProvider);
    return GestureDetector(
      // 竖向拖:上滑展开、下滑收起 —— 方向即语义,不用先找那颗小箭头在哪。
      // 只认速度不认位移:这条轨很窄,一路拖到底反而别扭,轻甩一下就该认。
      onVerticalDragEnd: (d) {
        final v = d.velocity.pixelsPerSecond.dy;
        if (v < -80) {
          _setCollapsed(false);
        } else if (v > 80) {
          _setCollapsed(true);
        }
      },
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          // 收起的只有这四颗;「重新生成」永远露着 —— 它是这一屏的主动作,
          // 藏起来就等于把最常点的那颗也一起收走了。
          ClipRect(
            child: AnimatedAlign(
              duration: Motion.medium,
              curve: Motion.standard,
              alignment: Alignment.bottomRight,
              heightFactor: collapsed ? 0 : 1,
              child: AnimatedOpacity(
                duration: Motion.fast,
                opacity: collapsed ? 0 : 1,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    _RailButton(
                      label: context.l10n.inpaint,
                      icon: Icons.brush,
                      onTap: () => _inpaint(context, ref),
                    ),
                    const SizedBox(height: 10),
                    _RailButton(
                      label: context.l10n.upscale,
                      icon: Icons.open_in_full,
                      onTap: () => _upscale(context, ref),
                    ),
                    const SizedBox(height: 10),
                    _RailButton(
                      label: result.saved
                          ? context.l10n.savedLabel
                          : context.l10n.save,
                      icon: result.saved ? Icons.download_done : Icons.download,
                      busy: _savingIds.contains(result.id),
                      onTap: () => _download(context, ref),
                      onLongPress: () => _openSaveSheet(context, ref),
                    ),
                    const SizedBox(height: 10),
                    _RailButton(
                      label: context.l10n.importLabel,
                      icon: Icons.input,
                      onTap: () => _import(context, ref),
                    ),
                    const SizedBox(height: 10),
                    _RailButton(
                      label: '详情',
                      icon: Icons.info_outline,
                      onTap: () => Navigator.of(
                        context,
                      ).push(sharedAxisRoute(ResultDetailPage(result: result))),
                    ),
                    const SizedBox(height: 10),
                    _RailButton(
                      label: '混淆',
                      icon: Icons.shuffle_rounded,
                      onTap: () => _scramble(context, ref),
                    ),
                    const SizedBox(height: 10),
                  ],
                ),
              ),
            ),
          ),
          _RailHandle(
            collapsed: collapsed,
            onTap: () => _setCollapsed(!collapsed),
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              // 只有重绘产物才有「之前」可看;源图被删了也不给(取不到字节)。
              if (result.inpaintFrom != null) ...[
                _RailButton(
                  label: context.l10n.compare,
                  icon: Icons.compare,
                  onHold: (down) => _compare(context, ref, down),
                  onTap: () {},
                ),
                const SizedBox(width: 10),
              ],
              _RailButton(
                label: context.l10n.regenerate,
                icon: Icons.refresh,
                primary: true,
                onTap: () => _regenerate(context, ref),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 按住看重绘前的原图,松手回到结果。
  ///
  /// 按下才去读盘:大多数时候没人按,提前读就是白占内存。读回来时可能已经松手了
  /// (`_holding` 那一道)—— 那时不该再把图糊上去。
  Future<void> _compare(BuildContext context, WidgetRef ref, bool down) async {
    final n = ref.read(compareBytesProvider.notifier);
    ref.read(_holdingProvider.notifier).on = down;
    if (!down) {
      n.hide();
      return;
    }
    final bytes = await _beforeBytes(ref);
    if (bytes == null || !context.mounted) return;
    // 先解码再上屏:直接 setState 的话第一帧还没解出来,画面会白闪一下。
    await precacheImage(MemoryImage(bytes), context);
    if (ref.read(_holdingProvider)) n.show(bytes);
  }

  /// 重绘前的样子:优先取参数快照里那份底图(局部是原图,扩图是白底垫大后的
  /// 画布),和成图同尺寸、逐像素对位;快照里没有再退回源图。
  Future<Uint8List?> _beforeBytes(WidgetRef ref) async {
    final job = (await _inputOf(ref))?.inpaint;
    final base = job?.paste?.original ?? job?.image;
    if (base != null) return base;
    final from = result.inpaintFrom;
    if (from == null) return null;
    return ref.read(appStoresProvider).gallery.readImage(from);
  }

  /// 字节:内存缓存优先,卸载/水合后按需读盘(读不到才是真无像素)。
  Future<Uint8List?> _bytesOf(WidgetRef ref) async =>
      result.bytes ??
      await ref.read(appStoresProvider).gallery.readImage(result.id);

  /// 参数快照:内存优先;盘上有(hasInput)则懒读,读失败/无快照为 null。
  /// 没记预设的老图按当前画布那一档(同当时出图时用的是当下选的档)。
  Future<GenerateState?> _inputOf(WidgetRef ref) async =>
      result.input ??
      (result.hasInput
          ? await ref
                .read(appStoresProvider)
                .gallery
                .readInput(
                  result.id,
                  presetFallback: ref.read(generateProvider).promptPresetId,
                )
          : null);

  /// 重绘一次只能有一条 —— 回贴信息(裁切框/原图)是随会话共享的,两条同时跑会串。
  ///
  /// 普通出图**不再拦**:并行之后「重新生成」「1.5× 重绘」只是往池子里再投一条,
  /// 排不排得下由池子的上限说了算。
  bool _blockWhileInpainting(BuildContext context, WidgetRef ref) {
    if (!ref.read(inpaintStatusProvider).busy) return false;
    hintSnack(
      context,
      context.l10n.inpaintInProgress,
      icon: Icons.hourglass_top,
    );
    return true;
  }

  /// 重绘:图库画布原地切入涂抹编辑面板(非路由页)。参数一律取创作页**当前**
  /// 状态(对齐 web `handleInpaintGenerate`:重绘用的是此刻编辑器里的提示词/
  /// 角色/vibe,不是这张图当初的快照)—— 想换个描述重画,改创作页就行,不必
  /// 先重新生成一张。这里只开面板、不传参数:参数由面板发车时现读,免得开着
  /// 面板去创作页改完步数切回来,价格和实际发送都还停在旧值。
  Future<void> _inpaint(BuildContext context, WidgetRef ref) async {
    if (_blockWhileInpainting(context, ref)) return;
    // 模型跟着创作页走,可能正停在 Anima / Krea:那两条 Modal 通道都没有 infill,
    // 让人涂完再报错太晚。面板发车前还有一道同样的拦截(期间可以切去换模型)。
    final model = ref.read(generateProvider).params.model;
    if (isModalModel(model)) {
      hintSnack(
        context,
        context.l10n.inpaintNeedNai(isKreaModel(model) ? 'Krea 2' : 'Anima'),
        icon: Icons.block,
      );
      return;
    }
    final bytes = await _bytesOf(ref);
    if (!context.mounted) return;
    if (bytes == null) {
      hintSnack(context, context.l10n.noPixelData, icon: Icons.error_outline);
      return;
    }
    ref
        .read(inpaintSessionProvider.notifier)
        .open(imageBytes: bytes, sourceId: result.id);
  }

  /// 放大:弹参数面板 → 按方式分发(本地 Core ML / NAI V5 / 图生图放大)→ 进度 → 入库。
  Future<void> _upscale(BuildContext context, WidgetRef ref) async {
    final bytes = await _bytesOf(ref);
    if (!context.mounted) return;
    if (bytes == null) {
      hintSnack(context, context.l10n.noPixelData, icon: Icons.error_outline);
      return;
    }
    final w = result.width, h = result.height;
    final naiV5Ok = naiV5UpscaleSupportsSize(w, h);
    final localOk = localUpscaleSupported;
    // 图生图放大取创作页当前画布(提示词、角色、参考图、采样参数、模型,
    // 隐藏模块剥掉),底图换成这张、去掉重绘任务。先清 inpaint 再 strip,
    // 避免画布原本挂着遮罩时误剥 V5 角色参考。倍率表按当前模型算。
    final redrawInput = stripHiddenModules(
      ref.read(generateProvider).copyWith(inpaint: null),
      ref.read(genModulesProvider).value ?? const GenModuleSettings(),
    );
    final curModel = redrawInput.params.model;
    final scales = isModalModel(curModel)
        ? const <EnhanceScale>[]
        : enhanceScaleOptions(w, h, curModel);
    // 不可用时把**原因**一起算出来:看不见的缺席最难查。
    final redrawWhy = isModalModel(curModel)
        ? context.l10n.redrawModelUnsupported(curModel)
        : scales.isEmpty
        ? context.l10n.redrawTooLarge(w, h)
        : null;

    // 1. 上次那套参数(不可用的方式/倍率就地回退,免得面板一开就是个死选项)。
    //
    // **await 而不是取 .value**:懒加载的 AsyncNotifier 首读期间 .value 是 null,
    // 那会把「还没读出来」当成「没存过」,于是本次会话第一次开面板永远是默认档
    // —— 用户看到的就是「上次选的没记住」。
    var init = const UpscaleSettings();
    try {
      init = await ref.read(upscaleSettingsProvider.future);
    } catch (_) {} // 读不出来就用默认档,不挡这一次放大
    if ((init.method == UpscaleMethod.local && !localOk) ||
        (init.method == UpscaleMethod.naiV5 && !naiV5Ok) ||
        (init.method == UpscaleMethod.redraw && redrawWhy != null)) {
      // 几条路互为兜底:哪条能用就落哪条,别把面板开成一个死选项
      init = init.copyWith(
        method: localOk
            ? UpscaleMethod.local
            : naiV5Ok
            ? UpscaleMethod.naiV5
            : UpscaleMethod.redraw,
      );
    }
    // 4× 太大的图落回 2×(2× 也装不下时面板里会说为什么)
    if (!localUpscaleFits(w, h, init.localScale)) {
      init = init.copyWith(localScale: 2);
    }
    if (!context.mounted) return;
    if (!scales.contains(init.enhanceScale) && scales.isNotEmpty) {
      init = init.copyWith(enhanceScale: scales.first);
    }

    final picked = await showAppSheet<_UpscalePick>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _UpscalePanel(
        init: init,
        localEnabled: localOk,
        naiV5Enabled: naiV5Ok,
        redrawWhy: redrawWhy,
        redrawScales: scales,
        redrawInput: redrawInput,
        width: w,
        height: h,
      ),
    );
    if (picked == null || !context.mounted) return;
    final galleryTarget = ref.read(gallerySaveTargetProvider);
    final galleryRevision = ref
        .read(galleryProvider.notifier)
        .selectionRevision;
    // 外部图没有「图生图放大」这条路(见面板的 _method);参数照样记下
    final ext = picked.external;
    await ref.read(upscaleSettingsProvider.notifier).set(picked.settings);
    if (!context.mounted) return;
    final method = picked.method;

    // 图生图放大:存进创作页
    if (method == UpscaleMethod.redraw) {
      _saveRedraw(context, ref, bytes, picked.settings);
      return;
    }

    // 2. 投进出图任务池,和重绘放大一样接管画布。
    // 沿用原图 seed / 输入参数(快照懒读补齐);外部图没有这两样
    final gallery = ref.read(galleryProvider.notifier);
    final seed = ext == null ? result.seed : 0;
    final input = ext == null ? await _inputOf(ref) : null;
    if (!context.mounted) return;
    final local = method == UpscaleMethod.local
        ? (model: picked.settings.localModel, scale: picked.settings.localScale)
        : null;
    unawaited(
      ref
          .read(generationProvider.notifier)
          .upscale(
            source: ext?.bytes ?? bytes,
            width: ext?.width ?? w,
            height: ext?.height ?? h,
            galleryTarget: galleryTarget,
            seed: seed,
            input: input,
            canSelect: () => gallery.selectionRevision == galleryRevision,
            local: local,
          ),
    );
    final sw = ext?.width ?? w, sh = ext?.height ?? h;
    if (local != null) {
      final t = localUpscaleTargetSize(sw, sh, local.scale);
      hintSnack(
        context,
        context.l10n.localUpscaleStart(local.model.label, t.w, t.h),
        icon: Icons.auto_awesome,
      );
      return;
    }
    final target = naiV5UpscaleTargetSize(sw, sh);
    hintSnack(
      context,
      context.l10n.upscaleStart(target.w, target.h),
      icon: Icons.blur_on,
    );
  }

  /// 图生图放大:像重绘一样存进当前画布(图生图卡的放大形态),跳创作页,
  /// 发车交给主生成按钮。存入顶掉原有底图 / 遮罩,提示条给撤销。
  void _saveRedraw(
    BuildContext context,
    WidgetRef ref,
    Uint8List bytes,
    UpscaleSettings cfg,
  ) {
    final before = ref.read(generateProvider);
    final canvasId = ref.read(canvasWorkspaceProvider).activeId;
    final canvases = ref.read(canvasWorkspaceProvider.notifier);
    ref
        .read(generateProvider.notifier)
        .setImg2ImgUpscale(
          image: bytes,
          srcW: result.width,
          srcH: result.height,
          scale: cfg.enhanceScale,
          strength: cfg.strength,
          noise: cfg.noise,
        );
    Haptics.medium();
    hintSnack(
      context,
      context.l10n.savedToImg2ImgUpscale,
      icon: Icons.auto_fix_high,
      actionLabel: context.l10n.undo,
      onAction: () => canvases.undoWrite(before, canvasId),
    );
    ref.read(shellIndexProvider.notifier).select(kTabCreate);
  }

  /// 导入:当前图送进导入面板(解析内嵌元数据 / 用作参考),与创作页入口同一面板。
  Future<void> _import(BuildContext context, WidgetRef ref) async {
    final bytes = await _bytesOf(ref);
    if (!context.mounted) return;
    if (bytes == null) {
      hintSnack(
        context,
        context.l10n.imageNotReady,
        icon: Icons.hourglass_empty,
      );
      return;
    }
    unawaited(
      Navigator.of(context).push(
        sharedAxisRoute(
          ImportImagePanel(
            bytes: bytes,
            fileName: 'plana_${result.seed}.png',
            displayName: 'plana_${result.seed}',
          ),
        ),
      ),
    );
  }

  Future<void> _scramble(BuildContext context, WidgetRef ref) async {
    final bytes = await _bytesOf(ref);
    if (!context.mounted) return;
    if (bytes == null) {
      hintSnack(context, '图片尚未就绪', icon: Icons.hourglass_empty);
      return;
    }
    final offset = pngPkgOffsetForPercent(result.width * result.height, 62);
    try {
      final output = await transformPngPkgImage(
        bytes,
        offset: offset,
        decrypt: false,
      );
      if (!context.mounted) return;
      final input = await _inputOf(ref);
      if (!context.mounted) return;
      ref
          .read(galleryProvider.notifier)
          .addResult(
            bytes: output,
            width: result.width,
            height: result.height,
            seed: result.seed,
            input: input,
          );
      hintSnack(context, '图片已混淆 · 黄金分割偏移 $offset', icon: Icons.shuffle_rounded);
    } catch (_) {
      if (context.mounted) {
        hintSnack(context, '图片混淆失败', icon: Icons.error_outline);
      }
    }
  }

  /// 点按保存:按默认保存设置处理后存相册(gal;Android 10+ 免权限走 MediaStore)。
  Future<void> _download(BuildContext context, WidgetRef ref) async {
    final target = result;
    if (_savingIds.contains(target.id)) return;
    setState(() => _savingIds.add(target.id));
    try {
      final bytes =
          target.bytes ??
          await ref.read(appStoresProvider).gallery.readImage(target.id);
      if (!context.mounted || bytes == null) return;
      final ok = await Gal.hasAccess() || await Gal.requestAccess();
      if (!ok) {
        if (context.mounted) {
          hintSnack(
            context,
            context.l10n.noPhotoPermission,
            icon: Icons.error_outline,
          );
        }
        return;
      }
      final gallery = ref.read(galleryProvider.notifier);
      final settings = await ref.read(saveSettingsProvider.future);
      final out = await processForSave(bytes, settings);
      await saveProcessedImageToPhone(
        out,
        image: target,
        format: settings.format,
      );
      gallery.markSaved([target.id]);
      if (context.mounted) {
        hintSnack(
          context,
          context.l10n.savedToPhotos1,
          icon: Icons.check_circle_outline,
        );
      }
    } on GalException catch (_) {
      if (context.mounted) {
        hintSnack(context, context.l10n.saveFailed, icon: Icons.error_outline);
      }
    } catch (e) {
      if (context.mounted) {
        hintSnack(
          context,
          context.l10n.saveFailedSpace('$e'),
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) setState(() => _savingIds.remove(target.id));
    }
  }

  /// 长按保存:进保存设置面板(格式/质量/元数据/预估大小,单次或设为默认)。
  Future<void> _openSaveSheet(BuildContext context, WidgetRef ref) async {
    final bytes = await _bytesOf(ref);
    if (!context.mounted) return;
    if (bytes == null) {
      hintSnack(
        context,
        context.l10n.imageNotReady,
        icon: Icons.hourglass_empty,
      );
      return;
    }
    await showSaveSheet(context, bytes: bytes, image: result);
  }

  /// 按本图参数、换随机种子出一张新图(不改用户当前编辑器状态)。
  Future<void> _regenerate(BuildContext context, WidgetRef ref) async {
    final input = await _inputOf(ref);
    if (!context.mounted) return;
    if (input == null) {
      hintSnack(
        context,
        context.l10n.regenNoSnapshot,
        icon: Icons.error_outline,
      );
      return;
    }
    unawaited(
      ref
          .read(generationProvider.notifier)
          .generate(
            using: input.copyWith(params: input.params.copyWith(seed: '')),
          ),
    );
  }
}

/// 收起/展开的把手。跟动作按钮同一套质感(实色 + 投影),做成横药丸而不是圆 ——
/// 一眼看得出它是这条轨上的控件、又不会被当成第五个动作。
///
/// 箭头指向**按下去会发生什么**(收起时朝上=还能展开,展开时朝下=可以收起)。
/// 拖动本来就能开合,但看不见的手势等于不存在 —— 这颗是那条手势的说明书,
/// 顺带自己也能点。不配文字标签:一个箭头已经说完了,再挂两个字反而与下面
/// 那排动作标签抢读。
class _RailHandle extends StatelessWidget {
  const _RailHandle({required this.collapsed, required this.onTap});

  final bool collapsed;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final radius = BorderRadius.circular(14);
    return Material(
      color: _railFill(context),
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: _railEdge(context),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          width: 48,
          height: 28,
          child: AnimatedRotation(
            duration: Motion.medium,
            curve: Motion.standard,
            turns: collapsed ? 0 : .5,
            child: Icon(
              Icons.keyboard_arrow_up_rounded,
              size: 22,
              color: scheme.onSurface,
            ),
          ),
        ),
      ),
    );
  }
}

/// 「保存到」胶囊的底色与细描边。浮卡样式是实底白、不画描边,发丝边由 [Lifted] 给。
Color _glass(BuildContext context) => context.skin.float
    ? context.scheme.surfaceContainerLow
    : context.scheme.surface.withValues(alpha: .84);
BorderSide _glassEdge(BuildContext context) => context.skin.float
    ? BorderSide.none
    : BorderSide(color: context.scheme.outlineVariant.withValues(alpha: .5));

/// 右侧操作轨的半透明底与细描边,各主题一致(浮卡样式也不换实底)。
Color _railFill(BuildContext context) =>
    context.scheme.surface.withValues(alpha: .84);
BorderSide _railEdge(BuildContext context) =>
    BorderSide(color: context.scheme.outlineVariant.withValues(alpha: .5));

class _RailButton extends StatelessWidget {
  const _RailButton({
    required this.label,
    required this.icon,
    required this.onTap,
    this.onLongPress,
    this.onHold,
    this.primary = false,
    this.compact = false,
    this.busy = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  /// 按住/松手(true = 按下)。给「对比」这种按着才生效的用。
  final void Function(bool down)? onHold;
  final bool primary;
  final bool compact;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final double d = compact ? 48 : (primary ? 58 : 48);
    // 次要按钮是半透明底 + 细描边;不给阴影 —— 半透明底会把底下的阴影透出来,
    // 发脏。主按钮照旧实心。
    final Color iconColor = primary ? scheme.onPrimary : scheme.onSurface;
    // M3 Expressive:主按钮是圆角方块的 FAB 形;次要按钮平时是圆,按下收成
    // 圆角方块。形状走快速空间弹簧,松手略过头再落定。
    final rest = primary ? d * .3 : d / 2;
    final down = primary ? d * .2 : d * .3;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        PressedBuilder(
          builder: (context, pressed) => SpringRadius(
            radius: pressed ? down : rest,
            max: d / 2,
            builder: (context, r, child) => Material(
              color: primary ? scheme.primary : _railFill(context),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(r),
                side: primary ? BorderSide.none : _railEdge(context),
              ),
              elevation: primary ? 3 : 0,
              shadowColor: scheme.shadow,
              clipBehavior: Clip.antiAlias,
              // 形状已经由弹簧逐帧给出,别让 Material 再补一层插值
              animationDuration: Duration.zero,
              child: child,
            ),
            child: InkWell(
              onTap: busy ? null : onTap,
              onLongPress: busy ? null : onLongPress,
              // 按住类动作走 highlight 回调:onTapDown/Up 收不到「手指划走」,
              // 划出去之后图就一直糊在那儿了。
              onHighlightChanged: onHold,
              child: SizedBox(
                width: d,
                height: d,
                child: busy
                    ? Center(
                        child: SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: iconColor,
                          ),
                        ),
                      )
                    : Icon(
                        icon,
                        size: compact ? 22 : (primary ? 27 : 22),
                        color: iconColor,
                      ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 4),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
          decoration: BoxDecoration(
            color: _railFill(context),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 10,
              height: 1.1,
              fontWeight: FontWeight.w600,
              color: scheme.onSurface,
            ),
          ),
        ),
      ],
    );
  }
}

/// 种子芯片:点一下把这张图的种子同步到高级设置并复制(平板工具栏用)。
class _SeedChip extends ConsumerWidget {
  const _SeedChip({required this.seed});

  final int seed;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    return Material(
      color: scheme.surfaceContainerHighest,
      elevation: 1.5,
      shadowColor: scheme.shadow,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () async {
          ref
              .read(generateProvider.notifier)
              .applyImportedSettings(seed: '$seed');
          await Clipboard.setData(ClipboardData(text: '$seed'));
          if (!context.mounted) return;
          hintSnack(context, '已同步种子 $seed 到高级设置', icon: Icons.check);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.grain, size: 16, color: scheme.onSurfaceVariant),
              const SizedBox(width: 7),
              Text('$seed', style: mono(context, size: 13)),
            ],
          ),
        ),
      ),
    );
  }
}

class _SaveAlbumChip extends ConsumerWidget {
  const _SaveAlbumChip();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final target = ref.watch(gallerySaveTargetProvider).albumId;
    final name = ref.watch(albumsProvider).name(target);
    return Lifted(
      radius: BorderRadius.circular(20),
      child: Material(
        color: _glass(context),
        shape: StadiumBorder(side: _glassEdge(context)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => showGallerySaveAlbumPicker(context),
          // 13 号粗体、17 的图标:压在图上看得清,又不抢右侧操作轨。
          child: Padding(
            padding: const EdgeInsets.fromLTRB(11, 7, 7, 7),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.photo_album_outlined,
                  size: 17,
                  color: scheme.onSurface,
                ),
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 160),
                  child: Text(
                    context.l10n.saveToNamed(name),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.texts.labelLarge?.copyWith(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  Icons.keyboard_arrow_down,
                  size: 17,
                  color: scheme.onSurface,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 放大面板。三条支路各自成段,底部一条全宽 CTA(结果尺寸 + 预估点数)——
/// 与重绘面板同一套「先把参数调好、再按一次开始」的手感,而不是点卡片就走。
///
///  - **本地超分**(仅 iOS):waifu2x / Real-CUGAN / Real-ESRGAN 在神经网络引擎上跑,
///    只放大像素、免费。选模型 + 2× / 4×。
///  - **NAI 超分**:V5 扩散超分,固定 2×,按源图像素扣点。
///  - **图生图放大**:以更高分辨率重新生成,画面会变。选倍率 + Magnitude 档,
///    强度/噪声两个滑杆可继续微调。(信息结构对齐 web `MobileUpscaleSheet`)
///
/// 标题栏「导入图片」换成手机里的外部图,此时没有图生图放大。
class _UpscalePanel extends ConsumerStatefulWidget {
  const _UpscalePanel({
    required this.init,
    required this.localEnabled,
    required this.naiV5Enabled,
    required this.redrawWhy,
    required this.redrawScales,
    required this.redrawInput,
    required this.width,
    required this.height,
  });

  final UpscaleSettings init;

  /// 本机能跑本地超分(iOS)。
  final bool localEnabled;
  final bool naiV5Enabled;

  /// 图生图那条支路不可用的原因;null = 可用。
  final String? redrawWhy;

  final List<EnhanceScale> redrawScales;

  /// 当前画布(底图待换成这张)—— 图生图放大走它,点数也按它估。
  final GenerateState redrawInput;

  final int width;
  final int height;

  @override
  ConsumerState<_UpscalePanel> createState() => _UpscalePanelState();
}

/// 放大面板里导入的外部图(原始字节,发送前才转 PNG)。
class _ExternalImage {
  const _ExternalImage(this.name, this.bytes, this.width, this.height);

  final String name;
  final Uint8List bytes;
  final int width;
  final int height;
}

/// 面板的确认结果:[method] 是实际要走的那条(外部图会把「图生图放大」换掉),
/// [external] 非空 = 放大导入的外部图。
typedef _UpscalePick = ({
  UpscaleSettings settings,
  UpscaleMethod method,
  _ExternalImage? external,
});

class _UpscalePanelState extends ConsumerState<_UpscalePanel> {
  late UpscaleSettings _s = widget.init;

  _ExternalImage? _ext;
  bool _importing = false;

  int get _w => _ext?.width ?? widget.width;
  int get _h => _ext?.height ?? widget.height;

  /// 实际走的那条。外部图没有图生图放大(那条是拿这张图的参数重画),落到超分。
  UpscaleMethod get _method {
    final m = _s.method;
    if (_ext == null || m != UpscaleMethod.redraw) return m;
    return widget.localEnabled ? UpscaleMethod.local : UpscaleMethod.naiV5;
  }

  /// NAI V5 超分只卡源图像素;尺寸不合格时整条不可选。
  bool get _upscaleOk =>
      _ext == null ? widget.naiV5Enabled : naiV5UpscaleSupportsSize(_w, _h);

  bool get _isRedraw => _method == UpscaleMethod.redraw;
  bool get _isLocal => _method == UpscaleMethod.local;

  /// 本地超分当前这档结果装不装得下。
  bool get _localFits => localUpscaleFits(_w, _h, _s.localScale);

  Future<void> _importImage() async {
    final file = await pickImageFile(context);
    if (file == null || !mounted) return;
    setState(() => _importing = true);
    try {
      final (w, h) = await decodeImageSize(file.bytes);
      if (!mounted) return;
      setState(() => _ext = _ExternalImage(file.baseName, file.bytes, w, h));
    } catch (_) {
      if (mounted) {
        hintSnack(
          context,
          context.l10n.cantReadImage,
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  /// [remember] = 顺手落盘。
  ///
  /// **不等确认**:只有点了 CTA 才存的话,开面板改一下再退出去等于没选过 ——
  /// 下次开又回上上次那档,用户看到的就是「没记住」。离散选择(方式 / 倍率 /
  /// 幅度档)都立刻存;两个滑杆变化太密,留给确认时跟着 picked 一起存。
  void _set(UpscaleSettings next, {bool remember = false}) {
    setState(() => _s = next);
    if (remember) {
      unawaited(ref.read(upscaleSettingsProvider.notifier).set(next));
    }
  }

  void _setMethod(UpscaleMethod m) =>
      _set(_s.copyWith(method: m), remember: true);

  /// 结果尺寸 —— 三条路三种算法,别互相套用(见各自函数的注释)。
  ({int w, int h}) get _target {
    final w = _w, h = _h;
    return switch (_method) {
      UpscaleMethod.local => localUpscaleTargetSize(w, h, _s.localScale),
      UpscaleMethod.redraw => enhanceTargetSize(w, h, _s.enhanceScale),
      UpscaleMethod.naiV5 => naiV5UpscaleTargetSize(w, h),
    };
  }

  /// 预估点数;null = 这条路当前给不出结果(CTA 禁用)。
  ///
  /// 两条路两种算法:V5 扩散按**源图**像素查表;图生图放大走生成公式
  /// (按**结果**尺寸 + 强度折算)。
  int? get _cost => switch (_method) {
    UpscaleMethod.local => _localFits ? 0 : null,
    UpscaleMethod.naiV5 => naiV5UpscalePrice(_w, _h),
    UpscaleMethod.redraw => _redrawCost(),
  };

  /// 图生图放大的点数。借 [estimateInpaintCost] —— 它就是「同一套生成公式,
  /// 但像素按发送尺寸算、再按强度折算」,正好是重绘放大要的那个口径;
  /// 画布里的 Vibe / 角色参考附加费也照收(那些确实会跟着一起发出去)。
  int? _redrawCost() {
    final t = _target;
    return estimateInpaintCost(
      widget.redrawInput,
      isOpus: ref.read(anlasProvider).value?.isOpus ?? false,
      sendW: t.w,
      sendH: t.h,
      strength: _s.strength,
      v5Charged: ref.read(v5ChargedProvider),
      inpaint: false,
    );
  }

  /// 超分那一句话说明(含价钱);尺寸不受理时说清为什么。
  String get _upscaleNote => _upscaleOk
      ? context.l10n.upscaleNote(naiV5UpscalePrice(_w, _h) ?? 0)
      : context.l10n.upscaleTooLarge(_w, _h);

  /// 当前倍率档在干什么。Max 档的尺寸是服务端定的,这里只能给估值。
  String get _scaleNote => switch (_s.enhanceScale) {
    EnhanceScale.x1 => context.l10n.scaleNoteX1,
    EnhanceScale.max => context.l10n.scaleNoteMax,
    final s => context.l10n.scaleNoteScale(s.label),
  };

  /// Max 档为什么没出现。**看不见的缺席最难查** —— 两个条件各有各的说法,
  /// 不写出来用户只会以为功能坏了。都满足时返回 null(那时它就在列表里)。
  String? get _maxMissingWhy {
    if (widget.redrawScales.contains(EnhanceScale.max)) return null;
    final model = widget.redrawInput.params.model;
    if (!isNai5Model(model)) {
      return context.l10n.maxOnlyV5(modelName(model));
    }
    // 官方阈值:源图像素要小于 0.8×上限才提供 Max
    return context.l10n.maxTooLarge(widget.width, widget.height);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final t = _target;
    final cost = _cost;
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 抓手由 BottomSheetTheme(showDragHandle: true)统一提供,这里不再自画。
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 8, 6),
            child: SizedBox(
              height: 36,
              child: Row(
                children: [
                  Icon(
                    Icons.photo_size_select_large,
                    size: 20,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    context.l10n.upscale,
                    style: context.texts.titleMedium!.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '$_w×$_h',
                    style: mono(
                      context,
                      size: 11,
                    ).copyWith(color: scheme.outline),
                  ),
                  const Spacer(),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 40),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                    ),
                    onPressed: _importing ? null : _importImage,
                    icon: const Icon(
                      Icons.add_photo_alternate_outlined,
                      size: 18,
                    ),
                    label: Text(context.l10n.importImage),
                  ),
                ],
              ),
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_ext case final ext?) ...[
                    _externalRow(scheme, ext),
                    const SizedBox(height: 10),
                  ],
                  ..._methodPicker(scheme),
                  _body(scheme),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: _cta(scheme, t, cost),
          ),
        ],
      ),
    );
  }

  /// 导入的外部图:缩略图 + 文件名 + 取消(回到图库这张图)。
  Widget _externalRow(ColorScheme scheme, _ExternalImage ext) {
    const d = 44.0;
    final px = (d * MediaQuery.devicePixelRatioOf(context)).round();
    return Row(
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Image.memory(
            ext.bytes,
            width: d,
            height: d,
            fit: BoxFit.cover,
            // 按短边解码到缩略图尺寸,手机原图不整张解
            cacheWidth: ext.width <= ext.height ? px : null,
            cacheHeight: ext.width > ext.height ? px : null,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            ext.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: context.texts.bodyMedium!.copyWith(color: scheme.onSurface),
          ),
        ),
        IconButton(
          onPressed: () => setState(() => _ext = null),
          icon: const Icon(Icons.close_rounded, size: 20),
          color: scheme.onSurfaceVariant,
          tooltip: context.l10n.cancel,
        ),
      ],
    );
  }

  /// 支路:本地超分 / NAI 超分 = 只放大像素;图生图放大 = 重新生成,画面会变。
  /// 外部图没有图生图放大;只剩一条可选时不摆分段钮。
  List<Widget> _methodPicker(ColorScheme scheme) {
    final segments = [
      if (widget.localEnabled)
        ButtonSegment(
          value: UpscaleMethod.local,
          label: Text(context.l10n.localUpscale),
        ),
      ButtonSegment(
        value: UpscaleMethod.naiV5,
        label: Text(context.l10n.naiUpscale),
        enabled: _upscaleOk,
      ),
      if (_ext == null)
        ButtonSegment(
          value: UpscaleMethod.redraw,
          label: Text(context.l10n.img2imgUpscale),
          enabled: widget.redrawWhy == null,
        ),
    ];
    return [
      if (segments.length > 1) ...[
        ButtonGroup<UpscaleMethod>(
          segments: segments,
          selected: {_method},
          showSelectedIcon: false,
          onSelectionChanged: (v) {
            Haptics.selection();
            _setMethod(v.first);
          },
        ),
        const SizedBox(height: 8),
      ],
      if (_ext == null && widget.redrawWhy != null) ...[
        _note(scheme, widget.redrawWhy!),
        const SizedBox(height: 10),
      ] else
        const SizedBox(height: 4),
    ];
  }

  /// 当前支路的参数区。换支路时旧的淡出、新的从下面轻轻浮上来,高度跟着弹簧
  /// 曲线伸缩 —— 三条支路内容高度差得多,硬切会整块面板跳一下。
  Widget _body(ColorScheme scheme) {
    final reduced = Motion.reduced(context);
    final children = switch (_method) {
      UpscaleMethod.local => _localSection(scheme),
      UpscaleMethod.naiV5 => _upscaleSection(scheme),
      UpscaleMethod.redraw => _redrawSection(scheme),
    };
    return AnimatedSize(
      duration: reduced ? Duration.zero : Motion.medium,
      curve: Motion.emphasized,
      alignment: Alignment.topCenter,
      child: AnimatedSwitcher(
        duration: Motion.fast,
        reverseDuration: Motion.quick,
        switchInCurve: Motion.emphasized,
        switchOutCurve: Motion.standard,
        transitionBuilder: FadeRise.transition(dy: .03),
        // 离场的那块不参与量高度(贴在顶上淡出),高度只跟新的走,AnimatedSize 才顺
        layoutBuilder: (current, previous) => Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.topCenter,
          children: [
            for (final p in previous)
              Positioned(left: 0, right: 0, top: 0, child: p),
            ?current,
          ],
        ),
        child: Column(
          key: ValueKey(_method),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }

  // ---- 本地超分支路:选模型 + 倍率 ----

  List<Widget> _localSection(ColorScheme scheme) {
    final installed =
        ref.watch(upscaleModelsInstalledProvider).value ?? const <String>{};
    final scale = _s.localScale;
    return [
      for (final m in LocalUpscaleModel.values) ...[
        _LocalModelTile(
          model: m,
          selected: _s.localModel == m,
          downloaded: installed.contains(m.fileFor(scale).id),
          downloadSize: m.fileFor(scale).bytes,
          onTap: () {
            if (_s.localModel == m) return;
            Haptics.selection();
            _set(_s.copyWith(localModel: m), remember: true);
          },
        ),
        const SizedBox(height: 8),
      ],
      const SizedBox(height: 2),
      Row(
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 2, right: 12),
            child: Text(
              context.l10n.scaleLabel,
              style: context.texts.labelLarge!.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(
            child: ButtonGroup<int>(
              segments: [
                for (final k in kLocalUpscaleScales)
                  ButtonSegment(
                    value: k,
                    label: Text('$k×'),
                    enabled: localUpscaleFits(_w, _h, k),
                  ),
              ],
              selected: {scale},
              showSelectedIcon: false,
              onSelectionChanged: (v) {
                Haptics.selection();
                _set(_s.copyWith(localScale: v.first), remember: true);
              },
            ),
          ),
        ],
      ),
      const SizedBox(height: 8),
      _note(scheme, _localNote(installed)),
    ];
  }

  /// 本地超分那几句说明:在哪跑、这档怎么来的、要不要先下模型、放不放得下。
  String _localNote(Set<String> installed) {
    final m = _s.localModel, scale = _s.localScale;
    final file = m.fileFor(scale);
    final t = localUpscaleTargetSize(_w, _h, scale);
    return [
      context.l10n.localUpscaleNote,
      ?m.note(scale),
      if (!installed.contains(file.id))
        context.l10n.upscaleModelFirstDownload(fmtBytes(file.bytes)),
      if (!_localFits) context.l10n.localUpscaleTooLarge(t.w, t.h),
    ].join(' · ');
  }

  // ---- NAI 超分支路:官方下线传统 4× 之后只剩 V5 一档,没什么可选的了 ----

  List<Widget> _upscaleSection(ColorScheme scheme) => [
    _note(scheme, _upscaleNote),
  ];

  // ---- 图生图放大支路:倍率与档位并成一行 ----

  List<Widget> _redrawSection(ColorScheme scheme) {
    final mag = _s.magnitudeIndex;
    return [
      // 两个都只有两三个选项,各占一整行太空 —— 并成一行两个下拉。
      Row(
        children: [
          Expanded(
            child: LabeledDropdown<EnhanceScale>(
              label: context.l10n.scaleLabel,
              value: _s.enhanceScale,
              items: [
                for (final s in widget.redrawScales) (value: s, text: s.label),
              ],
              onChanged: (v) =>
                  _set(_s.copyWith(enhanceScale: v), remember: true),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: LabeledDropdown<int>(
              label: context.l10n.magnitudeLabel,
              value: mag,
              items: [
                for (var i = 0; i < kMagnitudePresets.length; i++)
                  (
                    value: i,
                    text: context.l10n.magnitudeN(kMagnitudePresets[i].label),
                  ),
                // 两个滑杆微调过之后就不在任何一档上 —— 列一个占位项,
                // 否则 DropdownButton 的 value 不在 items 里会直接抛。
                if (mag < 0) (value: -1, text: context.l10n.sizeCustom),
              ],
              onChanged: (i) {
                if (i < 0) return;
                _set(
                  _s.copyWith(
                    strength: kMagnitudePresets[i].strength,
                    noise: kMagnitudePresets[i].noise,
                  ),
                  remember: true,
                );
              },
            ),
          ),
        ],
      ),
      const SizedBox(height: 8),
      _note(scheme, _scaleNote),
      if (_maxMissingWhy case final why?) ...[
        const SizedBox(height: 3),
        _note(scheme, why),
      ],
      const SizedBox(height: 6),
      ParamSlider(
        label: context.l10n.strengthStrength,
        help: Help.img2imgStrength,
        value: _s.strength,
        min: kStrengthMin,
        max: kStrengthMax,
        divisions: ((kStrengthMax - kStrengthMin) / 0.05).round(),
        valueText: _s.strength.toStringAsFixed(2),
        dense: true,
        onChanged: (v) => _set(_s.copyWith(strength: v)),
      ),
      ParamSlider(
        label: context.l10n.noiseNoise,
        help: Help.img2imgNoise,
        value: _s.noise,
        max: kNoiseMax,
        divisions: (kNoiseMax / 0.01).round(),
        valueText: _s.noise.toStringAsFixed(2),
        dense: true,
        onChanged: (v) => _set(_s.copyWith(noise: v)),
      ),
    ];
  }

  Widget _note(ColorScheme scheme, String text) => Padding(
    padding: const EdgeInsets.only(left: 2),
    child: Text(
      text,
      style: context.texts.labelSmall!.copyWith(color: scheme.outline),
    ),
  );

  /// 全宽 CTA:结果尺寸 + 点数胶囊,与创作页主按钮那颗同一套 —— 要扣点就是
  /// tertiaryContainer 的浅粉(角色计数、灵感「随机」徽章同款),
  /// 免费或算不出时才是中性半透明。
  Widget _cta(ColorScheme scheme, ({int w, int h}) t, int? cost) {
    final paid = cost != null && cost > 0;
    // 底色换了字色就得跟着换到配套那支;中性底那档才走按钮的 onPrimary。
    final fg = paid ? scheme.onTertiaryContainer : scheme.onPrimary;
    return FilledButton(
      style: FilledButton.styleFrom(
        minimumSize: const Size.fromHeight(46),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(23)),
      ),
      onPressed: cost == null || _importing
          ? null
          : () => Navigator.of(context).pop<_UpscalePick>((
              settings: _s.copyWith(method: _method),
              method: _method,
              external: _ext,
            )),
      // 整块等比缩,不让任何一段省略号 —— 窄屏 + 四位数点数时两边都装不下。
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _isRedraw
                  ? Icons.auto_fix_high
                  : _isLocal
                  ? Icons.auto_awesome
                  : Icons.photo_size_select_large,
              size: 18,
            ),
            const SizedBox(width: 7),
            Text(
              _isRedraw ? context.l10n.addToCreate : context.l10n.startUpscale,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
            ),
            const SizedBox(width: 8),
            Text(
              _isRedraw && _s.enhanceScale == EnhanceScale.max
                  ? '≈${t.w}×${t.h}'
                  : '${t.w}×${t.h}',
              style: mono(
                context,
                size: 11,
              ).copyWith(color: scheme.onPrimary.withValues(alpha: .75)),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: paid
                    ? scheme.tertiaryContainer
                    : scheme.onPrimary.withValues(alpha: .16),
                borderRadius: BorderRadius.circular(8),
              ),
              // 本地超分不花点数:胶囊写「免费」,别摆个 0 点让人以为要扣
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _isLocal ? Icons.bolt_rounded : Icons.toll,
                    size: 12,
                    color: fg,
                  ),
                  const SizedBox(width: 3),
                  Text(
                    _isLocal ? context.l10n.free : '${cost ?? '—'}',
                    style: _pill(fg),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  TextStyle _pill(Color fg) =>
      TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: fg);
}

/// 本地超分的一个模型:圆点 + 名字 + 一句脾气 + 右侧下载状态。选中时描边换主色、
/// 底色轻轻染上,圆点从中心弹出 —— 都是原地的小件变化,走 [Motion.fast]。
class _LocalModelTile extends StatelessWidget {
  const _LocalModelTile({
    required this.model,
    required this.selected,
    required this.downloaded,
    required this.downloadSize,
    required this.onTap,
  });

  final LocalUpscaleModel model;
  final bool selected;
  final bool downloaded;
  final int downloadSize;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Semantics(
      selected: selected,
      button: true,
      child: PressScale(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedContainer(
            duration: Motion.fast,
            curve: Motion.standard,
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            decoration: BoxDecoration(
              color: selected
                  ? scheme.primary.withValues(alpha: .08)
                  : scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: selected
                    ? scheme.primary
                    : scheme.outlineVariant.withValues(alpha: .6),
                width: selected ? 1.5 : 1,
              ),
            ),
            child: Row(
              children: [
                _RadioDot(selected: selected),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        model.label,
                        style: context.texts.titleSmall!.copyWith(
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        model.blurb,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.labelSmall!.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                AnimatedSwitcher(
                  duration: Motion.fast,
                  transitionBuilder: (c, a) => FadeTransition(
                    opacity: a,
                    child: ScaleTransition(scale: a, child: c),
                  ),
                  child: downloaded
                      ? Icon(
                          Icons.download_done_rounded,
                          key: const ValueKey('done'),
                          size: 16,
                          color: scheme.primary,
                        )
                      : Row(
                          key: const ValueKey('size'),
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.cloud_download_outlined,
                              size: 14,
                              color: scheme.outline,
                            ),
                            const SizedBox(width: 3),
                            Text(
                              fmtBytes(downloadSize),
                              style: mono(
                                context,
                                size: 10,
                              ).copyWith(color: scheme.outline),
                            ),
                          ],
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RadioDot extends StatelessWidget {
  const _RadioDot({required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return AnimatedContainer(
      duration: Motion.fast,
      curve: Motion.standard,
      width: 18,
      height: 18,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: selected ? scheme.primary : scheme.outline,
          width: 2,
        ),
      ),
      alignment: Alignment.center,
      child: AnimatedScale(
        scale: selected ? 1 : 0,
        duration: Motion.fast,
        curve: Motion.snappy,
        child: Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: scheme.primary,
          ),
        ),
      ),
    );
  }
}
