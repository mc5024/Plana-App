/// 模型回复怎么读:正文、思考类标签、```nai_draw 出图块,以及流到一半时气泡里该显示什么。
///
/// 出图块能无损修好的就地修(记进 [ParsedReply.repairs]);信息本身缺了、硬修只能编的,
/// 抛 [OutputFailure] 让模型重写。
library;

import 'dart:convert';

import '../../generate/char_position.dart' show formatFreeformPosition;
import '../domain/agent_event.dart' show AgentDelta;
import '../domain/agent_scope.dart' show kMaxAgentBatch, parseDrawSize;
import '../llm/llm_provider.dart' show LlmText;
import '../runtime/prompt_assets.dart';
import 'fenced_protocol.dart' show toolFence;

final _drawFence = RegExp(
  r'^[ \t]*```[ \t]*nai_draw[ \t]*\r?\n(.*?)^[ \t]*```[ \t]*\r?$',
  multiLine: true,
  dotAll: true,
  caseSensitive: false,
);

/// 只认开标记:分清「没想出图」和「想写围栏但没写完」。
final _drawOpen = RegExp(
  r'^[ \t]*```[ \t]*nai_draw[ \t]*\r?\n',
  multiLine: true,
  caseSensitive: false,
);

/// 任意围栏。围栏名写错时扫全场,靠字段名认出哪个装着出图块。
final _anyFence = RegExp(
  r'^[ \t]*```[ \t]*([A-Za-z0-9_-]*)[ \t]*\r?\n(.*?)^[ \t]*```[ \t]*\r?$',
  multiLine: true,
  dotAll: true,
);

/// 连内容一起从正文剥掉的思考与示例标签。Reference_Example 以外都是思考,流式时划到思考那边。
///
/// 规则让模型用 `<Think>`;推理模型自己带的是 `<think>`(DeepSeek 那一系),Gemini 的
/// OpenAI 兼容口开了思考回的是 `<thought>`,有的中转转 Claude 时包成 `<thinking>`。
const _hiddenTags = 'Think|thinking_process|thinking|thought|Reference_Example';
final _hiddenTagToken = RegExp(
  r'<\s*(/?)\s*(' + _hiddenTags + r')\s*>',
  caseSensitive: false,
);

/// 剥除思考与示例标签及其内容:支持嵌套标签、未闭合开标签与开头孤立闭标签。
String stripHiddenTags(String raw) {
  final matches = _hiddenTagToken.allMatches(raw).toList();
  if (matches.isEmpty) return raw;
  final out = StringBuffer();
  final stack = <String>[];
  var cursor = 0;
  var hadClosedBlock = false;
  for (final m in matches) {
    final closing = m[1] == '/';
    final name = m[2]!.toLowerCase();
    if (!closing) {
      if (stack.isEmpty) {
        out.write(raw.substring(cursor, m.start));
      }
      stack.add(name);
      cursor = m.end;
    } else if (stack.isNotEmpty) {
      final idx = stack.lastIndexOf(name);
      if (idx >= 0) {
        stack.removeRange(idx, stack.length);
        if (stack.isEmpty) {
          hadClosedBlock = true;
          cursor = m.end;
        }
      }
    } else {
      final tail = raw.substring(m.end).trim();
      if (!hadClosedBlock && tail.isNotEmpty) {
        out.clear();
        hadClosedBlock = true;
      } else {
        out.write(raw.substring(cursor, m.start));
      }
      cursor = m.end;
    }
  }
  if (stack.isEmpty && cursor < raw.length) {
    out.write(raw.substring(cursor));
  }
  return out.toString();
}

/// 出图块里该有的字段,认「写坏的围栏」用。
const _drawKeys = ['positive', 'negative', 'characters'];

/// 角色分区留下的字段。
const _charKeys = {'name', 'positive', 'negative', 'position'};

