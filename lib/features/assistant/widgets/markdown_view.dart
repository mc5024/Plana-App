/// AI 回复的 Markdown 渲染:GitHub 风格(GFM)全套 —— 标题、粗斜体、删除线、行内代码、
/// 代码块、引用、有序 / 无序 / 任务列表(可嵌套)、表格、分割线、链接、自动链接、脚注、
/// emoji 短码、`> [!NOTE]` 提示块。
///
/// 解析交给 dart-lang 官方的 `package:markdown`(和 GitHub 同一套规则),这里只管把语法树
/// 画成 Flutter 组件,样式全部取自主题,深浅色、助手字号都跟着走。代码块和行内代码沿用
/// 原来那套「点一下就复制」—— 那里头装的往往就是用户要拿走的 tag。
///
/// 流式输出时代码围栏常常还没收尾:先替它补上收尾再解析,剩下的照样当代码显示,
/// 不会一下子把后面整段都变成字面的反引号。
library;

import 'package:flutter/gestures.dart' show TapGestureRecognizer;
import 'package:flutter/material.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:url_launcher/url_launcher.dart';

import '../../../core/theme/app_theme.dart';
import 'reply_body.dart' show CodeBlock, copyText;

/// 看起来像 Markdown 的字符。一个都没有就直接一个 Text,别为最常见的情况搭语法树。
final _mdHint = RegExp(
  r'[`*_#>|\[~<:]|^\s*(?:[-+]|\d+[.)])\s|^\s*-{3,}\s*$|https?://|www\.',
  multiLine: true,
);

/// 行首的代码围栏(``` 或 ~~~)。
final _fenceLine = RegExp(r'^ {0,3}(`{3,}|~{3,})');

/// 没收尾的代码围栏补上收尾,流到一半时后面那截照样按代码显示。
String closeOpenFence(String text) {
  String? open;
  for (final line in text.split('\n')) {
    final m = _fenceLine.firstMatch(line);
    if (m == null) continue;
    final fence = m[1]!;
    if (open == null) {
      open = fence;
    } else if (fence[0] == open[0] &&
        fence.length >= open.length &&
        line.trim() == fence) {
      open = null;
    }
  }
  return open == null ? text : '$text\n$open';
}

/// 解析成语法树(GFM)。
List<md.Node> parseMarkdown(String text) => md.Document(
  extensionSet: md.ExtensionSet.gitHubWeb,
  encodeHtml: false,
).parseLines(closeOpenFence(text).replaceAll('\r\n', '\n').split('\n'));

class MarkdownView extends StatefulWidget {
  const MarkdownView(this.text, {super.key, required this.style});

  final String text;

  /// 正文样式(字号、行高来自助手设置)。
  final TextStyle style;

  @override
  State<MarkdownView> createState() => _MarkdownViewState();
}

class _MarkdownViewState extends State<MarkdownView> {
  /// 链接的点击识别器:每次重建都换一批,旧的统一释放。
  final _taps = <TapGestureRecognizer>[];

  void _release() {
    for (final t in _taps) {
      t.dispose();
    }
    _taps.clear();
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _release();
    final text = widget.text;
    if (!_mdHint.hasMatch(text)) return Text(text, style: widget.style);
    final nodes = parseMarkdown(text);
    return _Renderer(context, widget.style, _taps).blocks(nodes);
  }
}

/// 把一棵语法树画出来。块级元素纵向排,段落里的行内元素拼成一个 Text.rich。
class _Renderer {
  _Renderer(this.context, this.base, this.taps);

  final BuildContext context;
  final TextStyle base;
  final List<TapGestureRecognizer> taps;

  ColorScheme get scheme => context.scheme;
  double get size => base.fontSize ?? 14;

  static const _inlineTags = {
    'strong',
    'em',
    'del',
    'code',
    'a',
    'img',
    'br',
    'sup',
    'sub',
    'span',
    'input',
  };

  static bool _isInline(md.Node n) =>
      n is md.Text || (n is md.Element && _inlineTags.contains(n.tag));

