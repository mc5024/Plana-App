import 'package:flutter/material.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/theme/editor_theme.dart';
import '../data/suggestions.dart' show transCacheRev;
import '../editor_models.dart';

/// 富文本域基准样式。行高留高(2.0)给下方翻译预留空间。
/// letterSpacing 必须显式钉 0:TextField 会把主题 titleMedium(M3 带
/// letterSpacing .15)merge 进来,注音层布局却无主题——每字符差 .15px,
/// 累积到临界行翻转断行点,断行一漂整行注音错位(真机截图踩过)。
const TextStyle kEditorBaseStyle = TextStyle(
  fontSize: 16,
  height: 2.0,
  fontWeight: FontWeight.w500,
  letterSpacing: 0,
);

// ---- tag 宽度补偿(web chip 的 max(英文宽, 译文宽) 定总宽,移植到字符串模型)----
// 译文比词宽时,给词尾逗号动态加 letterSpacing 把下一词推开——注音地皮恒足,
// 相邻译文不再重叠。TextField 与注音/圈框层共用同一间距,布局始终同构。

/// 注音字号(与 _FuriganaPainter 的 _transSize 一致,宽度测量用)。
const TextStyle kTransMeasureStyle = TextStyle(fontSize: 9.5, height: 1);

final _widthCache = <Object, double>{};

double _textWidth(String s, TextStyle style, TextScaler scaler) {
  final fontSize = style.fontSize ?? 14.0;
  final key = (
    fontSize,
    scaler.scale(fontSize),
    style.fontWeight,
    style.fontFamily,
    style.letterSpacing,
    s,
  );
  final hit = _widthCache[key];
  if (hit != null) return hit;
  final tp = TextPainter(
    text: TextSpan(text: s, style: style),
    textDirection: TextDirection.ltr,
    textScaler: scaler,
  )..layout();
  final w = tp.width;
  tp.dispose();
  if (_widthCache.length > 6000) _widthCache.clear();
  return _widthCache[key] = w;
}

Map<int, double> tagExtraSpacingFromToks(
  String text,
  List<Tok> toks,
  TextScaler scaler, {
  TextStyle base = kEditorBaseStyle,
}) {
  final out = <int, double>{};
  for (final t in toks) {
    final tr = t.trans;
    if (tr == null || tr.isEmpty || t.segEnd <= t.segStart) continue;
    final segW = _textWidth(text.substring(t.segStart, t.segEnd), base, scaler);
    final transW = _textWidth(tr, kTransMeasureStyle, scaler);
    final extra = transW - segW;
    if (extra > 0) out[t.segEnd - 1] = extra;
  }
  return out;
}

/// 需要补偿的字符下标(**词段最后一个字符**)→ 额外 letterSpacing。
/// 附着词尾字符:词内不可断行,断行器把「词+译文预算」当整体处理——
/// 行尾放不下就整词(带译文)折到下一行,译文永不出屏。
/// [base] 必须与 TextField 实际渲染样式同字号,否则补偿量对不上。
Map<int, double> tagExtraSpacing(
  String text,
  TextScaler scaler, {
  TextStyle base = kEditorBaseStyle,
}) => tagExtraSpacingFromToks(text, parseToks(text), scaler, base: base);

/// 布局同构 span(注音/圈框/排序层测量用):基准样式 + 已有间距表。
TextSpan measureSpanFromSpacing(
  String text,
  Map<int, double> spacing, {
  TextStyle base = kEditorBaseStyle,
}) {
  if (spacing.isEmpty) {
    return TextSpan(text: text, style: base);
  }
  final children = <InlineSpan>[];
  var start = 0;
  for (final k in spacing.keys.toList()..sort()) {
    if (k > start) children.add(TextSpan(text: text.substring(start, k)));
    children.add(
      TextSpan(
        text: text[k],
        style: TextStyle(letterSpacing: spacing[k]),
      ),
    );
    start = k + 1;
  }
  if (start < text.length) children.add(TextSpan(text: text.substring(start)));
  return TextSpan(style: base, children: children);
}

/// 布局同构 span(注音/圈框/排序层测量用):基准样式 + 同款间距。
TextSpan measureSpan(
  String text,
  TextScaler scaler, {
  TextStyle base = kEditorBaseStyle,
}) => measureSpanFromSpacing(
  text,
  tagExtraSpacing(text, scaler, base: base),
  base: base,
);

/// 光标驱动编辑器的文本控制器:文本含原样权重语法(`N::tag::`/`{}`/`[]`),
/// [buildTextSpan] 按 token 做文字着色:禁用灰+删除线,`::`/括号等记号淡显 45%。
/// 权重底色由 AnnotatedField 的权重底色绘制层负责。
/// 只改颜色不改字号字重,与绘制层布局一致。
class RichTagController extends TextEditingController {
  RichTagController({super.text});

  /// 注音翻译开关(编辑器设置)。关掉时不再做译文宽度补偿——
  /// 注音层同时被 AnnotatedField 摘除,无布局同构需求。
  bool showTrans = true;

  int _refreshTick = 0;

  /// 外部显式调用 [refresh] 的递增序号,供叠层区分内容刷新与光标移动。
  int get refreshTick => _refreshTick;

  String? _parsedText;
  int _parsedRev = -1;
  List<Tok> _cachedToks = const [];
  List<WeightSpan> _cachedSpans = const [];

  String? _spacingText;
  int _spacingRev = -1;
  Object? _spacingStyleKey;
  TextScaler? _spacingScaler;
  Map<int, double> _cachedSpacing = const {};