final _gridPos = RegExp(r'^\s*([A-Ea-e])\s*([1-5])\s*$');
final _xyPos = RegExp(r'^\s*(\d*\.?\d+)\s*,\s*(\d*\.?\d+)\s*$');

class ParsedReply {
  const ParsedReply(this.reply, this.draw, [this.repairs = const []]);

  /// 给用户看的正文。
  final String reply;

  /// 出图块;null = 这轮不出图。
  final Map<String, dynamic>? draw;

  /// 就地修好的格式问题,记进调试记录。
  final List<String> repairs;
}

/// 回复读不出来,要模型重写。[instruction] 回灌给模型。
class OutputFailure implements Exception {
  const OutputFailure(this.instruction);

  final String instruction;

  @override
  String toString() => instruction;
}

/// 一条回复 → 正文 + 出图块。思考类标签和全部围栏(工具调用的也算)都从正文剥掉。
///
/// 出图块取**最后一个**非空的:模型偶尔先写一版再改一版,后写的是它的结论。
///
/// [positiveOptional]:正面被锁住 / 隐藏时为 true,positive 缺了、空着都收下(写回时
/// 照创作页,模型写什么都不用);否则空的要它重写。
ParsedReply parseReply(
  String raw,
  PromptTexts texts, {
  bool positiveOptional = false,
}) {
  final repairs = <String>[];
  var text = stripHiddenTags(raw).replaceAll(toolFence, '');
  Map<String, dynamic>? draw;
  final fences = _drawFence.allMatches(text).toList();
  if (fences.isNotEmpty) {
    final chosen = fences.reversed
        .where((m) => m[1]!.trim().isNotEmpty)
        .firstOrNull;
    if (chosen != null) draw = _decodeDraw(chosen[1]!.trim(), texts);
    text = text.replaceAll(_drawFence, '');
    if (fences.length > 1) {
      repairs.add('${fences.length} 个 nai_draw 围栏,取了最后一个非空的');
    }
  } else {
    (draw, text) = _salvage(text, texts, repairs);
  }
  return ParsedReply(
    text.trim(),
    draw == null
        ? null
        : checkDraw(draw, texts, repairs, positiveOptional: positiveOptional),
    repairs,
  );
}

Map<String, dynamic> _decodeDraw(String body, PromptTexts texts) {
  Object? v;
  try {
    v = jsonDecode(body);
  } on FormatException catch (e) {
    throw OutputFailure(texts.get('draw_bad_json', {'detail': e.message}));
  }
  if (v is Map<String, dynamic>) return v;
  throw OutputFailure(
    texts.get('draw_bad_json', {'detail': texts.get('draw_not_object')}),
  );
}

/// 没有完整的 ```nai_draw 围栏时的抢救。返回 (出图块或 null, 剔掉它之后的正文)。
///
/// 能无损修好的直接收下:围栏名写错(```json 里装着出图块)、漏了收尾的 ```、忘了写围栏
/// (正文里裸着一个出图对象)。开标记在、后面的 JSON 却不完整(多半被截断)的修不动。
(Map<String, dynamic>?, String) _salvage(
  String text,
  PromptTexts texts,
  List<String> repairs,
) {
  for (final m in _anyFence.allMatches(text)) {
    if (_asSalvageDraw(_tryDecode(m[2]!.trim())) case final draw?) {
      repairs.add('围栏名写成了 ```${m[1]!.isEmpty ? '(空)' : m[1]},已按出图块收下');
      return (draw, text.replaceRange(m.start, m.end, ''));
    }
  }

  final open = _drawOpen.firstMatch(text);
  if (open != null) {
    final start = text.indexOf('{', open.end);
    final obj = start < 0 ? null : _objectAt(text, start);
    final v = obj == null ? null : _tryDecode(obj);
    if (v == null) {
      throw OutputFailure(
        texts.get('draw_unfinished', {'detail': texts.get('draw_truncated')}),
      );
    }
    final draw = _asDraw(v);
    if (draw == null) {
      throw OutputFailure(
        texts.get('draw_unfinished', {'detail': texts.get('draw_no_payload')}),
      );
    }
    repairs.add('围栏漏了收尾的 ```,已按出图块收下');
    return (draw, text.substring(0, open.start));
  }

  // 一个个 { 试过去:NAI 的加权语法 {tag} 解不成 JSON,跳过它整段接着找
  for (var i = text.indexOf('{'); i >= 0; i = text.indexOf('{', i + 1)) {
    final obj = _objectAt(text, i);
    if (obj == null) continue;
    if (_asSalvageDraw(_tryDecode(obj)) case final draw?) {
      repairs.add('出图块没套围栏,已收下');
      return (draw, text.replaceRange(i, i + obj.length, ''));
    }
    // 解不出来的整段跳过:里面的角色分区单拎出来也像出图块
    i += obj.length - 1;
  }
  return (null, text);
}

