/// 提议详情弹层。结果条上放不下的都在这儿:差异明细(带译文)+ 完整提示词。
///
/// **为什么是弹层,不是就地展开**:气泡底下还挂着出图和按钮,一展开就被顶出屏幕。
/// 搬进弹层之后阅读版式不受高度约束 —— tag 直接用全 app 的标准芯片([PromptChips],
/// 英文译文双行、带权重深浅)。
///
/// **句子不画成芯片**,当文字排,改过的句子只标出改掉的那几个词(见 `prompt_diff.dart`)。
///
/// **只读,而且要一直只读**。卡是一份「等你处置」的提议,处置只有导入和生成
/// 两个出口。在这儿改 tag 会造出第三份状态:它既没进画布,AI 也不知道 —— 下一轮
/// 无论是它照着自己上一版改,还是用户勾了「引用创作页」,拿到的都不是你划过的那份,
/// 划掉的东西照旧回来,而用户找不到是谁干的。要调整走两条路:导入之后去创作页改
/// (那儿的编辑器有补全、权重、译文注音),或者直接跟 AI 说一句「去掉 solo」
/// —— 后者才能让 AI 和画布保持同一个认知。
///
/// **连续出图给了几个画面时一个画面一页**:顶上一排「画面 1 / 画面 2 …」胶囊,点了翻过去,
/// 也能直接左右滑;标题栏的增删和 token 跟着当前这页换。底下那排按钮也跟着这页走 ——
/// 翻到画面 3 点「生成」,出的就是画面 3。每页对比的是谁见 `result_strip.dart` 的 `framePages`。
library;

import 'package:flutter/material.dart';

import '../../../core/ui/app_modals.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/ui/fade_rise.dart';
import '../../../core/util/haptics.dart';
import '../../generate/char_position.dart' show positionChipLabel;
import '../../generate/widgets/common.dart' show dropFocusSoon;
import '../../inspiration/widgets/prompt_chips.dart';
import '../domain/conversation.dart' show AssistantMsg;
import '../prompt_diff.dart';
import 'proposal_actions.dart';
import 'tag_diff.dart';
import '../../../l10n/l10n.dart';

/// 弹层里列出来的角色。结果条上不列角色(收成了标题里的一句「AI 给了 2 个
/// 角色」),所以站位也得在这儿显示 —— 不然「AI 把她挪到了 B3」就没地方看了。
typedef ProposalChar = ({String name, String positive, String? position});

/// 弹层里的一页:一份提示词和它的增删。单张提议只有一页;连续出图一个画面一页。
typedef ProposalPage = ({
  /// 差异,单元的区间指向 [positive](新增的)和对比的那份(删掉的)。
  PromptDiff diff,
  String positive,
  List<ProposalChar> characters,
  int tokens,

  /// 没有增删时那一句。
  String emptyNote,

  /// 这一页对比的是谁(「对比画面 1」),连续出图才有。
  String? note,
});

Future<void> showProposalSheet(
  BuildContext context, {
  required String title,
  required List<ProposalPage> pages,
  required AssistantMsg msg,
}) async {
  assert(pages.isNotEmpty);
  await showAppSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _ProposalSheet(title: title, pages: pages, msg: msg),
  );
  dropFocusSoon();
}

class _ProposalSheet extends StatefulWidget {
  const _ProposalSheet({
    required this.title,
    required this.pages,
    required this.msg,
  });

  final String title;
  final List<ProposalPage> pages;

  /// 处置这份提议要用到的那条消息。更早的提议按钮只在这儿有一份。
  final AssistantMsg msg;

  @override
  State<_ProposalSheet> createState() => _ProposalSheetState();
}

class _ProposalSheetState extends State<_ProposalSheet> {
  final _pager = PageController();

  /// 改过的句子里具体变了的词,逐页对应。
  late final _words = [for (final p in widget.pages) markChangedWords(p.diff)];

  late final _pillKeys = [for (final _ in widget.pages) GlobalKey()];

  /// 当前这页。
  var _at = 0;

  /// 点胶囊翻页时要去的那页。翻过去的路上 [PageView] 会把经过的每一页都报一遍,
  /// 这期间不跟着改 [_at],不然胶囊会一路闪过去。
  int? _target;

  bool get _framed => widget.pages.length > 1;

  @override
  void dispose() {
    _pager.dispose();
    super.dispose();
  }

  Future<void> _go(int i) async {
    if (i == _at && _target == null) return;
    Haptics.selection();
    _select(i);
    if (Motion.reduced(context)) {
      _pager.jumpToPage(i);
      return;
    }
    _target = i;
    await _pager.animateToPage(
      i,
      duration: Motion.medium,
      curve: Motion.emphasized,
    );
    if (_target == i) _target = null;
  }

  void _onPage(int i) {
    if (_target != null || i == _at) return;
    Haptics.selection();
    _select(i);
  }

