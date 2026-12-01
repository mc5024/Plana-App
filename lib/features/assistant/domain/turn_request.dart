/// 跑一轮要的全部输入。控制器组装好交给 [AgentRuntime],runtime 只认它。
library;

import 'dart:typed_data';

import '../assistant_settings.dart' show AssistantSettings, ThinkLevel;
import '../presets/preset_rule.dart' show PresetRule;
import '../runtime/refusal.dart' show kRefusalKeywords;
import '../tools/tool_settings.dart' show ToolSettings;
import 'agent_scope.dart' show AgentField;

/// 引用创作页时带给 AI 的画面。字段与发出去的形状一致:角色站位已换算成 `"x,y"`。
///
/// 用户设成「隐藏」的那几样([hidden])内容是空的 —— 不是画布上真没有,是压根没装进来,
/// 请求对象、调试记录里都不会出现。
class CanvasSnapshot {
  const CanvasSnapshot({
    required this.positive,
    required this.negative,
    required this.characters,
    this.hidden = const {},
  });

  final String positive;
  final String negative;

  /// `{name, positive, negative, position}`,只含启用的角色。
  final List<Map<String, dynamic>> characters;

  /// 没装进来的提示词(工具页设成「隐藏」的)。
  final Set<AgentField> hidden;
}

class AgentTurnRequest {
  const AgentTurnRequest({
    required this.userText,
    required this.imageModel,
    this.images = const [],
    this.history = const [],
    this.historyStable = 0,
    this.canvas,
    this.customRules,
    this.modeKeys = const [],
    this.tools = const ToolSettings(),
    this.artists = const [],
    this.ocs = const [],
    this.resources = const {},
    this.think = ThinkLevel.auto,
    this.stream = true,
    this.retries = AssistantSettings.retriesDefault,
    this.retryStripImage = false,
    this.rerolls = AssistantSettings.rerollsDefault,
    this.refusalKeywords = kRefusalKeywords,
    this.prefixPrompt = '',
    this.locked = const {},
    this.hidden = const {},
    this.canvasWidth = 0,
    this.canvasHeight = 0,
    this.maxToolRounds = kDefaultToolRounds,
  });

  /// 一轮默认最多几跳工具调用。搜网页、读网页、再查 tag 常常要三四跳。
  static const kDefaultToolRounds = 6;

  final String userText;

  /// 用户这轮附的图(原始字节)。
  final List<Uint8List> images;

  /// 已完成回合的历史 `[{role, content}]`,已按上下文轮数截好。
  final List<Map<String, String>> history;

  /// [history] 开头这么多条以后几轮都逐字不变,缓存点打在它末尾(见 `LlmRequest.stable`)。
  final int historyStable;

  /// null = 这轮不给画布。
  final CanvasSnapshot? canvas;

  /// 图片生成模型档位(`agentImageModel` 的产物),决定用哪份规则。
  final String imageModel;

  /// 自定义过的规则主体;null = 用默认规则。
  final List<PresetRule>? customRules;

  /// 用户选的模式(`comic`、`mode:comic` 这类),拿来挑条件段。
  final List<String> modeKeys;

  /// 工具页的开关。
  final ToolSettings tools;

  /// 用户自己的画风库 / OC 库(`{'id','name','prompt'}` /
  /// `{'en_name','zh_name','zh_aliases','tag_group'}`)。
  final List<Map<String, dynamic>> artists;
  final List<Map<String, dynamic>> ocs;

  /// 上一轮记下的沿用资源账本。
  final Map<String, Map<String, String>> resources;

  final ThinkLevel think;
  final bool stream;

  /// 出错后重发几次 / 回复像拒绝时重掷几次,见 [AssistantSettings]。
  final int retries;
  final int rerolls;

  /// 最后一次失败重试时去掉附图。
  final bool retryStripImage;

  /// 回复命中就算拒绝的词。
  final List<String> refusalKeywords;

  /// 用户的前置提示词,排在系统提示最前面;空 = 不加。
  final String prefixPrompt;

  /// AI 不能改的字段(工具页「AI 能看、能改什么」里只看的和隐藏的都算)。
  final Set<AgentField> locked;

  /// 其中不给 AI 看的提示词:画布里拿掉了,系统提示里另有一句说明。
  final Set<AgentField> hidden;

  /// 创作页当前的尺寸,告诉模型「不写 size 就是这个」;0 = 不告诉。
  /// 跟着本轮那条消息发,不进系统提示:AI 给的尺寸一导入它就变,系统提示一变整段缓存作废。
  final int canvasWidth;
  final int canvasHeight;

  /// 一次尝试里最多几跳工具调用。
  final int maxToolRounds;
}