Object? _tryDecode(String s) {
  try {
    return jsonDecode(s);
  } on FormatException {
    return null;
  }
}

/// 真能解析成对象、且带至少一个出图字段才算(用于显式开了 ```nai_draw 围栏)。
Map<String, dynamic>? _asDraw(Object? v) =>
    v is Map<String, dynamic> && _drawKeys.any(v.containsKey) ? v : null;

/// 非 nai_draw 围栏或裸对象抢救:必须包含非空 positive 才认作草稿出图块,避免劫持纯聊天 JSON 示例。
Map<String, dynamic>? _asSalvageDraw(Object? v) {
  if (v is! Map<String, dynamic>) return null;
  final pos = _tagString(v['positive']);
  return pos != null && pos.trim().isNotEmpty ? v : null;
}

/// 从 [start] 处的 `{` 起配平花括号(跳过字符串里的),取到配对的 `}`;配不平返回 null。
String? _objectAt(String s, int start) {
  var depth = 0;
  var inStr = false;
  var escape = false;
  for (var i = start; i < s.length; i++) {
    final ch = s[i];
    if (inStr) {
      if (escape) {
        escape = false;
      } else if (ch == r'\') {
        escape = true;
      } else if (ch == '"') {
        inStr = false;
      }
    } else if (ch == '"') {
      inStr = true;
    } else if (ch == '{') {
      depth++;
    } else if (ch == '}' && --depth == 0) {
      return s.substring(start, i + 1);
    }
  }
  return null;
}