  /// 按当前文本与翻译缓存版本复用 token / 权重区间解析结果。
  (List<Tok>, List<WeightSpan>) parsedFor(String t) {
    final rev = transCacheRev;
    if (_parsedText == t && _parsedRev == rev) {
      return (_cachedToks, _cachedSpans);
    }
    final spans = <WeightSpan>[];
    final toks = parseToks(t, weightSpans: spans);
    _parsedText = t;
    _parsedRev = rev;
    _cachedToks = toks;
    _cachedSpans = spans;
    return (toks, spans);
  }

  static Object _layoutStyleKey(TextStyle s) => (
    s.fontSize,
    s.fontWeight,
    s.fontFamily,
    s.letterSpacing,
    s.height,
  );

  /// 按当前文本、字号与缩放因子复用译文宽度补偿表。
  Map<int, double> spacingFor(
    String t,
    TextScaler scaler, {
    required TextStyle base,
    required bool enabled,
  }) {
    if (!enabled) return const <int, double>{};
    final rev = transCacheRev;
    final styleKey = _layoutStyleKey(base);
    if (_spacingText == t &&
        _spacingRev == rev &&
        _spacingStyleKey == styleKey &&
        _spacingScaler == scaler) {
      return _cachedSpacing;
    }
    final (toks, _) = parsedFor(t);
    final spacing = tagExtraSpacingFromToks(t, toks, scaler, base: base);
    _spacingText = t;
    _spacingRev = rev;
    _spacingStyleKey = styleKey;
    _spacingScaler = scaler;
    _cachedSpacing = spacing;
    return spacing;
  }

  /// 文本没变但外部数据到了(翻译缓存灌注完成)时手动触发重建/重绘。
  void refresh() {
    _refreshTick++;
    notifyListeners();
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final base = style ?? kEditorBaseStyle;
    final scheme = context.scheme;
    final pal = context.editor;
    final t = text;
    final (toks, spans) = parsedFor(t);
    final spacing = spacingFor(
      t,
      MediaQuery.textScalerOf(context),
      base: base,
      enabled: showTrans,
    );

    // 组权重记号(词条之外的 `1.2::`/`::`/`{`/`}`):按组方向着色,
    // 不再混同于逗号的灰。取覆盖该字符的最内层权重区间定方向。
    Color? groupMarkColor(int k) {
      final ch = t[k];
      final isMark =
          ch == '{' ||
          ch == '}' ||
          ch == '[' ||
          ch == ']' ||
          ch == ':' ||
          ch == '-' ||
          ch == '.' ||
          (ch.codeUnitAt(0) >= 0x30 && ch.codeUnitAt(0) <= 0x39);
      if (!isMark) return null;
      WeightSpan? best;
      for (final s in spans) {
        if (k >= s.start && k < s.end) {
          if (best == null || s.end - s.start < best.end - best.start) {
            best = s;
          }
        }
      }
      if (best == null || (best.mult - 1).abs() < 0.0001) return null;
      return best.mult > 1 ? pal.weightUp : pal.weightDown;
    }

    // 逐字符着色:token 内=正文色(记号淡一档),token 外=分隔色
    final children = <InlineSpan>[];
    final buf = StringBuffer();
    Color? curColor;
    var curStrike = false;
    var ti = 0;

    void flush() {
      if (buf.isEmpty) return;
      children.add(
        TextSpan(
          text: buf.toString(),
          style: base.copyWith(
            color: curColor,
            decoration: curStrike ? TextDecoration.lineThrough : null,
            decorationColor: curColor,
            // 划线加粗:1px 的细线在正文字号下几乎看不见
            decorationThickness: curStrike ? 2 : null,
          ),
        ),
      );
      buf.clear();
    }

    for (var k = 0; k < t.length; k++) {
      while (ti < toks.length && toks[ti].segEnd <= k) {
        ti++;
      }
      final inTok =
          ti < toks.length && k >= toks[ti].segStart && k < toks[ti].segEnd;
      Color c;
      var strike = false;
      if (!inTok) {
        // 逗号/空隙灰;组权重记号按组方向着色
        c = groupMarkColor(k) ?? scheme.outline;
      } else {
        final tok = toks[ti];
        final ch = t[k];
        final marker =
            ch == ':' ||
            ch == '{' ||
            ch == '}' ||
            ch == '[' ||
            ch == ']' ||
            ch == '~';
        // 禁用要**一眼看得出来**。原先只降到 onSurfaceVariant,那个色和正常
        // 正文差得太少,加一道细划线基本看不出区别(实测反馈)。改成 outline
        // (最暗的那档前景色),配合加粗的划线和底下那层灰色带,三样一起说。
        final tc = tok.disabled ? scheme.outline : scheme.onSurface;
        c = marker ? tc.withValues(alpha: tok.disabled ? .3 : .45) : tc;
        strike = tok.disabled;
      }
      final sp = spacing[k];
      if (sp != null) {
        // 宽度补偿的词尾字符:独立 span 携带 letterSpacing(把下一词推开)
        flush();
        children.add(
          TextSpan(
            text: t[k],
            style: base.copyWith(
              color: c,
              decoration: strike ? TextDecoration.lineThrough : null,
              decorationColor: c,
              decorationThickness: strike ? 2 : null,
              letterSpacing: sp,
            ),
          ),
        );
        curColor = c;
        curStrike = strike;
        continue;
      }
      if (c != curColor || strike != curStrike) {
        flush();
        curColor = c;
        curStrike = strike;
      }
      buf.write(t[k]);
    }
    flush();

    return TextSpan(style: base, children: children);
  }
}