  /// 一串块级节点 → 纵向排开,块与块之间留一点距离。
  Widget blocks(List<md.Node> nodes, {TextStyle? style, double gap = 8}) {
    final s = style ?? base;
    final out = <Widget>[];
    final run = <md.Node>[];
    void flushRun() {
      if (run.isEmpty) return;
      final spans = inline(List.of(run), s);
      run.clear();
      if (spans.isEmpty) return;
      out.add(Text.rich(TextSpan(style: s, children: spans)));
    }

    for (final n in nodes) {
      if (_isInline(n)) {
        run.add(n);
        continue;
      }
      flushRun();
      if (n is md.Element) {
        final w = block(n, s);
        if (w != null) out.add(w);
      }
    }
    flushRun();
    if (out.length == 1) return out.single;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < out.length; i++) ...[
          if (i > 0) SizedBox(height: gap),
          out[i],
        ],
      ],
    );
  }

  Widget? block(md.Element e, TextStyle s) {
    switch (e.tag) {
      case 'p':
        final spans = inline(e.children ?? const [], s);
        if (spans.isEmpty) return null;
        return Text.rich(TextSpan(style: s, children: spans));
      case 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6':
        final level = int.parse(e.tag.substring(1));
        final scale = const [1.45, 1.3, 1.15, 1.05, 1.0, .95][level - 1];
        final hs = s.copyWith(
          fontSize: size * scale,
          fontWeight: level <= 2 ? FontWeight.w800 : FontWeight.w700,
          height: 1.35,
          color: level == 6 ? scheme.onSurfaceVariant : null,
        );
        return Padding(
          padding: EdgeInsets.only(top: level <= 2 ? 4 : 2),
          child: Text.rich(
            TextSpan(style: hs, children: inline(e.children ?? const [], hs)),
          ),
        );
      case 'pre':
        return CodeBlock(_codeOf(e), size: size - 1);
      case 'blockquote':
        return _Quote(
          color: scheme.outlineVariant,
          child: blocks(
            e.children ?? const [],
            style: s.copyWith(color: scheme.onSurfaceVariant),
            gap: 6,
          ),
        );
      case 'ul' || 'ol':
        return _list(e, s);
      case 'hr':
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
        );
      case 'table':
        return _table(e, s);
      case 'div' when (e.attributes['class'] ?? '').contains('markdown-alert'):
        return _alert(e, s);
      case 'section':
        // 脚注:一条细线隔开,字小一号
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Divider(height: 12, thickness: 1, color: scheme.outlineVariant),
            blocks(
              e.children ?? const [],
              style: s.copyWith(
                fontSize: size - 2,
                color: scheme.onSurfaceVariant,
              ),
              gap: 4,
            ),
          ],
        );
      default:
        final kids = e.children;
        if (kids == null || kids.isEmpty) return null;
        return blocks(kids, style: s);
    }
  }

  static String _codeOf(md.Element pre) {
    final t = pre.textContent;
    return t.endsWith('\n') ? t.substring(0, t.length - 1) : t;
  }

  /// 列表:左边一列记号(圆点 / 序号 / 勾选框),右边内容;嵌套的照样缩进。
  Widget _list(md.Element e, TextStyle s, {int depth = 0}) {
    final ordered = e.tag == 'ol';
    final start = int.tryParse(e.attributes['start'] ?? '') ?? 1;
    final items = [
      for (final c in e.children ?? const <md.Node>[])
        if (c is md.Element && c.tag == 'li') c,
    ];
    final markW = ordered ? size * 1.6 : size * 1.1;
    final rows = <Widget>[];
    for (final (i, li) in items.indexed) {
      final kids = List.of(li.children ?? const <md.Node>[]);
      // 任务列表:勾选框是第一个子节点(或第一段里的第一个)
      bool? checked;
      md.Element? box;
      final first = kids.firstOrNull;
      if (first is md.Element && first.tag == 'input') {
        box = first;
      } else if (first is md.Element && first.tag == 'p') {
        final inner = first.children?.firstOrNull;
        if (inner is md.Element && inner.tag == 'input') {
          box = inner;
          first.children!.removeAt(0);
        }
      }
      if (box != null) {
        checked = box.attributes.containsKey('checked');
        kids.remove(box);
      }
      final Widget mark = checked != null
          ? Icon(
              checked ? Icons.check_box : Icons.check_box_outline_blank,
              size: size + 2,
              color: checked ? scheme.primary : scheme.outline,
            )
          : ordered
          ? Text(
              '${start + i}.',
              style: s.copyWith(
                color: scheme.onSurfaceVariant,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            )
          : Padding(
              padding: EdgeInsets.only(top: size * .62),
              child: Container(
                width: 5,
                height: 5,
                decoration: BoxDecoration(
                  color: depth == 0 ? scheme.onSurfaceVariant : null,
                  border: depth == 0
                      ? null
                      : Border.all(color: scheme.onSurfaceVariant),
                  shape: depth >= 2 ? BoxShape.rectangle : BoxShape.circle,
                ),
              ),
            );
      final body = <Widget>[];
      final run = <md.Node>[];
      void flush() {
        if (run.isEmpty) return;
        final spans = inline(List.of(run), s);
        run.clear();
        if (spans.isNotEmpty) {
          body.add(Text.rich(TextSpan(style: s, children: spans)));
        }
      }

      for (final k in kids) {
        if (_isInline(k)) {
          run.add(k);
        } else if (k is md.Element && (k.tag == 'ul' || k.tag == 'ol')) {
          flush();
          body.add(_list(k, s, depth: depth + 1));
        } else if (k is md.Element) {
          flush();
          if (block(k, s) case final w?) body.add(w);
        }
      }
      flush();
      rows.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: markW + (checked != null ? 6 : 0),
              child: Align(
                alignment: Alignment.topLeft,
                child: Padding(
                  padding: EdgeInsets.only(top: checked != null ? 2 : 0),
                  child: mark,
                ),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var j = 0; j < body.length; j++) ...[
                    if (j > 0) const SizedBox(height: 4),
                    body[j],
                  ],
                ],
              ),
            ),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) const SizedBox(height: 3),
          rows[i],
        ],
      ],
    );
  }

  /// 表格:宽了就横着滑,不把气泡撑破。表头加粗、底色浅一档。
  Widget _table(md.Element e, TextStyle s) {
    final rows = <(md.Element, bool)>[];
    for (final part in e.children ?? const <md.Node>[]) {
      if (part is! md.Element) continue;
      for (final tr in part.children ?? const <md.Node>[]) {
        if (tr is md.Element && tr.tag == 'tr') {
          rows.add((tr, part.tag == 'thead'));
        }
      }
    }
    if (rows.isEmpty) return const SizedBox.shrink();
    final cols = rows
        .map((r) => r.$1.children?.length ?? 0)
        .fold(0, (a, b) => a > b ? a : b);
    final cellStyle = s.copyWith(fontSize: size - 1, height: 1.45);
    TextAlign align(md.Element cell) => switch (cell.attributes['align']) {
      'center' => TextAlign.center,
      'right' => TextAlign.right,
      _ => TextAlign.left,
    };
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          border: TableBorder.all(color: scheme.outlineVariant, width: .8),
          children: [
            for (final (tr, head) in rows)
              TableRow(
                decoration: head
                    ? BoxDecoration(color: scheme.surfaceContainerHigh)
                    : null,
                children: [
                  for (var c = 0; c < cols; c++)
                    if (_cellAt(tr, c) case final cell?)
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 240),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 6,
                          ),
                          child: Text.rich(
                            TextSpan(
                              style: head
                                  ? cellStyle.copyWith(
                                      fontWeight: FontWeight.w700,
                                    )
                                  : cellStyle,
                              children: inline(
                                cell.children ?? const [],
                                head
                                    ? cellStyle.copyWith(
                                        fontWeight: FontWeight.w700,
                                      )
                                    : cellStyle,
                              ),
                            ),
                            textAlign: align(cell),
                          ),
                        ),
                      )
                    else
                      const SizedBox.shrink(),
                ],
              ),
          ],
        ),
      ),
    );
  }

  static md.Element? _cellAt(md.Element tr, int c) {
    final kids = tr.children;
    if (kids == null || c >= kids.length) return null;
    final cell = kids[c];
    return cell is md.Element ? cell : null;
  }

  /// GitHub 的 `> [!NOTE]` 这类提示块:左边一条色带 + 图标标题。
  Widget _alert(md.Element e, TextStyle s) {
    final cls = e.attributes['class'] ?? '';
    final (icon, color) = switch (cls) {
      _ when cls.contains('-tip') => (Icons.lightbulb_outline, scheme.tertiary),
      _ when cls.contains('-important') => (
        Icons.campaign_outlined,
        scheme.secondary,
      ),
      _ when cls.contains('-warning') => (
        Icons.warning_amber_rounded,
        Colors.orange,
      ),
      _ when cls.contains('-caution') => (Icons.report_outlined, scheme.error),
      _ => (Icons.info_outline, scheme.primary),
    };
    final kids = List.of(e.children ?? const <md.Node>[]);
    String title = '';
    if (kids.firstOrNull case final md.Element t
        when t.attributes['class'] == 'markdown-alert-title') {
      title = t.textContent;
      kids.removeAt(0);
    }
    // 解析器给的标题是英文,中文界面换成中文
    if (Localizations.localeOf(context).languageCode == 'zh') {
      title = switch (cls) {
        _ when cls.contains('-tip') => '提示',
        _ when cls.contains('-important') => '重要',
        _ when cls.contains('-warning') => '注意',
        _ when cls.contains('-caution') => '警告',
        _ => '说明',
      };
    }
    return _Quote(
      color: color,
      tint: color.withValues(alpha: .07),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: size + 1, color: color),
              const SizedBox(width: 6),
              Text(
                title,
                style: s.copyWith(color: color, fontWeight: FontWeight.w700),
              ),
            ],
          ),
          if (kids.isNotEmpty) ...[
            const SizedBox(height: 4),
            blocks(kids, style: s, gap: 6),
          ],
        ],
      ),
    );
  }

  // ---- 行内 ----

  List<InlineSpan> inline(List<md.Node> nodes, TextStyle s) {
    final out = <InlineSpan>[];
    for (final n in nodes) {
      if (n is md.Text) {
        // 表格里常见的 <br> 是换行;别的内联 HTML 原样当字显示
        out.add(
          TextSpan(
            text: n.text.replaceAll(
              RegExp(r'<br\s*/?>', caseSensitive: false),
              '\n',
            ),
          ),
        );
        continue;
      }
      if (n is! md.Element) continue;
      final kids = n.children ?? const <md.Node>[];
      switch (n.tag) {
        case 'strong':
          final st = s.copyWith(fontWeight: FontWeight.w700);
          out.add(TextSpan(style: st, children: inline(kids, st)));
        case 'em':
          final st = s.copyWith(fontStyle: FontStyle.italic);
          out.add(TextSpan(style: st, children: inline(kids, st)));
        case 'del':
          final st = s.copyWith(
            decoration: TextDecoration.lineThrough,
            color: scheme.onSurfaceVariant,
          );
          out.add(TextSpan(style: st, children: inline(kids, st)));
        case 'code':
          out.add(_inlineCode(n.textContent, s));
        case 'br':
          out.add(const TextSpan(text: '\n'));
        case 'sup' || 'sub':
          // 很多字体没有上下标字形,字号缩小再挪一挪位置,哪种字体都一样
          final small = s.copyWith(
            fontSize: size * .7,
            height: 1,
            color: n.tag == 'sup' ? scheme.primary : s.color,
          );
          out.add(
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: Transform.translate(
                offset: Offset(0, n.tag == 'sup' ? -size * .35 : size * .25),
                child: Text.rich(
                  TextSpan(style: small, children: inline(kids, small)),
                ),
              ),
            ),
          );
        case 'a':
          // 脚注里那个「↩」回链在这儿没处可回,不画
          if ((n.attributes['class'] ?? '').contains('backref')) continue;
          final href = n.attributes['href'] ?? '';
          final uri = Uri.tryParse(href);
          final web =
              uri != null && (uri.isScheme('http') || uri.isScheme('https'));
          final st = web
              ? s.copyWith(
                  color: scheme.primary,
                  decoration: TextDecoration.underline,
                  decorationColor: scheme.primary.withValues(alpha: .4),
                )
              : s;
          TapGestureRecognizer? tap;
          if (web) {
            tap = TapGestureRecognizer()
              ..onTap = () =>
                  launchUrl(uri, mode: LaunchMode.externalApplication);
            taps.add(tap);
          }
          out.add(
            TextSpan(style: st, recognizer: tap, children: inline(kids, st)),
          );
        case 'img':
          // 不在气泡里拉网络图:显示成一个可点的链接
          final src = n.attributes['src'] ?? '';
          final alt = n.attributes['alt'] ?? '';
          final uri = Uri.tryParse(src);
          TapGestureRecognizer? tap;
          if (uri != null && (uri.isScheme('http') || uri.isScheme('https'))) {
            tap = TapGestureRecognizer()
              ..onTap = () =>
                  launchUrl(uri, mode: LaunchMode.externalApplication);
            taps.add(tap);
          }
          out.add(
            TextSpan(
              text: '🖼 ${alt.isEmpty ? src : alt}',
              recognizer: tap,
              style: s.copyWith(color: scheme.primary),
            ),
          );
        case 'input':
          break;
        default:
          out.addAll(inline(kids, s));
      }
    }
    return out;
  }

  InlineSpan _inlineCode(String code, TextStyle s) => WidgetSpan(
    alignment: PlaceholderAlignment.middle,
    child: Material(
      color: scheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(5),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => copyText(context, code),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
          child: Text(
            code,
            style: mono(
              context,
              size: (s.fontSize ?? size) - 1.5,
              weight: FontWeight.w500,
            ).copyWith(color: s.color),
          ),
        ),
      ),
    ),
  );
}

/// 引用 / 提示块:左边一条竖线。
class _Quote extends StatelessWidget {
  const _Quote({required this.color, required this.child, this.tint});

  final Color color;
  final Color? tint;
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.fromLTRB(11, 4, 8, 4),
    decoration: BoxDecoration(
      color: tint,
      border: Border(left: BorderSide(color: color, width: 3)),
      borderRadius: tint == null
          ? null
          : const BorderRadius.horizontal(right: Radius.circular(8)),
    ),
    child: child,
  );
}
