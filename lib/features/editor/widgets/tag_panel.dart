import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/theme/editor_theme.dart';
import '../../generate/widgets/common.dart' show hintSnack, measureText;
import '../data/suggestions.dart' show formatCount, translationOf;
import '../editor_models.dart';
import '../../../core/util/haptics.dart';
import '../../../l10n/l10n.dart';

/// 词条栏 / 权重面板 —— 光标右邻是本标签正文时吸在键盘上方。
/// 头部(名字·翻译·热度·详情·复制·收藏·关闭)+ 权重(括号快捷键 · 数值加减,长按持续)
/// + 清除/关联/禁用/删除 + 关联标签(点「关联」才展开)。改动都由页面改文本落地。
class TagPanel extends StatefulWidget {
  const TagPanel({
    super.key,
    required this.tok,
    required this.count,
    required this.related,
    this.relatedLoading = false,
    this.weightStep = 0.1,
    this.compact = false,
    this.tightBottom = false,
    this.sdConvert,
    this.onSelectGroup,
    required this.onWrap,
    required this.onSetMult,
    required this.onClear,
    required this.onToggleDisabled,
    required this.onDelete,
    required this.onAddRelated,
    required this.onClose,
    this.onOpenDetail,
    this.onRename,
    this.favorited = false,
    this.onToggleFavorite,
  });

  final Tok tok;
  final int? count;
  final List<String> related;

  /// 打开当前标签的居中详情弹窗;null = 不展示详情入口。
  final VoidCallback? onOpenDetail;

  /// 这枚标签已在收藏里(头部星标实心)。
  final bool favorited;

  /// 收 / 取消收藏;null = 不给星标。
  final VoidCallback? onToggleFavorite;

  /// 行内改名(芯片模式专有:那边没有光标,改字只能从这里进)。
  /// null = 文本模式,点标题不进编辑态——直接点正文里那个词就行。
  final void Function(String name)? onRename;

  /// 当前词条是 SD 权重语法时的转换回调(web convertSDToNAI);null=非 SD。
  final VoidCallback? sdConvert;

  /// 词条处于跨词条权重组时的「选中整组」回调(把选区扩到整组进批量
  /// 面板调组权重);null=不在组内。
  final VoidCallback? onSelectGroup;

  /// 数值加减每步的调整量(编辑器设置:0.05 / 0.1)。
  final double weightStep;

  /// 一行精简版(编辑器设置「精简词条栏」)。见 [_TagPanelState._compactRow]。
  final bool compact;

  /// 精简版紧贴底栏时省去底边内边距,借用底栏顶部 6dp 避免间距叠加。
  final bool tightBottom;

  /// 关联标签正在异步拉取(按钮不置灰,左侧显示转圈)。
  final bool relatedLoading;

  /// 括号快捷键:套一层 {}(up=true)或 [](up=false),不动数值
  final void Function(bool up) onWrap;

  /// 数值加减:改内层 `N::tag::` 倍率
  final void Function(double mult) onSetMult;

  /// 清除权重:去括号 + 数值
  final VoidCallback onClear;
  final VoidCallback onToggleDisabled;
  final VoidCallback onDelete;
  final void Function(String tag) onAddRelated;

  /// 关闭词条栏
  final VoidCallback onClose;

  @override
  State<TagPanel> createState() => _TagPanelState();
}

/// 精简词条栏尺寸:高度 38dp 对齐完整版按钮,双胶囊满宽铺开对齐底栏。
const double _kCompactH = 38;
const double _kCompactMinTotal = 316; // 低于此宽度退化为横向可滚
const double _kCompactWrapMinW = 36; // 横向滚动兜底宽度: [ ] / { }
const double _kCompactStepMinW = 32; // 横向滚动兜底宽度: − / +
const double _kCompactReadMinW = 46; // 横向滚动兜底宽度: ×N
const double _kCompactActMinW = 34; // 横向滚动兜底宽度: ↺ / 👁 / 🗑 / ⋯
const double _kCompactSepW = 1; // 胶囊内细分隔线
const double _kCompactGap = 10; // 两组胶囊之间的间隙

/// 完整版面板(词条栏 / 批量面板)的控件高度:头部圆钮、权重行的括号键与
/// 加减钮、底下那排操作键全用这一个数,面板的纵向节奏只由它和几道缝决定。
const double _kPanelBtnH = 38;

enum _CompactMenuAction {
  detail,
  favorite,
  copy,
  rename,
  selectGroup,
  sdConvert,
  close,
}

class _TagPanelState extends State<TagPanel> {
  bool _relatedOpen = false; // 关联标签是否展开
  bool _renaming = false; // 标题处于行内改名态
  final TextEditingController _nameCtrl = TextEditingController();
  final FocusNode _nameFocus = FocusNode();
  final OverlayPortalController _moreCtrl = OverlayPortalController();
  final LayerLink _moreLink = LayerLink();

