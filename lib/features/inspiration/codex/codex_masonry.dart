import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';

import 'codex_models.dart';

/// 瀑布流顶上横跨几列的一块(社区绘集的今日精选大图、活跃创作者)。
@immutable
class MasonryLead {
  const MasonryLead({required this.span, required this.height});

  /// 占几列。几块从左往右并排,这一行排不下就另起一行。
  final int span;

  /// 按这块实际的宽给高。
  final double Function(double width) height;
}

/// 瀑布流的版式。默认就是法典原来那样:卡片就是一张定比例的图,标题叠在图上。
@immutable
class MasonryStyle {
  const MasonryStyle({this.key, this.minAspect = 0, this.footer, this.leads});

  /// 版式的身份,变了缓存才作废([footer]、[leads] 是函数,比不出相等)。
  final Object? key;

  /// 图的宽高比下限:更瘦长的竖图按这个比例裁,一张长图不至于占掉大半屏。
  final double minAspect;

  /// 图下文字区的高(按列宽给);null = 文字叠在图上,不占高。
  final double Function(double columnWidth)? footer;

  /// 按列数给顶上那几块;它们占下标 0..n-1,词条从 n 起。
  final List<MasonryLead> Function(int cols)? leads;
}

/// 法典浏览器的瀑布流几何:按顺序把每条词条塞进当时最矮的一列(一样矮取靠左),
/// 卡片高 = 列宽 / 封面比例(+ 图下文字区),上下左右都隔 [gap]。
/// 版式给了顶上的横跨块时先排它们,词条再从最矮的列接着往下排 ——
/// 宽屏上精选大图占左半边,右半边排完创作者就接着排卡片,和大图底边自然齐平。
///
/// 卡片高度不用布局就算得出来 —— 法典卡就是一张定比例的图,标题叠在图上 ——
/// 所以整批位置一次算好,交给 SliverGrid 按下标取。瀑布流这才能套用
/// `ZoomGridDelegate` 做逐格的几何插值:换列数时每一张从旧列、旧尺寸连续走到
/// 新列、新尺寸。原先两个 SliverList 并排的写法做不到这一点。
class CodexMasonryLayout extends SliverGridLayout {
  factory CodexMasonryLayout(
    List<CodexEntry> entries, {
    required int cols,
    required double width,
    required double gap,
    MasonryStyle style = const MasonryStyle(),
  }) {
    final leads = style.leads?.call(cols) ?? const <MasonryLead>[];
    final l = leads.length;
    final n = l + entries.length;
    final colW = math.max(0.0, (width - gap * (cols - 1)) / cols);
    final footer = style.footer?.call(colW) ?? 0;
    final col = Uint8List(n), span = Uint8List(n);
    final top = Float64List(n), height = Float64List(n), reach = Float64List(n);
    final next = List<double>.filled(cols, 0); // 每列下一张的顶边
    var far = 0.0;
    // 横跨块:顶边取所占几列里最低的那条,排完这几列一起抬到它底下。
    // 顶边仍单调不减(并排的同顶,换行的更低),二分照旧成立。
    var cursor = 0;
    for (var i = 0; i < l; i++) {
      final s = leads[i].span.clamp(1, cols);
      if (cursor + s > cols) cursor = 0;
      var t = 0.0;
      for (var k = cursor; k < cursor + s; k++) {
        t = math.max(t, next[k]);
      }
      final h = math.max(0.0, leads[i].height(s * colW + (s - 1) * gap));
      col[i] = cursor;
      span[i] = s;
      top[i] = t;
      height[i] = h;
      for (var k = cursor; k < cursor + s; k++) {
        next[k] = t + h + gap;
      }
      far = math.max(far, t + h);
      reach[i] = far;
      cursor += s;
    }
    for (var i = l; i < n; i++) {
      var c = 0;
      for (var k = 1; k < cols; k++) {
        if (next[k] < next[c]) c = k;
      }
      final aspect = math.max(entries[i - l].aspect, style.minAspect);
      final h = colW / aspect + footer;
      col[i] = c;
      span[i] = 1;
      top[i] = next[c];
      height[i] = h;
      next[c] += h + gap;
      far = math.max(far, top[i] + h);
      reach[i] = far;
    }
    return CodexMasonryLayout._(colW, gap, col, span, top, height, reach);
  }

  const CodexMasonryLayout._(
    this.columnWidth,
    this._gap,
    this._col,
    this._span,
    this._top,
    this._height,
    this._reach,
  );

