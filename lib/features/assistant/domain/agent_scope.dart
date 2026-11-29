/// Agent 能动哪些东西([AgentField]),以及它自己定的尺寸 / 连续出图怎么读、怎么判免费。
///
/// 思路照 pi 的 `beforeToolCall`:AI 想做的事先过一道闸 —— 用户锁住的字段直接不让写,
/// 花点数的尺寸 / 连出要用户在对话里点「允许」才生效。闸在本机,模型绕不过去:
/// 系统提示里说一遍是给模型省事,真正拦的是这里。
library;

import '../../generate/res_rules.dart'
    show
        classifyPixels,
        clampToMaxPixels,
        PixelTier,
        scaleToFree,
        snapDim,
        kMinDim,
        kMaxDim;

/// AI 能改的一样东西。工具页「AI 能看、能改什么」一项一个,默认全开。
enum AgentField {
  /// 正向提示词(主体 + 分区)。
  positive,

  /// 负向提示词。
  negative,

  /// 角色分区与站位。
  characters,

  /// 画面尺寸(只在免费档内自己定,大图要授权)。
  size,

  /// 连续出图(一次给出多张 / 多个变体)。
  batch;

  /// 提示词本身(正面 / 负面 / 角色):除了能不能改,还能选给不给 AI 看。
  bool get isPrompt => kPromptFields.contains(this);
}

/// 提示词那三样。工具页里一项三档([FieldAccess]),其余几样只有开关。
const kPromptFields = [
  AgentField.positive,
  AgentField.negative,
  AgentField.characters,
];

/// 提示词一项对 AI 开放到哪一步。
enum FieldAccess {
  /// 看得见、能改(默认)。
  edit,

  /// 看得见、不能改:导入 / 生成时照创作页,画布自动带给 AI 好让它照抄。
  view,

  /// 不发给 AI,也不让它改:画布里这一项整个拿掉,导入 / 生成时照创作页。
  hidden,
}

/// 一次最多连出几张。NAI 一张张排队出,太多了手机挂着也难熬。
const kMaxAgentBatch = 16;

/// 尺寸的几个叫法 → 宽高。都在免费档以内(≤ 1024×1024 像素)。
const kNamedSizes = <String, (int, int)>{
  'portrait': (832, 1216),
  'landscape': (1216, 832),
  'square': (1024, 1024),
  'cinemascope': (1536, 640),
  'wide': (1536, 640),
  'tall': (640, 1536),
};

/// AI 写的尺寸 → 64 对齐、单边夹在范围内的宽高;认不出返回 null。
///
/// 认 `"832x1216"` / `"832×1216"` / `"832*1216"`、[kNamedSizes] 里的名字(不分大小写),
/// 以及出图块里分开写的 `width` / `height`。
(int, int)? parseDrawSize(Object? size, {Object? width, Object? height}) {
  int? n(Object? v) => switch (v) {
    num() => v.round(),
    String() => int.tryParse(v.trim()),
    _ => null,
  };
  (int, int)? clean(int? w, int? h) {
    if (w == null || h == null || w <= 0 || h <= 0) return null;
    return withinBudget(
      snapDim(w).clamp(kMinDim, kMaxDim),
      snapDim(h).clamp(kMinDim, kMaxDim),
    );
  }

  if (size is String) {
    final s = size.trim().toLowerCase();
    if (kNamedSizes[s] case final named?) return named;
    final m = RegExp(r'^(\d{2,4})\s*[x×*,]\s*(\d{2,4})$').firstMatch(s);
    if (m != null) return clean(int.parse(m[1]!), int.parse(m[2]!));
  }
  if (size is Map) return clean(n(size['width']), n(size['height']));
  return clean(n(width), n(height));
}

/// 这个尺寸在不在免费档(像素 ≤ 1024×1024)。步数、Opus 与否另算,见出图费用估算。
bool isFreeSize(int w, int h) => classifyPixels(w, h) == PixelTier.free;

/// 超出像素预算的按比例缩回预算以内,其余原样。
(int, int) withinBudget(int w, int h) {
  final c = clampToMaxPixels(w, h);
  return (c.w, c.h);
}

/// 同比例缩到免费档。
(int, int) freeSizeOf(int w, int h) {
  final f = scaleToFree(w, h);
  return (f.w, f.h);
}

/// AI 的提议里一件要用户点头的事走到哪一步了。
enum Approval {
  /// 不需要问(免费、或者 AI 没要)。
  none,

  /// 等用户点。
  pending,

  /// 允许了。
  approved,

  /// 不允许:尺寸退回免费档 / 不连出。
  declined;

  bool get waiting => this == pending;

  static Approval of(Object? v) =>
      Approval.values.asNameMap()['$v'] ?? Approval.none;
}