  @override
  void didUpdateWidget(TagPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 切到另一枚标签或切回完整版时收起关联、改名与浮层菜单(同枚改权重保持)
    if (oldWidget.tok.name != widget.tok.name ||
        oldWidget.compact != widget.compact) {
      _relatedOpen = false;
      _renaming = false;
      if (_moreCtrl.isShowing) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _moreCtrl.isShowing) _moreCtrl.hide();
        });
      }
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _nameFocus.dispose();
    super.dispose();
  }

  void _startRename() {
    final name = widget.tok.name;
    _nameCtrl.value = TextEditingValue(
      text: name,
      // 全选:改名多半是整枚换掉,不是补字
      selection: TextSelection(baseOffset: 0, extentOffset: name.length),
    );
    setState(() => _renaming = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _nameFocus.requestFocus();
    });
  }

  void _commitRename() {
    final v = _nameCtrl.text.trim();
    setState(() => _renaming = false);
    _nameFocus.unfocus();
    if (v.isEmpty || v == widget.tok.name) return;
    widget.onRename?.call(v);
  }

  void _cancelRename() {
    setState(() => _renaming = false);
    _nameFocus.unfocus();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final pal = context.editor;
    final tok = widget.tok;
    final on = !tok.disabled;

    // 读数/名字色以 +/− 与清除改的那份权重为准([Tok.tagMult]):自身写的,
    // 或包着它的数值组 —— 读数与操作对象一致才不跳变。括号组单独一行展示。
    final Color wc = tok.disabled
        ? scheme.onSurfaceVariant
        : tok.tagMult > 1.0001
        ? pal.weightUp
        : tok.tagMult < 0.9999
        ? pal.weightDown
        : scheme.onSurface;

    final hasRelated = widget.related.isNotEmpty;

    if (widget.compact) {
      return Material(
        color: context.editorDock,
        shape: Border(top: BorderSide(color: context.editorDockLine)),
        child: Padding(
          padding: EdgeInsets.fromLTRB(12, 6, 12, widget.tightBottom ? 0 : 6),
          child: _renaming
              ? _compactRenameRow(context)
              : ExcludeFocus(child: _compactRow(context, wc)),
        ),
      );
    }

    return Material(
      color: context.editorDock,
      shape: Border(top: BorderSide(color: context.editorDockLine)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Header(
              tok: tok,
              count: widget.count,
              wc: wc,
              favorited: widget.favorited,
              onOpenDetail: widget.onOpenDetail,
              onToggleFavorite: widget.onToggleFavorite,
              onClose: widget.onClose,
              renaming: _renaming,
              nameCtrl: _nameCtrl,
              nameFocus: _nameFocus,
              onStartRename: widget.onRename == null ? null : _startRename,
              onCommitRename: _commitRename,
              onCancelRename: _cancelRename,
            ),
            // 跨词条权重组信息:自身读数之外单独陈述组权重与合计,
            // 「选中整组」一键进批量面板调组权重。
            if (tok.inGroup)
              Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Row(
                  children: [
                    Icon(
                      Icons.layers_outlined,
                      size: 15,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        context.l10n.weightGroupInfo(
                          fmtMult(tok.groupMult),
                          fmtMult(tok.effMult),
                        ),
                        style: context.texts.labelSmall!.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (widget.onSelectGroup != null)
                      Material(
                        color: scheme.secondaryContainer,
                        borderRadius: BorderRadius.circular(9),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: widget.onSelectGroup,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 9,
                              vertical: 5,
                            ),
                            child: Text(
                              context.l10n.selectWholeGroup,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: scheme.onSecondaryContainer,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            if (widget.sdConvert != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Material(
                  color: scheme.tertiaryContainer,
                  borderRadius: BorderRadius.circular(10),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: widget.sdConvert,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 11,
                        vertical: 8,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.autorenew,
                            size: 16,
                            color: scheme.onTertiaryContainer,
                          ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              context.l10n.sdWeightConvert,
                              style: context.texts.labelMedium!.copyWith(
                                color: scheme.onTertiaryContainer,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Icon(
                            Icons.chevron_right,
                            size: 16,
                            color: scheme.onTertiaryContainer,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            const SizedBox(height: 8),
            // 权重:括号快捷键(左)· 数值加减(右,支持长按持续步进,读数居中)
            Row(
              children: [
                Text(
                  context.l10n.weight,
                  style: context.texts.bodyMedium!.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 12),
                _weightBtn(
                  context,
                  '[ ]',
                  pal.weightDown,
                  scheme.onError,
                  enabled: on,
                  onTap: () => widget.onWrap(false),
                ),
                const SizedBox(width: 6),
                _weightBtn(
                  context,
                  '{ }',
                  pal.weightUp,
                  scheme.onError,
                  enabled: on,
                  onTap: () => widget.onWrap(true),
                ),
                const Spacer(),
                RepeatBtn(
                  icon: Icons.remove,
                  enabled: on,
                  size: _kPanelBtnH,
                  step: () =>
                      widget.onSetMult(tok.numWeight - widget.weightStep),
                ),
                SizedBox(
                  width: 60,
                  child: Text(
                    '×${fmtMult(tok.tagMult)}',
                    textAlign: TextAlign.center,
                    // 读数只报数,不跟着权重变红蓝 —— 高低看名字色与正文色带
                    style: mono(
                      context,
                      size: 16,
                      color: tok.disabled
                          ? scheme.onSurfaceVariant
                          : scheme.onSurface,
                    ),
                  ),
                ),
                RepeatBtn(
                  icon: Icons.add,
                  enabled: on,
                  size: _kPanelBtnH,
                  step: () =>
                      widget.onSetMult(tok.numWeight + widget.weightStep),
                ),
              ],
            ),
            const SizedBox(height: 10),
            // 操作:清除权重 · 关联(点开展开)· 禁用 · 删除
            LayoutBuilder(
              builder: (context, c) {
                final icons = _actionIconsFit(context, c.maxWidth, [
                  context.l10n.related,
                  context.l10n.enable,
                  context.l10n.disableTag,
                  context.l10n.delete,
                ]);
                return Row(
                  children: [
                    Expanded(
                      child: _action(
                        context,
                        context.l10n.clearWeightShort,
                        enabled:
                            on &&
                            (tok.braceLevel != 0 ||
                                (tok.numWeight - 1.0).abs() >= 0.005),
                        onTap: widget.onClear,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _action(
                        context,
                        context.l10n.related,
                        icon: widget.relatedLoading
                            ? null
                            : (_relatedOpen
                                  ? Icons.expand_less
                                  : Icons.expand_more),
                        // 加载中:左侧转圈,按钮不置灰(点击暂无动作)
                        leading: widget.relatedLoading
                            ? SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: scheme.onSurfaceVariant,
                                ),
                              )
                            : null,
                        showIcon: icons,
                        enabled: widget.relatedLoading || hasRelated,
                        selected: _relatedOpen,
                        onTap: widget.relatedLoading
                            ? () {}
                            : () =>
                                  setState(() => _relatedOpen = !_relatedOpen),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _action(
                        context,
                        tok.disabled
                            ? context.l10n.enable
                            : context.l10n.disableTag,
                        icon: tok.disabled
                            ? Icons.visibility
                            : Icons.visibility_off,
                        showIcon: icons,
                        enabled: true,
                        onTap: widget.onToggleDisabled,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _action(
                        context,
                        context.l10n.delete,
                        icon: Icons.delete_outline,
                        showIcon: icons,
                        danger: true,
                        enabled: true,
                        onTap: widget.onDelete,
                      ),
                    ),
                  ],
                );
              },
            ),
            // 关联标签:点「关联」展开一行横向滚动(定高,再多也不溢出;
            // Wrap 多行版在词多时撑破 dock 区,弃用)
            AnimatedSize(
              duration: Motion.fast,
              curve: Motion.emphasized,
              alignment: Alignment.topCenter,
              child: (_relatedOpen && hasRelated)
                  ? Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: SizedBox(
                        height: 50,
                        width: double.infinity,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: widget.related.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 8),
                          itemBuilder: (context, i) => TagAddChip(
                            tag: widget.related[i],
                            onTap: () => widget.onAddRelated(widget.related[i]),
                          ),
                        ),
                      ),
                    )
                  : const SizedBox(width: double.infinity),
            ),
          ],
        ),
      ),
    );
  }

  /// 精简词条栏行内改名态(单行 36dp,芯片模式从「⋯」菜单进入)。
  Widget _compactRenameRow(BuildContext context) {
    final scheme = context.scheme;
    return SizedBox(
      height: _kCompactH,
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _nameCtrl,
              focusNode: _nameFocus,
              autocorrect: false,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _commitRename(),
              style: context.texts.bodyMedium!.copyWith(
                color: scheme.onSurface,
                fontWeight: FontWeight.w600,
              ),
              cursorColor: scheme.primary,
              decoration: InputDecoration(
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                filled: true,
                fillColor: scheme.surfaceContainerHighest,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(_kCompactH / 2),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          _circleIcon(
            context,
            icon: Icons.check,
            diameter: _kCompactH,
            onTap: _commitRename,
          ),
          const SizedBox(width: 4),
          _circleIcon(
            context,
            icon: Icons.close,
            diameter: _kCompactH,
            onTap: _cancelRename,
          ),
        ],
      ),
    );
  }

  /// 一行精简版(满宽双胶囊,高 38dp,左右边距 12dp 对齐底栏):
  ///
  ///   [ [ ] | − ×1.2 + | { } ]   [ ↺ | 👁 🗑 | ⋯ ]
  ///
  /// 其余动作(详情 / 收藏 / 复制 / 改名 / 选中整组 / SD 转换 / 关闭)收进「⋯」浮层菜单。
  Widget _compactRow(BuildContext context, Color wc) {
    final scheme = context.scheme;
    final pal = context.editor;
    final tok = widget.tok;
    final on = !tok.disabled;
    final canClear =
        on && (tok.braceLevel != 0 || (tok.numWeight - 1.0).abs() >= 0.005);
    final inGroup = tok.inGroup;
    final weighted = (tok.tagMult - 1).abs() > 0.005;
    final hasDot =
        widget.sdConvert != null || (inGroup && widget.onSelectGroup != null);

    Widget sep() => SizedBox(
      width: _kCompactSepW,
      height: 16,
      child: ColoredBox(color: scheme.outlineVariant),
    );

    Widget slot(Widget child, {required int flex, required double minW, required bool scroll}) =>
        scroll ? SizedBox(width: minW, height: _kCompactH, child: child) : Expanded(flex: flex, child: child);

    Widget wrapSeg(String label, Color tint, {required bool up}) => Material(
      color: on ? tint.withValues(alpha: .14) : Colors.transparent,
      child: InkWell(
        onTap: on ? () => widget.onWrap(up) : null,
        child: SizedBox(
          height: _kCompactH,
          child: Center(
            child: Text(
              label,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: on ? tint : scheme.outlineVariant,
              ),
            ),
          ),
        ),
      ),
    );

    Widget readout() {
      final Color fg = !on
          ? scheme.outlineVariant
          : tok.tagMult > 1.0001
          ? pal.weightUp
          : tok.tagMult < 0.9999
          ? pal.weightDown
          : scheme.onSurfaceVariant;
      return SizedBox(
        height: _kCompactH,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onLongPress: inGroup
              ? () {
                  Haptics.selection();
                  hintSnack(
                    context,
                    context.l10n.weightGroupInfo(
                      fmtMult(tok.groupMult),
                      fmtMult(tok.effMult),
                    ),
                    icon: Icons.layers_outlined,
                  );
                }
              : null,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (inGroup) ...[
                      Icon(
                        Icons.layers_outlined,
                        size: 12,
                        color: on ? scheme.primary : scheme.outlineVariant,
                      ),
                      const SizedBox(width: 2),
                    ],
                    Text(
                      '×${fmtMult(tok.tagMult)}',
                      style: mono(
                        context,
                        size: 13.5,
                        weight: weighted ? FontWeight.w700 : FontWeight.w500,
                        color: fg,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    Widget iconSeg({
      required IconData icon,
      required String tooltip,
      required VoidCallback onTap,
      Color? bg,
      Color? fg,
      bool enabled = true,
      double iconSize = 19,
    }) => Tooltip(
      message: tooltip,
      child: Material(
        color: bg ?? Colors.transparent,
        child: InkWell(
          onTap: enabled ? onTap : null,
          child: SizedBox(
            height: _kCompactH,
            child: Center(
              child: Icon(
                icon,
                size: iconSize,
                color: enabled
                    ? (fg ?? scheme.onSurfaceVariant)
                    : scheme.outlineVariant,
              ),
            ),
          ),
        ),
      ),
    );

    Widget buildCapsules({required bool scroll}) {
      final weightCapsule = Material(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(_kCompactH / 2),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          height: _kCompactH,
          child: Row(
            mainAxisSize: scroll ? MainAxisSize.min : MainAxisSize.max,
            children: [
              slot(
                wrapSeg('[ ]', pal.weightDown, up: false),
                flex: 38,
                minW: _kCompactWrapMinW,
                scroll: scroll,
              ),
              sep(),
              slot(
                RepeatBtn(
                  icon: Icons.remove,
                  enabled: on,
                  height: _kCompactH,
                  bare: true,
                  iconSize: 19,
                  step: () =>
                      widget.onSetMult(tok.numWeight - widget.weightStep),
                ),
                flex: 34,
                minW: _kCompactStepMinW,
                scroll: scroll,
              ),
              slot(
                readout(),
                flex: 50,
                minW: _kCompactReadMinW,
                scroll: scroll,
              ),
              slot(
                RepeatBtn(
                  icon: Icons.add,
                  enabled: on,
                  height: _kCompactH,
                  bare: true,
                  iconSize: 19,
                  step: () =>
                      widget.onSetMult(tok.numWeight + widget.weightStep),
                ),
                flex: 34,
                minW: _kCompactStepMinW,
                scroll: scroll,
              ),
              sep(),
              slot(
                wrapSeg('{ }', pal.weightUp, up: true),
                flex: 38,
                minW: _kCompactWrapMinW,
                scroll: scroll,
              ),
            ],
          ),
        ),
      );

      final actionCapsule = Material(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(_kCompactH / 2),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          height: _kCompactH,
          child: Row(
            mainAxisSize: scroll ? MainAxisSize.min : MainAxisSize.max,
            children: [
              slot(
                iconSeg(
                  icon: Icons.restart_alt_rounded,
                  tooltip: context.l10n.clearWeight,
                  fg: scheme.onSurface,
                  enabled: canClear,
                  iconSize: 20,
                  onTap: widget.onClear,
                ),
                flex: 1,
                minW: _kCompactActMinW,
                scroll: scroll,
              ),
              sep(),
              slot(
                iconSeg(
                  icon: tok.disabled ? Icons.visibility : Icons.visibility_off,
                  tooltip: tok.disabled
                      ? context.l10n.enable
                      : context.l10n.disableTag,
                  bg: tok.disabled
                      ? scheme.primary.withValues(alpha: .14)
                      : Colors.transparent,
                  fg: tok.disabled ? scheme.primary : scheme.onSurfaceVariant,
                  onTap: widget.onToggleDisabled,
                ),
                flex: 1,
                minW: _kCompactActMinW,
                scroll: scroll,
              ),
              slot(
                iconSeg(
                  icon: Icons.delete_outline,
                  tooltip: context.l10n.delete,
                  bg: scheme.error.withValues(alpha: .10),
                  fg: scheme.error,
                  onTap: widget.onDelete,
                ),
                flex: 1,
                minW: _kCompactActMinW,
                scroll: scroll,
              ),
              sep(),
              slot(
                _compactMoreBtn(context, hasDot: hasDot, wc: wc),
                flex: 1,
                minW: _kCompactActMinW,
                scroll: scroll,
              ),
            ],
          ),
        ),
      );

      if (scroll) {
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              weightCapsule,
              const SizedBox(width: 8),
              actionCapsule,
            ],
          ),
        );
      }
      return Row(
        children: [
          Expanded(flex: 58, child: weightCapsule),
          const SizedBox(width: _kCompactGap),
          Expanded(flex: 42, child: actionCapsule),
        ],
      );
    }

    return LayoutBuilder(
      builder: (context, c) =>
          buildCapsules(scroll: c.maxWidth < _kCompactMinTotal),
    );
  }

  void _runCompactMenu(_CompactMenuAction action) {
    if (_moreCtrl.isShowing) _moreCtrl.hide();
    final tok = widget.tok;
    switch (action) {
      case _CompactMenuAction.detail:
        widget.onOpenDetail?.call();
      case _CompactMenuAction.favorite:
        Haptics.selection();
        widget.onToggleFavorite?.call();
      case _CompactMenuAction.copy:
        Clipboard.setData(ClipboardData(text: tok.name));
        hintSnack(context, context.l10n.tagCopied, icon: Icons.check);
      case _CompactMenuAction.rename:
        _startRename();
      case _CompactMenuAction.selectGroup:
        widget.onSelectGroup?.call();
      case _CompactMenuAction.sdConvert:
        widget.sdConvert?.call();
      case _CompactMenuAction.close:
        widget.onClose();
    }
  }

  /// 精简栏「⋯」按钮:通过 [OverlayPortal] 在原路由上浮出菜单,不切换焦点、不收键盘。
  Widget _compactMoreBtn(
    BuildContext context, {
    required bool hasDot,
    required Color wc,
  }) {
    final scheme = context.scheme;
    final dotColor = widget.sdConvert != null
        ? scheme.tertiary
        : scheme.primary;

    return OverlayPortal(
      controller: _moreCtrl,
      overlayChildBuilder: (overlayCtx) => _compactMenuOverlay(overlayCtx, wc),
      child: CompositedTransformTarget(
        link: _moreLink,
        child: Tooltip(
          message: context.l10n.more,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: () => _moreCtrl.toggle(),
              child: SizedBox(
                height: _kCompactH,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Icon(
                      Icons.more_horiz_rounded,
                      size: 20,
                      color: scheme.onSurfaceVariant,
                    ),
                    if (hasDot)
                      Positioned(
                        top: 7,
                        right: 7,
                        child: Container(
                          width: 5,
                          height: 5,
                          decoration: BoxDecoration(
                            color: dotColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 「⋯」浮层菜单本体:用 [ExcludeFocus] 与 [TapRegion] 保住正文输入框焦点与键盘。
  Widget _compactMenuOverlay(BuildContext context, Color wc) {
    final scheme = context.scheme;
    final tok = widget.tok;
    final hasTrans = tok.trans != null && tok.trans!.isNotEmpty;
    final countText = widget.count != null ? formatCount(widget.count!) : null;
    final l10n = context.l10n;

    Widget entry(
      _CompactMenuAction action,
      IconData icon,
      String label, {
      Color? color,
    }) => InkWell(
      onTap: () => _runCompactMenu(action),
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 18, color: color ?? scheme.onSurfaceVariant),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.texts.bodyMedium!.copyWith(
                  color: color ?? scheme.onSurface,
                ),
              ),
            ),
          ],
        ),
      ),
    );

    return ExcludeFocus(
      child: TapRegion(
        groupId: EditableText,
        child: Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (_moreCtrl.isShowing) _moreCtrl.hide();
                },
              ),
            ),
            CompositedTransformFollower(
              link: _moreLink,
              showWhenUnlinked: false,
              targetAnchor: Alignment.topRight,
              followerAnchor: Alignment.bottomRight,
              offset: const Offset(0, -8),
              child: Material(
                color: scheme.surfaceContainerLow,
                elevation: 6,
                shadowColor: Colors.black.withValues(alpha: .28),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: switch (context.skin.edge) {
                    final edge? => BorderSide(color: edge),
                    null => BorderSide(
                      color: scheme.outlineVariant.withValues(alpha: .5),
                    ),
                  },
                ),
                clipBehavior: Clip.antiAlias,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minWidth: 184,
                    maxWidth: 236,
                  ),
                  child: IntrinsicWidth(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                tok.name.isEmpty ? l10n.tagLabel : tok.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: context.texts.titleSmall!.copyWith(
                                  color: wc,
                                  fontWeight: FontWeight.w700,
                                  decoration: tok.disabled
                                      ? TextDecoration.lineThrough
                                      : null,
                                ),
                              ),
                              if (hasTrans || countText != null)
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Row(
                                    children: [
                                      if (hasTrans)
                                        Expanded(
                                          child: Text(
                                            tok.trans!,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: context.texts.labelSmall!
                                                .copyWith(
                                                  color:
                                                      scheme.onSurfaceVariant,
                                                ),
                                          ),
                                        ),
                                      if (countText != null) ...[
                                        if (hasTrans) const SizedBox(width: 8),
                                        Text(
                                          countText,
                                          style: mono(
                                            context,
                                            size: 11,
                                            color: scheme.outline,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                        Divider(
                          height: 1,
                          thickness: 1,
                          color: scheme.outlineVariant.withValues(alpha: .4),
                        ),
                        Padding(
                          padding: const EdgeInsets.all(4),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (tok.name.isNotEmpty &&
                                  widget.onOpenDetail != null)
                                entry(
                                  _CompactMenuAction.detail,
                                  Icons.info_outline_rounded,
                                  l10n.naiStatusDetails,
                                ),
                              if (tok.name.isNotEmpty &&
                                  widget.onToggleFavorite != null)
                                entry(
                                  _CompactMenuAction.favorite,
                                  widget.favorited
                                      ? Icons.star_rounded
                                      : Icons.star_outline_rounded,
                                  widget.favorited
                                      ? l10n.unfavorite
                                      : l10n.favoriteAction,
                                  color: widget.favorited
                                      ? scheme.primary
                                      : null,
                                ),
                              if (tok.name.isNotEmpty)
                                entry(
                                  _CompactMenuAction.copy,
                                  Icons.content_copy,
                                  l10n.copy,
                                ),
                              if (widget.onRename != null)
                                entry(
                                  _CompactMenuAction.rename,
                                  Icons.edit_outlined,
                                  l10n.rename,
                                ),
                              if (tok.inGroup && widget.onSelectGroup != null)
                                entry(
                                  _CompactMenuAction.selectGroup,
                                  Icons.layers_outlined,
                                  '${l10n.selectWholeGroup} (×${fmtMult(tok.groupMult)})',
                                  color: scheme.primary,
                                ),
                              if (widget.sdConvert != null)
                                entry(
                                  _CompactMenuAction.sdConvert,
                                  Icons.autorenew,
                                  l10n.sdWeightConvertShort,
                                  color: scheme.tertiary,
                                ),
                              entry(
                                _CompactMenuAction.close,
                                Icons.close,
                                l10n.close,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 加标签的小卡:英文 + 中文双行(web RelatedTagsRow 同形态),点按插入。
/// 关联标签与底栏收藏共用;高度由外层定。
class TagAddChip extends StatelessWidget {
  const TagAddChip({
    super.key,
    required this.tag,
    required this.onTap,
    this.onLongPress,
  });

  final String tag;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final trans = translationOf(tag);
    return Material(
      color: scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(11),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.add, size: 13, color: scheme.primary),
                  const SizedBox(width: 3),
                  Text(
                    tag,
                    style: context.texts.bodySmall!.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              if (trans != null) ...[
                const SizedBox(height: 1),
                Padding(
                  padding: const EdgeInsets.only(left: 16),
                  child: Text(
                    trans,
                    style: context.texts.labelSmall!.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontSize: 10,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 头部:名字 · 翻译 · 热度 · 详情 · 复制 · 收藏 · 关闭
class _Header extends StatelessWidget {
  const _Header({
    required this.tok,
    required this.count,
    required this.wc,
    required this.favorited,
    required this.onOpenDetail,
    required this.onToggleFavorite,
    required this.onClose,
    required this.renaming,
    required this.nameCtrl,
    required this.nameFocus,
    required this.onStartRename,
    required this.onCommitRename,
    required this.onCancelRename,
  });

  final Tok tok;
  final int? count;
  final Color wc;
  final bool favorited;
  final VoidCallback? onOpenDetail;
  final VoidCallback? onToggleFavorite;
  final VoidCallback onClose;

  /// 标题处于行内改名态:整行换成输入框 + 确认/取消。
  final bool renaming;
  final TextEditingController nameCtrl;
  final FocusNode nameFocus;

  /// null = 本模式不给改名入口(点标题没反应)。
  final VoidCallback? onStartRename;
  final VoidCallback onCommitRename;
  final VoidCallback onCancelRename;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    if (renaming) return _renameRow(context);
    final hasTrans = tok.trans != null && tok.trans!.isNotEmpty;
    final countText = count != null ? formatCount(count!) : null;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onStartRename,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  tok.name.isEmpty ? context.l10n.tagLabel : tok.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.texts.titleMedium!.copyWith(
                    color: wc,
                    fontWeight: FontWeight.w700,
                    height: 1.35,
                    decoration: tok.disabled
                        ? TextDecoration.lineThrough
                        : null,
                    decorationThickness: 2,
                  ),
                ),
                // 译文只给一行,引用数紧随其后:长译文折行会把整张面板顶高一截
                if (hasTrans || countText != null)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      if (hasTrans)
                        Flexible(
                          child: Text(
                            tok.trans!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: context.texts.bodyMedium!.copyWith(
                              color: scheme.onSurfaceVariant,
                              height: 1.3,
                            ),
                          ),
                        ),
                      if (countText != null) ...[
                        if (hasTrans) const SizedBox(width: 8),
                        Text(
                          countText,
                          style: mono(context, size: 12, color: scheme.outline),
                        ),
                      ],
                    ],
                  ),
              ],
            ),
          ),
        ),
        if (tok.name.isNotEmpty && onOpenDetail != null) ...[
          _circleIcon(
            context,
            icon: Icons.info_outline_rounded,
            size: 20,
            onTap: onOpenDetail!,
          ),
          const SizedBox(width: 4),
        ],
        _circleIcon(
          context,
          icon: Icons.content_copy,
          onTap: () {
            Clipboard.setData(ClipboardData(text: tok.name));
            hintSnack(context, context.l10n.tagCopied, icon: Icons.check);
          },
        ),
        if (onToggleFavorite != null && tok.name.isNotEmpty) ...[
          const SizedBox(width: 4),
          _circleIcon(
            context,
            icon: favorited ? Icons.star_rounded : Icons.star_outline_rounded,
            color: favorited ? scheme.primary : null,
            // 星形只占图标框七成,22 才和旁边 18 的图标看着一样大
            size: 22,
            onTap: () {
              Haptics.selection();
              onToggleFavorite!();
            },
          ),
        ],
        const SizedBox(width: 4),
        _circleIcon(context, icon: Icons.close, onTap: onClose),
      ],
    );
  }

  /// 改名态:标题整行换成输入框。回车 = 确认,Esc/✕ = 放弃。
  Widget _renameRow(BuildContext context) {
    final scheme = context.scheme;
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: nameCtrl,
            focusNode: nameFocus,
            autocorrect: false,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => onCommitRename(),
            style: context.texts.titleMedium!.copyWith(
              color: scheme.onSurface,
              fontWeight: FontWeight.w700,
            ),
            cursorColor: scheme.primary,
            decoration: InputDecoration(
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 7,
              ),
              filled: true,
              fillColor: scheme.surfaceContainerHighest,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: BorderSide.none,
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),
        _circleIcon(context, icon: Icons.check, onTap: onCommitRename),
        const SizedBox(width: 4),
        _circleIcon(context, icon: Icons.close, onTap: onCancelRename),
      ],
    );
  }
}

// ---- 面板共享控件(单词条 TagPanel 与多选 BatchPanel 共用)----

/// 括号快捷键按钮(`[ ]` / `{ }`,语义色填充)。
Widget _weightBtn(
  BuildContext context,
  String label,
  Color bg,
  Color fg, {
  required bool enabled,
  required VoidCallback onTap,
  double width = 46,
  double height = _kPanelBtnH,
  // 「[ ]」是三个等宽字符,而这套字的步进宽度**等于字号** —— 14 号就是 42,
  // 比 38 宽的按钮还宽,一直被裁着画。默认留给完整版(46 宽,放得下)。
  double fontSize = 14,
}) {
  final scheme = context.scheme;
  return Material(
    color: enabled ? bg : scheme.surfaceContainerHighest,
    borderRadius: BorderRadius.circular(11),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: enabled ? onTap : null,
      child: SizedBox(
        width: width,
        height: height,
        child: Center(
          child: Text(
            label,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: fontSize,
              fontWeight: FontWeight.w700,
              color: enabled ? fg : scheme.outlineVariant,
            ),
          ),
        ),
      ),
    ),
  );
}