/// 出图块的结构校验。positive 缺了、角色分区没有 tag 这类修不动的让模型重写;
/// 数组忘了拼、单个对象忘了套数组、position 写歪这类就地修。
///
/// [positiveOptional] 见 [parseReply]:这时 positive 缺了 / 类型不对一律当空串。
Map<String, dynamic> checkDraw(
  Map<String, dynamic> spec,
  PromptTexts texts,
  List<String> repairs, {
  bool variant = false,
  bool positiveOptional = false,
}) {
  final fixed = Map<String, dynamic>.of(spec);

  final pos = _tagString(spec['positive']);
  if (pos == null && positiveOptional) {
    if (spec.containsKey('positive') && spec['positive'] != null) {
      repairs.add('positive 是 ${_jsonType(spec['positive'])},正面锁着,已当空串');
    }
    fixed['positive'] = '';
  } else if (pos == null) {
    throw OutputFailure(
      spec.containsKey('positive')
          ? texts.get('draw_positive_type', {
              'type': _jsonType(spec['positive']),
            })
          : texts.get('draw_no_positive'),
    );
  } else {
    if (spec['positive'] is! String) {
      fixed['positive'] = pos;
      repairs.add('positive 写成了数组,已拼成字符串');
    }
    if (pos.trim().isEmpty && !positiveOptional) {
      throw OutputFailure(texts.get('draw_positive_empty'));
    }
  }

  if (spec.containsKey('negative')) {
    final neg = _tagString(spec['negative']);
    if (neg == null) {
      fixed['negative'] = '';
      repairs.add('negative 类型不对,已置空');
    } else if (spec['negative'] is! String) {
      fixed['negative'] = neg;
      repairs.add('negative 写成了数组,已拼成字符串');
    }
  }

  var chars = spec['characters'];
  if (chars != null && chars is! List) {
    if (chars is Map<String, dynamic>) {
      chars = [chars];
      repairs.add('characters 是单个对象,已套成数组');
    } else if (chars is String && chars.trim().isNotEmpty) {
      // 光秃秃一个角色名:想分区却没给分区 tag,编不出来
      throw OutputFailure(
        texts.get('draw_characters_string', {'value': jsonEncode(chars)}),
      );
    } else {
      chars = const <Object?>[];
      repairs.add('characters 是 ${_jsonType(spec['characters'])},已按单角色处理');
    }
  }
  if (chars is List && chars.isNotEmpty) {
    final bad = [
      for (final c in chars)
        if (c is! Map<String, dynamic>) c,
    ];
    if (bad.isNotEmpty) {
      throw OutputFailure(
        texts.get('draw_characters_not_object', {
          'count': '${bad.length}',
          'sample': jsonEncode(bad.take(2).toList()),
        }),
      );
    }
    final cleaned = <Map<String, dynamic>>[];
    var extraKeys = false;
    for (final (i, c) in chars.cast<Map<String, dynamic>>().indexed) {
      final name = c['name']?.toString() ?? '';
      final cpos = _tagString(c['positive']);
      if (cpos == null || cpos.trim().isEmpty) {
        throw OutputFailure(
          texts.get('draw_character_no_positive', {
            'index': '${i + 1}',
            'name': jsonEncode(name),
          }),
        );
      }
      final item = <String, dynamic>{
        'name': name,
        'positive': cpos,
        'negative': _tagString(c['negative']) ?? '',
      };
      // 空串不写进去:没指定站位就别带这个字段
      final (xy, why) = _position(c['position']);
      if (xy.isNotEmpty) item['position'] = xy;
      if (why != null) repairs.add('characters[$i] 的 $why');
      if (c.keys.any((k) => !_charKeys.contains(k))) extraKeys = true;
      cleaned.add(item);
    }
    if (extraKeys) repairs.add('characters 里有多余字段,已剔除');
    chars = cleaned;
  }
  if (chars != null) fixed['characters'] = chars;
  _checkExtras(
    fixed,
    texts,
    repairs,
    variant: variant,
    positiveOptional: positiveOptional,
  );
  return fixed;
}

/// 尺寸、连出张数、变体:写歪了能认的规整掉,认不出的扔掉 —— 这几样缺了照样能出图,
/// 不值得为它让模型重写。变体缺的字段从本体补齐,再按出图块校验一遍。
void _checkExtras(
  Map<String, dynamic> fixed,
  PromptTexts texts,
  List<String> repairs, {
  required bool variant,
  required bool positiveOptional,
}) {
  final hadSize =
      fixed.containsKey('size') ||
      fixed.containsKey('width') ||
      fixed.containsKey('height');
  final size = parseDrawSize(
    fixed['size'],
    width: fixed['width'],
    height: fixed['height'],
  );
  fixed
    ..remove('size')
    ..remove('width')
    ..remove('height');
  // 变体不各自定尺寸:一批图一个尺寸,授权也只问一次
  if (!variant && size != null) {
    fixed['size'] = '${size.$1}x${size.$2}';
  } else if (hadSize) {
    repairs.add(variant ? '变体里的 size 已忽略' : 'size 认不出,已忽略');
  }

  final count = fixed.remove('count');
  if (!variant && count != null) {
    final n = switch (count) {
      num() => count.toInt(),
      String() => int.tryParse(count.trim()),
      _ => null,
    };
    if (n == null || n < 1) {
      repairs.add('count 认不出,已按 1 张');
    } else {
      if (n > kMaxAgentBatch) repairs.add('count $n 超过上限,已夹到 $kMaxAgentBatch');
      if (n > 1) fixed['count'] = n.clamp(1, kMaxAgentBatch);
    }
  }

  final raw = fixed.remove('variants');
  if (variant || raw == null) {
    if (raw != null) repairs.add('变体里又写了 variants,已忽略');
    return;
  }
  if (raw is! List) {
    repairs.add('variants 不是数组,已忽略');
    return;
  }
  final out = <Map<String, dynamic>>[];
  for (final (i, v) in raw.indexed) {
    // 只写了一串正向的变体:当它只换正向
    final m = switch (v) {
      final Map<String, dynamic> m => m,
      final String p when p.trim().isNotEmpty => {'positive': p},
      _ => null,
    };
    if (m == null) {
      repairs.add('variants[$i] 不是对象,已跳过');
      continue;
    }
    final merged = {
      'positive': fixed['positive'],
      'negative': fixed['negative'] ?? '',
      'characters': fixed['characters'] ?? const <Object?>[],
      ...m,
    };
    try {
      out.add(
        checkDraw(
          merged,
          texts,
          repairs,
          variant: true,
          positiveOptional: positiveOptional,
        ),
      );
    } on OutputFailure {
      repairs.add('variants[$i] 写坏了,已跳过');
    }
    if (out.length >= kMaxAgentBatch) break;
  }
  if (out.isNotEmpty) fixed['variants'] = out;
}