  final double columnWidth;
  final double _gap;
  final Uint8List _col;

  /// 各条占几列(词条恒为 1,横跨块按版式)。
  final Uint8List _span;

  /// 各条顶边。**单调不减**:每条进的是当时最矮的那列,而列只会越排越高。
  final Float64List _top;
  final Float64List _height;

  /// 第 0..i 条里最靠下的底边。底边本身不单调(矮列里后来的一条可能比高列里
  /// 前面那条还靠上),取前缀最大才能二分。
  final Float64List _reach;

  /// 第一条底边越过 [offset] 的下标(再往前的都整个在它上方)。
  int _firstReachingPast(double offset) {
    var lo = 0, hi = _reach.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_reach[mid] > offset) {
        hi = mid;
      } else {
        lo = mid + 1;
      }
    }
    return lo;
  }

  /// 第一条顶边不早于 [offset] 的下标(从它起都整个在它下方)。
  int _firstStartingAt(double offset) {
    var lo = 0, hi = _top.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_top[mid] < offset) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  @override
  int getMinChildIndexForScrollOffset(double scrollOffset) =>
      _firstReachingPast(scrollOffset);

  @override
  int getMaxChildIndexForScrollOffset(double scrollOffset) {
    if (_top.isEmpty) return 0;
    // 兜底不小于同一位置的 min:RenderSliverGrid 断言末位不早于首位。正常视口下
    // 用不上 —— 要可见区矮过一道缝才会出现上下两段都够不着的空当。
    return math.min(
      _top.length - 1,
      math.max(
        _firstStartingAt(scrollOffset) - 1,
        _firstReachingPast(scrollOffset),
      ),
    );
  }

  @override
  SliverGridGeometry getGeometryForChildIndex(int index) {
    // 越界的下标 RenderSliverGrid 只拿来试探「还有没有下一个」,给个末尾的空格子
    if (index >= _top.length) {
      return SliverGridGeometry(
        scrollOffset: computeMaxScrollOffset(_top.length),
        crossAxisOffset: 0,
        mainAxisExtent: 0,
        crossAxisExtent: columnWidth,
      );
    }
    final s = _span[index];
    return SliverGridGeometry(
      scrollOffset: _top[index],
      crossAxisOffset: _col[index] * (columnWidth + _gap),
      mainAxisExtent: _height[index],
      crossAxisExtent: s * columnWidth + (s - 1) * _gap,
    );
  }

  @override
  double computeMaxScrollOffset(int childCount) =>
      _reach.isEmpty ? 0 : _reach.last;
}

/// 按列数给瀑布流几何,背后按(词条批次, 列数, 可用宽)缓存。
///
/// 缓存是必需的:换档过渡每帧要起点、目标两套布局,滚动时每帧也取一次;一本法典
/// 上万条,每帧现算就是每帧几十万字节的数组分配。换了一批词条(搜索、换分类、
/// 换法典都会给一份新列表)整份作废。
class CodexMasonry {
  CodexMasonry({required this.gap});

  final double gap;

  List<CodexEntry>? _batch;
  Object? _styleKey;
  final _layouts = <(int, double), CodexMasonryLayout>{};

  CodexMasonryLayout layout(
    List<CodexEntry> entries,
    int cols,
    double width, {
    MasonryStyle style = const MasonryStyle(),
  }) {
    if (!identical(entries, _batch) || style.key != _styleKey) {
      _batch = entries;
      _styleKey = style.key;
      _layouts.clear();
    }
    return _layouts[(cols, width)] ??= CodexMasonryLayout(
      entries,
      cols: cols,
      width: width,
      gap: gap,
      style: style,
    );
  }

  SliverGridDelegate delegate(
    List<CodexEntry> entries,
    int cols, {
    MasonryStyle style = const MasonryStyle(),
  }) => _MasonryDelegate(this, entries, cols, style);
}

class _MasonryDelegate extends SliverGridDelegate {
  const _MasonryDelegate(this.masonry, this.entries, this.cols, this.style);

  final CodexMasonry masonry;
  final List<CodexEntry> entries;
  final int cols;
  final MasonryStyle style;

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) =>
      masonry.layout(entries, cols, constraints.crossAxisExtent, style: style);

  @override
  bool shouldRelayout(_MasonryDelegate old) =>
      old.cols != cols ||
      !identical(old.entries, entries) ||
      !identical(old.masonry, masonry) ||
      old.style.key != style.key;
}