/// 一排四颗操作钮,[labels](带图标的各钮可能切到的文案)都放得下「图标 + 文案」才带图标。
bool _actionIconsFit(
  BuildContext context,
  double rowWidth,
  List<String> labels,
) {
  final room = (rowWidth - 8 * 3) / 4 - 12 - 22;
  final style = context.texts.bodyMedium!.copyWith(fontWeight: FontWeight.w600);
  return labels.every((l) => measureText(context, l, style) <= room);
}

/// 操作按钮(清除权重/禁用/删除等,危险=红调)。
Widget _action(
  BuildContext context,
  String label, {
  IconData? icon,
  Widget? leading, // 覆盖 icon 的自定义前导(如加载转圈)
  bool showIcon = true,
  bool danger = false,
  bool selected = false,
  required bool enabled,
  required VoidCallback onTap,
}) {
  final scheme = context.scheme;
  final fg = !enabled
      ? scheme.outlineVariant
      : selected
      ? context.onSelectedFill
      : danger
      ? scheme.error
      : scheme.onSurface;
  final bg = selected
      ? context.selectedFill
      : danger
      ? scheme.error.withValues(alpha: .10)
      : scheme.surfaceContainerHigh;
  return Material(
    color: bg,
    borderRadius: BorderRadius.circular(12),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: enabled ? onTap : null,
      child: Container(
        height: _kPanelBtnH,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (leading != null) ...[
              leading,
              const SizedBox(width: 5),
            ] else if (icon != null && showIcon) ...[
              Icon(icon, size: 17, color: fg),
              const SizedBox(width: 5),
            ],
            Flexible(
              // 英文标签长,放不下时缩字号
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  style: context.texts.bodyMedium!.copyWith(
                    color: fg,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// 圆形小图标按钮(提取 / 复制 / 收藏 / 关闭)。[color] 缺省走 onSurfaceVariant。
Widget _circleIcon(
  BuildContext context, {
  required IconData icon,
  required VoidCallback onTap,
  String? tooltip,
  Color? color,
  double size = 18,
  double diameter = _kPanelBtnH,
}) {
  final scheme = context.scheme;
  final btn = Material(
    color: scheme.surfaceContainerHighest,
    shape: const CircleBorder(),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: onTap,
      child: SizedBox(
        width: diameter,
        height: diameter,
        child: Icon(icon, size: size, color: color ?? scheme.onSurfaceVariant),
      ),
    ),
  );
  return tooltip == null ? btn : Tooltip(message: tooltip, child: btn);
}

/// 多选批量面板 —— **划词多选与多选模式共用同一张**:已选数 + 整体权重
/// + 清除权重 / 禁用 / 删除。
///
/// 面板不认识「怎么选的」:划词是选区扫出的连续区间,多选模式是点 chip 攒出
/// 的集合(可跳选),到这里都只剩已选数与几个能力位。移动不在这里 —— 那是
/// 多选模式画布上点 chip 间隙的 ⊕,就地完成。
///
/// 未选中(只可能出现在多选模式)时按钮全灰,但面板留着占位,不让画布高度
/// 在选/不选之间来回跳。
class BatchPanel extends StatelessWidget {
  const BatchPanel({
    super.key,
    required this.count,
    required this.mult,
    required this.canWeight,
    required this.canDisable,
    required this.anyEnabled,
    this.groupMult,
    this.onSelectGroup,
    this.onUnfold,
    this.foldCount = 0,
    required this.onCopy,
    this.onExtract,
    required this.onWrap,
    required this.onStepMult,
    required this.onClearWeight,
    required this.onToggleDisabled,
    required this.onDelete,
    required this.onClose,
    this.placing = false,
    this.onTogglePlacing,
  });

  /// 已选单元数(0 = 多选模式里还没点;划词多选恒 ≥2)。
  final int count;

  /// 芯片模式的**落位阶段**开着(见 ChipFlowView.placing)。
  final bool placing;

  /// 进/出落位阶段。null = 这条路不适用(划词多选没有芯片可点)或者
  /// 眼下没有能落的位置(比如全选中了,搬到哪儿都还是原样)。
  final VoidCallback? onTogglePlacing;

  /// 面板本地的统一数值权重读数(换一批选中即重置 1.0)。
  final double mult;

  /// 所选里有能加权的连续段(全是零散折叠单元时没有,见 weightRuns)。
  final bool canWeight;

  /// 所选里有散标签(折叠单元不能禁用)。
  final bool canDisable;

  /// 选中里还有启用的 → 动作为「禁用」;全禁 → 「启用」。作用于整批。
  final bool anyEnabled;

  /// 这一批处在更外层权重组里时的组倍率(与 [onSelectGroup] 同进同退)。
  final double? groupMult;

  /// 把选中扩到整个权重组(扩了才能调组权重);null=没有更外层的组。
  final VoidCallback? onSelectGroup;

  /// 恰好选中一枚折叠段时的「展开」入口。芯片模式里没有正文可点标题,
  /// 解散只能从这儿走;null = 选的不是单枚折叠。
  final VoidCallback? onUnfold;

  /// 该折叠段的成员数(与 [onUnfold] 同进同退):展开会摊出多少枚,先说清楚。
  final int foldCount;

  /// 复制所选(折叠摊平成成员,权重/禁用记号照搬)。
  final VoidCallback onCopy;

  /// 把所选提取出来新建一个分区;null = 不给(角色会话没有分区)。
  final VoidCallback? onExtract;

  final void Function(bool up) onWrap;
  final void Function(bool up) onStepMult;
  final VoidCallback onClearWeight;
  final VoidCallback onToggleDisabled;
  final VoidCallback onDelete;

  /// 划词:关面板并折叠选区;多选模式:清空选中(模式本身由底栏退出)。
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final pal = context.editor;
    final has = count > 0;
    final weight = has && canWeight;
    // 没得禁用时读数无意义,标签保持「禁用」的默认相,不跳字
    final off = anyEnabled || !canDisable;

    return Material(
      color: context.editorDock,
      shape: Border(top: BorderSide(color: context.editorDockLine)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  Icons.select_all,
                  size: 18,
                  color: has ? scheme.primary : scheme.outlineVariant,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    placing
                        ? context.l10n.tapPlusToMove
                        : (has
                              ? context.l10n.selectedItems(count)
                              : context.l10n.tapTagsToSelect),
                    style: context.texts.titleMedium!.copyWith(
                      fontWeight: FontWeight.w700,
                      color: has ? scheme.onSurface : scheme.outline,
                    ),
                  ),
                ),
                if (has) ...[
                  if (onExtract case final extract?) ...[
                    _circleIcon(
                      context,
                      icon: Icons.playlist_add,
                      onTap: extract,
                      tooltip: context.l10n.extractAsSection,
                    ),
                    const SizedBox(width: 4),
                  ],
                  _circleIcon(context, icon: Icons.content_copy, onTap: onCopy),
                  const SizedBox(width: 4),
                  _circleIcon(context, icon: Icons.close, onTap: onClose),
                ],
              ],
            ),
            // 这一批还在更大的权重组里:一键把选中扩到整组,才好调组权重
            // (单词条栏同款入口)。
            if (onSelectGroup != null)
              Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Row(
                  children: [
                    Icon(
                      Icons.layers_outlined,
                      size: 15,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        context.l10n.weightGroupOnly(fmtMult(groupMult ?? 1)),
                        style: context.texts.labelSmall!.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Material(
                      color: scheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(9),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: onSelectGroup,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 5,
                          ),
                          child: Text(
                            context.l10n.selectWholeGroup,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: scheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (onUnfold != null)
              Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Row(
                  children: [
                    Icon(
                      Icons.unfold_more,
                      size: 15,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        context.l10n.foldSegment(foldCount),
                        style: context.texts.labelSmall!.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Material(
                      color: scheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(9),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: onUnfold,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 5,
                          ),
                          child: Text(
                            context.l10n.expand,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: scheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 8),
            // 权重:括号快捷键(左)· 统一数值加减(右,长按持续步进)
            Row(
              children: [
                Text(
                  context.l10n.overall,
                  style: context.texts.bodyMedium!.copyWith(
                    color: weight ? scheme.onSurfaceVariant : scheme.outline,
                  ),
                ),
                const SizedBox(width: 12),
                _weightBtn(
                  context,
                  '[ ]',
                  pal.weightDown,
                  scheme.onError,
                  enabled: weight,
                  onTap: () => onWrap(false),
                ),
                const SizedBox(width: 6),
                _weightBtn(
                  context,
                  '{ }',
                  pal.weightUp,
                  scheme.onError,
                  enabled: weight,
                  onTap: () => onWrap(true),
                ),
                const Spacer(),
                RepeatBtn(
                  icon: Icons.remove,
                  enabled: weight,
                  size: _kPanelBtnH,
                  step: () => onStepMult(false),
                ),
                SizedBox(
                  width: 60,
                  child: Text(
                    '×${fmtMult(mult)}',
                    textAlign: TextAlign.center,
                    style: mono(
                      context,
                      size: 16,
                      color: weight ? scheme.onSurface : scheme.outlineVariant,
                    ),
                  ),
                ),
                RepeatBtn(
                  icon: Icons.add,
                  enabled: weight,
                  size: _kPanelBtnH,
                  step: () => onStepMult(true),
                ),
              ],
            ),
            const SizedBox(height: 10),
            LayoutBuilder(
              builder: (context, c) {
                final icons = _actionIconsFit(context, c.maxWidth, [
                  context.l10n.move,
                  context.l10n.enable,
                  context.l10n.disableTag,
                  context.l10n.delete,
                ]);
                return Row(
                  children: [
                    Expanded(
                      child: _action(
                        context,
                        context.l10n.move,
                        icon: Icons.swap_horiz,
                        showIcon: icons,
                        // 亮着 = 落位阶段开着,再点一下退出。没有有效落点时这颗
                        // 是灰的(判据见 chipValidGaps),免得点进一个空阶段。
                        selected: placing,
                        enabled: onTogglePlacing != null,
                        onTap: onTogglePlacing ?? () {},
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _action(
                        context,
                        context.l10n.clearWeightShort,
                        enabled: weight,
                        onTap: onClearWeight,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _action(
                        context,
                        off ? context.l10n.disableTag : context.l10n.enable,
                        icon: off ? Icons.visibility_off : Icons.visibility,
                        showIcon: icons,
                        enabled: has && canDisable,
                        onTap: onToggleDisabled,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _action(
                        context,
                        context.l10n.delete,
                        icon: Icons.delete_outline,
                        showIcon: icons,
                        danger: true,
                        enabled: has,
                        onTap: onDelete,
                      ),
                    ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// 按住持续步进按钮:点=一步;按住≥350ms 后每 90ms 触发一次 [step],
/// 越按越快(每 5 步周期 −15ms,下限 40ms)。松手或超出按钮范围停止。
///
/// 导出给编辑器设置里的加减行复用 —— 那边的字号/步进是大范围连续调,
/// 没有连发就得点几十下。
class RepeatBtn extends StatefulWidget {
  const RepeatBtn({
    super.key,
    required this.icon,
    required this.enabled,
    required this.step,
    this.size = 38,
    this.width,
    this.height,
    this.iconSize,
    this.bare = false,
  });

  final IconData icon;
  final bool enabled;
  final VoidCallback step;

  /// 圆钮直径(未传 [width]/[height] 时共用此尺寸)。
  final double size;
  final double? width;
  final double? height;
  final double? iconSize;

  /// true 时不自绘圆底,用于嵌入外层胶囊容器内。
  final bool bare;

  @override
  State<RepeatBtn> createState() => _RepeatBtnState();
}

class _RepeatBtnState extends State<RepeatBtn> {
  Timer? _hold;
  Timer? _tick;
  int _ticks = 0;

  void _startHold() {
    _hold?.cancel();
    _tick?.cancel();
    _hold = Timer(const Duration(milliseconds: 350), () {
      Haptics.selection();
      _scheduleNext();
    });
  }

  void _scheduleNext() {
    if (!widget.enabled) return _stop();
    // 越按越快
    final period = (90 - (_ticks ~/ 5) * 15).clamp(40, 90);
    _tick = Timer(Duration(milliseconds: period), () {
      widget.step();
      _ticks++;
      _scheduleNext();
    });
  }

  void _stop() {
    _hold?.cancel();
    _tick?.cancel();
    _hold = null;
    _tick = null;
    _ticks = 0;
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final h = widget.height ?? widget.size;
    final glyph = Icon(
      widget.icon,
      size: widget.iconSize ?? (widget.bare ? 18 : (widget.size >= 38 ? 20 : 18)),
      color: widget.enabled ? scheme.onSurface : scheme.outlineVariant,
    );
    final box = SizedBox(
      width: widget.bare ? widget.width : (widget.width ?? widget.size),
      height: h,
      child: Center(child: glyph),
    );
    return Listener(
      onPointerDown: (_) {
        if (!widget.enabled) return;
        _startHold();
      },
      onPointerUp: (_) => _stop(),
      onPointerCancel: (_) => _stop(),
      child: widget.bare
          ? Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: widget.enabled ? widget.step : null,
                child: box,
              ),
            )
          : GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.enabled ? widget.step : null,
              child: Material(
                color: scheme.surfaceContainerHighest,
                shape: const CircleBorder(),
                clipBehavior: Clip.antiAlias,
                child: box,
              ),
            ),
    );
  }
}