/// tag 字段 → 字符串,数组仅接受标量字符串/有限数字并拼成逗号分隔;别的类型返回 null。
String? _tagString(Object? v) => switch (v) {
  String() => v,
  List() => _joinTagList(v),
  _ => null,
};

String _joinTagList(List<dynamic> list) {
  final out = <String>[];
  for (final x in list) {
    if (x is String) {
      final t = x.trim();
      if (t.isNotEmpty) out.add(t);
    } else if (x is num && x.isFinite) {
      out.add('$x');
    }
  }
  return out.join(', ');
}

String _jsonType(Object? v) => switch (v) {
  null => 'null',
  bool() => 'boolean',
  num() => 'number',
  String() => 'string',
  List() => 'array',
  _ => 'object',
};

double? _num(Object? v) {
  final d = switch (v) {
    num() => v.toDouble(),
    String() => double.tryParse(v.trim()),
    _ => null,
  };
  return d != null && d.isFinite ? d : null;
}

/// 站位 → (规整后的坐标串, 修了什么)。只认坐标串 "x,y" 和网格 id,同一格式的几种写歪法
/// 就地救回;认不出的给空串,交给下游自动排布。
(String, String?) _position(Object? v) {
  double? x, y;
  switch (v) {
    case null:
      return ('', null);
    case Map():
      x = _num(v['x']);
      y = _num(v['y']);
      if (x == null || y == null) return ('', 'position 是对象但取不出 x/y,已忽略');
    case List():
      if (v.length != 2) return ('', 'position 是 ${v.length} 个元素的数组,已忽略');
      x = _num(v[0]);
      y = _num(v[1]);
      if (x == null || y == null) return ('', 'position 数组里不是数字,已忽略');
    case String():
      if (v.trim().isEmpty) return ('', null);
      final g = _gridPos.firstMatch(v);
      if (g != null) {
        final norm = '${g[1]!.toUpperCase()}${g[2]}';
        return (norm, norm == v ? null : 'position $v 规整成了 $norm');
      }
      final m = _xyPos.firstMatch(v);
      if (m == null) return ('', 'position $v 不是坐标串,已忽略');
      x = double.tryParse(m[1]!);
      y = double.tryParse(m[2]!);
      if (x == null || y == null) return ('', 'position $v 不是坐标串,已忽略');
    default:
      return ('', 'position 是 ${_jsonType(v)},已忽略');
  }
  if (!x.isFinite || !y.isFinite) return ('', 'position 含非法数值,已忽略');
  // 两个分量落在 [0, 100] 且至少一个上到两位数:把百分比(含 [0, 50] 等贴边坐标)折回 [0, 1]
  final pct = x >= 0 && x <= 100 && y >= 0 && y <= 100 && (x >= 10 || y >= 10);
  final out = pct
      ? formatFreeformPosition(x / 100, y / 100)
      : formatFreeformPosition(x, y);
  return (out, pct ? 'position 按百分比读成了 $out' : null);
}

