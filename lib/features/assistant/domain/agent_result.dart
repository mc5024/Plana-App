/// AI 助手一轮的产出。两条链路(后端 / 自定义接口)都收成这一份,下游只认它。
library;

import 'usage.dart';

/// 一个分角色分区(`characters[i]`)。
///
/// [position] 是站位坐标串 `"x,y"`(两个 0~1 四位小数,**y 向下增大**),与
/// `CharacterPrompt.position` 同格式,不用换算。**空串 = AI 没指定**,不是
/// 「放正中」—— 写回时由 `buildAgentCharacters` 挑空格。
class AgentCharacter {
  const AgentCharacter({
    required this.name,
    required this.positive,
    this.negative = '',
    this.position = '',
  });

  final String name;
  final String positive;
  final String negative;
  final String position;

  Map<String, dynamic> toJson() => {
    'name': name,
    'positive': positive,
    'negative': negative,
    'position': position,
  };

  factory AgentCharacter.fromJson(Map<String, dynamic> j) => AgentCharacter(
    name: j['name']?.toString() ?? '',
    positive: j['positive']?.toString() ?? '',
    negative: j['negative']?.toString() ?? '',
    position: j['position']?.toString() ?? '',
  );
}

/// 一轮的终态。
///
/// 没有 `should_draw`:这一轮改没改画面看 [hasDraw]。纯聊天轮 positive / characters
/// 全空,据此不出结果卡、不写创作页、不点导航角标。
class AgentResult {
  const AgentResult({
    this.replyText = '',
    this.reasoning = '',
    this.positive = '',
    this.negative = '',
    this.characters = const [],
    this.resources = const {},
    this.size = '',
    this.count = 1,
    this.variants = const [],
    this.ask,
    this.drew = false,
    this.usage = const [],
  });

  /// 发给用户的正文。
  final String replyText;

  /// 模型原生思考。不进对话历史,只供当轮展示 / 排查。
  final String reasoning;

  /// 这一轮每次请求模型的用量(见 [TurnUsage.requests])。
  final List<TokenUsage?> usage;

  final String positive;
  final String negative;
  final List<AgentCharacter> characters;

  /// 沿用中的资源账本(画师串 / OC):`{kind: {名字: 内容}}`。挂到这一轮的 AI 消息上,
  /// 下一轮原样带回去。
  final Map<String, Map<String, String>> resources;

  /// AI 定的尺寸 `"宽x高"`;空 = 没定。
  final String size;

  /// 每个画面连出几张。
  final int count;

  /// 连续出图的变体,各自是完整的一份画面(只用 positive / negative / characters)。
  final List<AgentResult> variants;

  /// AI 这一轮反过来问用户的话;null = 没问。
  final AgentAsk? ask;

  /// 回复里有出图块。正面被锁或隐藏时模型可以把 positive 留空,光看内容会漏掉
  /// 「只改了负面」这种轮次。
  final bool drew;

  bool get hasDraw =>
      drew || positive.trim().isNotEmpty || characters.isNotEmpty;
}

/// AI 反过来问用户的一句话,可带几个候选答案(点一下就是回答)。
class AgentAsk {
  const AgentAsk({required this.question, this.options = const []});

  /// 最多几个选项:多了在手机上一屏放不下,也说明问题本身没想清楚。
  static const maxOptions = 6;

  final String question;
  final List<String> options;

  Map<String, dynamic> toJson() => {
    'question': question,
    if (options.isNotEmpty) 'options': options,
  };

  static AgentAsk? fromJson(Object? j) {
    if (j is! Map) return null;
    final q = j['question'];
    if (q is! String || q.trim().isEmpty) return null;
    return AgentAsk(
      question: q,
      options: [
        for (final o in (j['options'] as List? ?? const []))
          if (o is String && o.trim().isNotEmpty) o,
      ],
    );
  }
}