  /// 换到第 [i] 页,顺手把它的胶囊滚进视野(画面多时一排放不下)。
  void _select(int i) {
    setState(() => _at = i);
    final pill = _pillKeys[i].currentContext;
    if (pill == null) return;
    Scrollable.ensureVisible(
      pill,
      alignment: .5,
      duration: Motion.reduced(context) ? Duration.zero : Motion.medium,
      curve: Motion.emphasized,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return SafeArea(
      child: ConstrainedBox(
        // 高度给到 85%:行版一屏放十来条,再高就贴着状态栏了。
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * .85,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _head(context, scheme),
            if (_framed) _frameBar(context, scheme),
            Divider(height: 1, color: scheme.outlineVariant),
            Flexible(
              child: _framed
                  ? PageView.builder(
                      controller: _pager,
                      itemCount: widget.pages.length,
                      onPageChanged: _onPage,
                      itemBuilder: (context, i) => _page(context, scheme, i),
                    )
                  : _page(context, scheme, 0),
            ),
            Divider(height: 1, color: scheme.outlineVariant),
            // 导入/撤销都会改掉上面正在显示的那份差异,所以按完就把弹层关掉 ——
            // 留在原地看着一份已经不成立的对比,只会让人怀疑是不是没生效。
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: ProposalActions(
                msg: widget.msg,
                frame: _framed ? _at : null,
                onDone: () => Navigator.of(context).maybePop(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _head(BuildContext context, ColorScheme scheme) {
    final page = widget.pages[_at];
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 2, 8, 10),
      child: Row(
        children: [
          Expanded(
            child: Text(
              widget.title,
              style: context.texts.titleMedium!.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          // 翻页时读数原地换,和页面一起走
          _Swap(
            id: _at,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                DiffCount(
                  added: page.diff.added.length,
                  removed: page.diff.removed.length,
                ),
                const SizedBox(width: 10),
                Text(
                  '${page.tokens} tok',
                  style: context.texts.labelSmall!.copyWith(
                    color: scheme.outline,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: () => Navigator.pop(context),
            icon: const Icon(Icons.close, size: 20),
            style: IconButton.styleFrom(
              foregroundColor: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  /// 「画面 1 / 画面 2 …」那排胶囊,下面一行小字说这页对比的是谁。
  Widget _frameBar(BuildContext context, ColorScheme scheme) {
    final note = widget.pages[_at].note;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                for (var i = 0; i < widget.pages.length; i++) ...[
                  if (i > 0) const SizedBox(width: 6),
                  _FramePill(
                    key: _pillKeys[i],
                    label: context.l10n.frameN(i + 1),
                    selected: i == _at,
                    onTap: () => _go(i),
                  ),
                ],
              ],
            ),
          ),
          if (note != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
              child: _Swap(
                id: _at,
                alignment: Alignment.centerLeft,
                child: Text(
                  note,
                  style: context.texts.labelSmall!.copyWith(
                    color: scheme.outline,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 一页:增删明细 + 完整提示词 + 角色。
  Widget _page(BuildContext context, ColorScheme scheme, int i) {
    final page = widget.pages[i];
    final words = _words[i];
    final added = page.diff.added, removed = page.diff.removed;
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
      children: [
        if (added.isEmpty && removed.isEmpty)
          Text(
            page.emptyNote,
            style: context.texts.bodyMedium!.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        if (added.isNotEmpty)
          ..._diffGroup(
            context,
            context.l10n.added,
            added,
            words.added,
            diffAddColor,
          ),
        if (added.isNotEmpty && removed.isNotEmpty) const SizedBox(height: 18),
        if (removed.isNotEmpty)
          ..._diffGroup(
            context,
            context.l10n.remove,
            removed,
            words.removed,
            diffDelColor,
          ),
        const SizedBox(height: 22),
        _label(context, scheme, context.l10n.fullPrompt),
        const SizedBox(height: 8),
        _fullPrompt(context, scheme, page, words),
        for (final c in page.characters) ...[
          const SizedBox(height: 18),
          _label(
            context,
            scheme,
            c.position == null
                ? c.name
                : '${c.name} · ${positionChipLabel(c.position)}',
          ),
          const SizedBox(height: 8),
          SelectableText(
            c.positive.trim().isEmpty ? context.l10n.emptyParen : c.positive,
            style: context.texts.bodyMedium!.copyWith(
              color: scheme.onSurfaceVariant,
              height: 1.7,
            ),
          ),
        ],
      ],
    );
  }

  /// 一组差异:带色的组标题,tag 排成全 app 标准芯片,句子一句一段排在芯片下面。
  ///
  /// 芯片本身不染红绿 —— 弹层里高度管够,组是分开摆的,标题那一行足以说明
  /// 是哪一组;再给芯片铺一层底色反而会跟 `PromptChips` 自己的权重深浅打架。
  /// 句子里只给改掉的词铺底色([marks] 与 [units] 逐条对应),整句都是新的就不铺。
  List<Widget> _diffGroup(
    BuildContext context,
    String label,
    List<PromptUnit> units,
    List<List<(int, int)>?> marks,
    Color c,
  ) {
    final tags = [
      for (final u in units)
        if (!u.prose) u.text,
    ];
    return [
      Text(
        '$label ${units.length}',
        style: context.texts.labelMedium!.copyWith(
          color: c,
          fontWeight: FontWeight.w700,
        ),
      ),
      const SizedBox(height: 8),
      if (tags.isNotEmpty) PromptChips.single(tags.join(', ')),
      for (final (i, u) in units.indexed)
        if (u.prose)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Container(
              padding: const EdgeInsets.only(left: 10),
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(color: c.withValues(alpha: .5), width: 2),
                ),
              ),
              child: SelectableText.rich(
                _marked(
                  u.text,
                  [
                    for (final (a, b) in marks[i] ?? const <(int, int)>[])
                      (a - u.start, b - u.start),
                  ],
                  TextStyle(
                    backgroundColor: c.withValues(alpha: .18),
                    fontWeight: FontWeight.w600,
                  ),
                ),
                style: context.texts.bodyMedium!.copyWith(height: 1.6),
              ),
            ),
          ),
    ];
  }

  Widget _label(BuildContext context, ColorScheme scheme, String text) => Text(
    text,
    style: context.texts.labelMedium!.copyWith(
      color: scheme.onSurfaceVariant,
      fontWeight: FontWeight.w700,
    ),
  );

  /// 完整正向词,原样排(换行、标点都不动),相对上一轮新增的带底色 —— 上面刚看完
  /// 「多了什么」,这里要能一眼认出它们落在整串的哪个位置。改过的句子只标改掉的词。
  Widget _fullPrompt(
    BuildContext context,
    ColorScheme scheme,
    ProposalPage page,
    ChangedWords words,
  ) {
    final ranges = [
      for (final (i, u) in page.diff.added.indexed)
        ...(words.added[i] ?? [(u.start, u.end)]),
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    return SelectableText.rich(
      _marked(
        page.positive,
        ranges,
        TextStyle(
          backgroundColor: scheme.primaryContainer,
          color: scheme.onPrimaryContainer,
          fontWeight: FontWeight.w600,
        ),
      ),
      style: context.texts.bodyMedium!.copyWith(
        color: scheme.onSurfaceVariant,
        height: 1.85,
      ),
    );
  }
}

/// [text] 里 [ranges](按起点排好、互不重叠)那几段套上 [mark],其余原样。
TextSpan _marked(String text, List<(int, int)> ranges, TextStyle mark) {
  final spans = <TextSpan>[];
  var at = 0;
  for (final (a, b) in ranges) {
    if (a < at || b > text.length) continue;
    if (a > at) spans.add(TextSpan(text: text.substring(at, a)));
    spans.add(TextSpan(text: text.substring(a, b), style: mark));
    at = b;
  }
  if (at < text.length) spans.add(TextSpan(text: text.substring(at)));
  return TextSpan(children: spans);
}

/// 「画面 N」胶囊。选中的实心主色,其余浅底;换选中时底色和字色一起渐变。
class _FramePill extends StatelessWidget {
  const _FramePill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final reduced = Motion.reduced(context);
    final duration = reduced ? Duration.zero : Motion.fast;
    return Semantics(
      button: true,
      selected: selected,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: AnimatedContainer(
          duration: duration,
          curve: Motion.standard,
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
          decoration: BoxDecoration(
            color: selected ? scheme.primary : scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(99),
          ),
          child: AnimatedDefaultTextStyle(
            duration: duration,
            curve: Motion.standard,
            style: context.texts.labelMedium!.copyWith(
              color: selected ? scheme.onPrimary : scheme.onSurfaceVariant,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
            child: Text(label),
          ),
        ),
      ),
    );
  }
}

/// 翻页时原地换掉的小件(标题栏读数、对比说明):旧的先淡走,新的稍后浮上来。
class _Swap extends StatelessWidget {
  const _Swap({
    required this.id,
    required this.child,
    this.alignment = Alignment.centerRight,
  });

  final int id;
  final Widget child;
  final Alignment alignment;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
    duration: Motion.fast,
    reverseDuration: Motion.quick,
    switchInCurve: const Interval(.3, 1, curve: Motion.emphasized),
    switchOutCurve: Curves.easeIn,
    transitionBuilder: FadeRise.transition(dy: .2),
    layoutBuilder: (current, previous) =>
        Stack(alignment: alignment, children: [...previous, ?current]),
    child: KeyedSubtree(key: ValueKey(id), child: child),
  );
}