// 流到一半时切正文用的尺子(见 [streamView])。
final _liveFenceOpen = RegExp(
  r'^[ \t]*```[ \t]*(?:tool_call|nai_draw)',
  multiLine: true,
  caseSensitive: false,
);

/// 收到一半的标签 / 围栏头(`<Thi`、` ```na `):下一帧本来就会被认出来,少显示一帧不亏。
///
/// 反引号后面**必须跟着字母**才算:光秃秃的 ``` 多半是代码块的收尾、`…` 是行内代码的收尾。
final _liveTail = RegExp(r'(?:<[A-Za-z_/]{0,18}|`{1,3}[ \t]*[A-Za-z_]{1,9})$');

/// 流到一半的原文 → 气泡里该显示的两块。
///
/// 每帧拿全量原文重算:标签收尾那一刻正文会整段挪位。正文到第一个 ```tool_call /
/// ```nai_draw 围栏为止;普通的 ``` 代码块照留。思考类标签(含还没收尾的)划到思考那边,
/// Reference_Example 直接不显示。
({String body, String think}) streamView(String raw) {
  final think = <String>[];
  final body = StringBuffer();
  final stack = <({String name, int start})>[];
  var cursor = 0;
  var hadClosedBlock = false;
  for (final m in _hiddenTagToken.allMatches(raw)) {
    final closing = m[1] == '/';
    final name = m[2]!.toLowerCase();
    if (!closing) {
      if (stack.isEmpty) {
        body.write(raw.substring(cursor, m.start));
      }
      stack.add((name: name, start: m.end));
      cursor = m.end;
    } else if (stack.isNotEmpty) {
      final idx = stack.lastIndexWhere((e) => e.name == name);
      if (idx >= 0) {
        if (idx == 0) {
          final outer = stack.first;
          if (outer.name != 'reference_example') {
            think.add(raw.substring(outer.start, m.start));
          }
          stack.clear();
          hadClosedBlock = true;
          cursor = m.end;
        } else {
          stack.removeRange(idx, stack.length);
        }
      }
    } else {
      final tail = raw.substring(m.end).trim();
      if (!hadClosedBlock && tail.isNotEmpty) {
        final prior = '$body${raw.substring(cursor, m.start)}';
        if (name != 'reference_example' && prior.trim().isNotEmpty) {
          think.add(prior);
        }
        body.clear();
        hadClosedBlock = true;
      } else {
        body.write(raw.substring(cursor, m.start));
      }
      cursor = m.end;
    }
  }
  if (stack.isNotEmpty) {
    final outer = stack.first;
    if (outer.name != 'reference_example') {
      think.add(raw.substring(outer.start));
    }
  } else if (cursor < raw.length) {
    body.write(raw.substring(cursor));
  }
  var text = body.toString();
  final fence = _liveFenceOpen.firstMatch(text);
  if (fence != null) text = text.substring(0, fence.start);
  return (
    body: text.replaceFirst(_liveTail, '').trim(),
    think: think.join('\n').trim(),
  );
}

/// 模型这一刻的全量回复 → 气泡里实时显示的那一帧。
AgentDelta liveDeltaOf(LlmText c) {
  final v = streamView(c.text);
  return AgentDelta(
    text: v.body,
    reasoning: joinThoughts([c.reasoning, v.think]),
  );
}

/// 几段思考拼成一段:各自去掉首尾空白,空的不要。
String joinThoughts(List<String> parts) => [
  for (final p in parts)
    if (p.trim().isNotEmpty) p.trim(),
].join('\n');
