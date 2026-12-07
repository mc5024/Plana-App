/// AI 助手的对话数据:一条消息、一次写回、以及撤销要用的两份快照。
///
/// 落盘形状即这里的 `toJson`(见 [SessionRepository])。用户带的图不进 JSON,
/// 只存 blob 键 —— 与工作台存档同一条路子。旧存档的字段兼容统一在
/// [SessionRepository.migrate] 里做,这里只认当前版本。
library;

import 'dart:convert';

import '../../generate/models.dart'
    show CharacterPrompt, CharTab, PromptSection;
import '../../generate/prompt_sections.dart' show joinSections;
import '../../generate/state_codec.dart' show decodeSections, encodeSections;
import '../../../l10n/l10n.dart';
import '../assistant_mode.dart';
import '../prompt_diff.dart';
import 'agent_result.dart';
import 'agent_scope.dart';
import 'image_gen.dart';
import 'usage.dart';

enum MsgRole { user, ai, error }

/// 一次知识库工具调用。[summary] 空 = 还在跑(只收到 `tool_call`)。
class ToolTrace {
  const ToolTrace({required this.name, this.subject = '', this.summary = ''});

  /// 后端工具名。展示前经 [toolLabel] 换成中文。
  final String name;

  /// 这次查的**是什么** —— 从 `tool_call` 的参数里挑出来的角色名/关键词/tag。
  ///
  /// 展开后显示的就只有它和库名:「角色库 普拉娜」一眼能确认 AI 找的方向对不对,
  /// 而这已经是用户想知道的全部。
  final String subject;

  /// 工具回的结果计数。
  ///
  /// **不显示** —— 试过一版摆在行尾,又长又没用:用户要的是「查了什么」,
  /// 不是「命中几条」。留着是因为它同时是**完成信号**([done] 就看它非空),
  /// 归档回来时靠它把圆点点亮。
  final String summary;

  bool get done => summary.isNotEmpty;

  ToolTrace copyWith({String? summary}) =>
      ToolTrace(name: name, subject: subject, summary: summary ?? this.summary);

  Map<String, dynamic> toJson() => {
    'name': name,
    if (subject.isNotEmpty) 'subject': subject,
    if (summary.isNotEmpty) 'summary': summary,
  };

  factory ToolTrace.fromJson(Map<String, dynamic> j) => ToolTrace(
    name: j['name']?.toString() ?? '',
    subject: j['subject']?.toString() ?? '',
    summary: j['summary']?.toString() ?? '',
  );
}

/// 旧版后端软降级时合成的那条轨迹的工具名,只在旧会话里还有。不是真工具,但走同一条展示链路。
const kDegradedTool = 'degraded';

/// 工具名 → 界面上的中文。与灵感页的分类名对齐(那边叫「画风」,不叫画师串)。
String toolLabel(String name) => switch (name) {
  'search_character' => l10nNow.toolCharLib,
  'search_oc' => l10nNow.toolOcLib,
  'search_artist' || 'random_artist' => l10nNow.toolStyleLib,
  'lookup_tag' => l10nNow.toolTagWiki,
  'web_search' => l10nNow.toolWebSearch,
  'read_webpage' => l10nNow.toolReadWebpage,
  'ask_user' => l10nNow.toolAskUser,
  kDegradedTool => l10nNow.toolSafeMode,
  _ => name,
};

/// 从 `tool_call` 的参数里挑出「查的是什么」。
///
/// 四个工具的参数名各不相同(`query` / `keyword` / `origin` / `artist_ids` /
/// `count`),但**都只有一个字段是人想看的**,所以按优先级挑第一个非空的就够,
/// 不必按工具名分支 —— 后端加一个新工具时也能顺带认出来。
String toolSubject(Map<String, dynamic> args) {
  for (final k in const ['query', 'keyword', 'origin', 'url']) {
    final v = args[k]?.toString().trim() ?? '';
    if (v.isNotEmpty) return v;
  }
  final ids = args['artist_ids'];
  if (ids is List && ids.isNotEmpty) {
    return [for (final e in ids) '$e'].join(' ');
  }
  // random_artist 只有个数,那也是信息:「随机 3 个」比空着强
  final n = args['count'];
  if (n is num && n.isFinite && n > 0) return l10nNow.randomN(n.toInt());
  return '';
}

int? _optInt(Object? v) => v is num && v.isFinite ? v.toInt() : null;

Map<String, dynamic>? _asStringMap(Object? v) {
  if (v is Map<String, dynamic>) return v;
  if (v is Map) return {for (final e in v.entries) '${e.key}': e.value};
  return null;
}

/// 折叠时那一行。
///
/// 只报处数,不列库名 —— 折叠态本来就是「不想看细节」的那一档,把库名铺进来
/// 只是把展开态压扁了塞进一行,长了还得省略号。
///
/// [kDegradedTool] 那条不算「查资料」(它是降级通知,搭同一条展示链路而已);
/// 一处都没查、只有它时直接报它,不能报「查了 0 处」。
String toolHeadline(List<ToolTrace> tools) {
  final n = tools.where((t) => t.name != kDegradedTool).length;
  return n > 0 ? l10nNow.lookedUpN(n) : toolLabel(kDegradedTool);
}

/// AI 助手会写到创作页的那几样东西的快照。
///
/// **只装助手自己会动的字段** —— 正向、负向、主提示词分区、角色、站位开关。
/// 尺寸/采样/Vibe/LoRA 一概不碰也不存:撤销只该回滚 AI 干过的事,把用户这期间
/// 调的步数一起吞掉是越权。
class PromptSnapshot {
  const PromptSnapshot({
    this.positive = '',
    this.negative = '',
    this.promptRaw,
    this.negativePromptRaw,
    this.sections,
    this.characters = const [],
    this.useCoords = false,
  });

  final String positive;
  final String negative;
  final String? promptRaw;
  final String? negativePromptRaw;

  /// null = 有分区之前的老记录,撤销时分区不动、比对时不看。
  final List<PromptSection>? sections;

  final List<CharacterPrompt> characters;
  final bool useCoords;

  Map<String, dynamic> toJson() => {
    'positive': positive,
    'negative': negative,
    if (promptRaw != null) 'promptRaw': promptRaw,
    if (negativePromptRaw != null) 'negativePromptRaw': negativePromptRaw,
    if (sections != null) 'sections': encodeSections(sections!),
    'useCoords': useCoords,
    'characters': [
      for (final c in characters)
        {
          'id': c.id,
          'name': c.name,
          'positive': c.positive,
          'negative': c.negative,
          'enabled': c.enabled,
          if (c.position != null) 'position': c.position,
          if (c.avatar != null) 'avatar': c.avatar,
        },
    ],
  };

  factory PromptSnapshot.fromJson(Map<String, dynamic> j) => PromptSnapshot(
    positive: j['positive']?.toString() ?? '',
    negative: j['negative']?.toString() ?? '',
    promptRaw: j['promptRaw'] is String ? j['promptRaw'] as String : null,
    negativePromptRaw: j['negativePromptRaw'] is String
        ? j['negativePromptRaw'] as String
        : null,
    sections: j.containsKey('sections') ? decodeSections(j['sections']) : null,
    useCoords: j['useCoords'] == true,
    characters: [
      if (j['characters'] case final List list)
        for (final e in list)
          if (e is Map && e['id'] is String)
            CharacterPrompt(
              id: e['id'] as String,
              name: e['name']?.toString() ?? '角色',
              positive: e['positive']?.toString() ?? '',
              negative: e['negative']?.toString() ?? '',
              enabled: e['enabled'] != false,
              position: e['position'] is String
                  ? e['position'] as String
                  : null,
              activeTab: CharTab.positive,
              avatar: e['avatar'] is String ? e['avatar'] as String : null,
            ),
    ],
  );

  /// 与另一份快照的正负向、分区、角色串、站位是否一字不差。
  /// 用来判断「用户在 AI 写回之后有没有自己又改过」—— 撤销前要问这一句。
  bool sameAs(PromptSnapshot o) {
    if (positive != o.positive || negative != o.negative) return false;
    if (useCoords != o.useCoords) return false;
    final a = sections, b = o.sections;
    if (a != null && b != null) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (a[i].id != b[i].id ||
            a[i].name != b[i].name ||
            a[i].positive != b[i].positive ||
            a[i].negative != b[i].negative ||
            a[i].enabled != b[i].enabled) {
          return false;
        }
      }
    }
    if (characters.length != o.characters.length) return false;
    for (var i = 0; i < characters.length; i++) {
      final a = characters[i];
      final b = o.characters[i];
      if (a.positive != b.positive ||
          a.negative != b.negative ||
          a.name != b.name ||
          a.position != b.position ||
          a.enabled != b.enabled) {
        return false;
      }
    }
    return true;
  }
}

/// 把一轮 AI 回复还原成**模型当初写出来的样子**:正文 + 末尾一个 ```nai_draw 围栏。
///
/// 回带历史时要用这个形状,不能只回正文。围栏里装的是**完整提示词不是增量**,
/// 所以最新那条就等于「当前这幅画的全部内容」—— bot 端历史深度需求之所以浅,
/// 正是因为它一直这么存(见服务端 `history_adapter` 的滑窗说明)。
///
/// 只回正文的后果:模型看不见自己上一轮写了什么,下一句「把头发改成金色」只能
/// 从头推一遍,连角色、画风都要**重新查一次工具** —— 用户看到的就是「怎么又查了一遍」。
String replayText(AssistantMsg m, {String Function(String)? transform}) {
  final d = m.draw;
  final text = transform != null ? transform(m.text) : m.text;
  if (d == null) return withAskText(m, text);
  final j = d.toDrawJson();
  final payload = transform == null ? j : _transformDraw(j, transform);
  return '$text\n```nai_draw\n${jsonEncode(payload)}\n```';
}

/// 回带历史时按 [f] 改写出图块里的提示词(正负向与各角色的正负向),别的字段原样。
Map<String, dynamic> _transformDraw(
  Map<String, dynamic> j,
  String Function(String) f,
) => {
  ...j,
  if (j['positive'] case final String p) 'positive': f(p),
  if (j['negative'] case final String n) 'negative': f(n),
  if (j['characters'] case final List cs)
    'characters': [
      for (final c in cs)
        c is Map<String, dynamic>
            ? {
                ...c,
                if (c['positive'] case final String p) 'positive': f(p),
                if (c['negative'] case final String n) 'negative': f(n),
              }
            : c,
    ],
};

/// 回带历史时把那一轮反问补在正文后面:不然模型看见用户答了一句「横图」,
/// 却不知道自己问过什么。
String withAskText(AssistantMsg m, String text) {
  final a = m.ask;
  if (a == null) return text;
  final opts = a.options.isEmpty ? '' : '（选项：${a.options.join('｜')}）';
  return [
    if (text.trim().isNotEmpty) text.trim(),
    '[我问用户] ${a.question}$opts',
  ].join('\n\n');
}

/// `{kind: {名字: 内容}}` 的宽松解码。形状不对一律当空 —— 账本读坏了
/// 最坏是「这轮忘了画风」,不该让整段会话打不开。
Map<String, Map<String, String>> decodeResources(Object? raw) {
  if (raw is! Map) return const {};
  final out = <String, Map<String, String>>{};
  raw.forEach((k, v) {
    if (v is! Map) return;
    final slot = <String, String>{};
    v.forEach((name, value) => slot['$name'] = '$value');
    if (slot.isNotEmpty) out['$k'] = slot;
  });
  return out;
}

/// 最新那条 AI 消息记着的账本;一条都没有就是空的。
Map<String, Map<String, String>> latestResources(List<AssistantMsg> msgs) {
  for (var i = msgs.length - 1; i >= 0; i--) {
    if (msgs[i].role == MsgRole.ai) return msgs[i].resources;
  }
  return const {};
}

/// 这段对话现在的模式:最后一条用户消息用的那个。一条都没有就是「无」。
AssistantMode conversationMode(List<AssistantMsg> msgs) {
  for (var i = msgs.length - 1; i >= 0; i--) {
    if (msgs[i].role == MsgRole.user) return msgs[i].mode;
  }
  return AssistantMode.normal;
}

/// 一份提议的纯文本版本。「纯文本格式」开着时这么显示([AssistantMsg.promptAsText])。
///
/// 写法沿用预设「写tag模式」的展示格式,也是法典 / web 解析器认的那套(见
/// `codex_char_split.dart`):全局正向在前,每个角色一行 `charN: 正向`,角色有负向就
/// 紧跟一行 `[charN-] 负向`。全局负向单独一块,正向框、负向框各贴各的。
/// 站位不写:纯文本里没有它的位置。
({String positive, String negative}) promptTextOf(DrawProposal d) {
  final lines = <String>[if (d.positive.trim().isNotEmpty) d.positive.trim()];
  for (var i = 0; i < d.characters.length; i++) {
    final c = d.characters[i];
    lines.add('char${i + 1}: ${c.positive.trim()}'.trimRight());
    if (c.negative.trim().isNotEmpty) {
      lines.add('[char${i + 1}-] ${c.negative.trim()}');
    }
  }
  return (positive: lines.join('\n'), negative: d.negative.trim());
}

/// [id] 那条消息**上一轮**的提议;它前面一直没出过图就是 null。
///
/// 结果条的差异基线。中间夹几轮纯聊天很常见,所以是「上一份提议」而不是
/// 「上一条消息」。
DrawProposal? prevProposal(List<AssistantMsg> msgs, String id) {
  final i = msgs.indexWhere((m) => m.id == id);
  if (i < 0) return null;
  for (var k = i - 1; k >= 0; k--) {
    final d = msgs[k].draw;
    if (d != null) return d;
  }
  return null;
}

/// 只留最近 [turns] 轮,更早的整轮丢掉。一轮从一句 user 算起 —— 与服务端
/// `history_adapter.apply_turn_window` 同一种数法,开头不会剩一句没头没尾的回复。
/// 不足 [turns] 轮就全留。
///
/// [step] > 1 时窗口一次往前挪 [step] 轮:超出时丢够 [step] 的整数倍,留下的在
/// `turns - step + 1` 到 [turns] 轮之间。逐轮挪的话每轮最早那句都换了一句,整段历史
/// 跟着对不上,前缀缓存一次都打不中;一截一截地丢,中间这几轮开头不动,缓存接得上。
List<Map<String, String>> recentTurns(
  List<Map<String, String>> history,
  int turns, {
  int step = 1,
}) {
  if (turns <= 0) return history;
  final starts = [
    for (final (i, h) in history.indexed)
      if (h['role'] == 'user') i,
  ];
  final over = starts.length - turns;
  if (over <= 0) return history;
  final s = step < 1 ? 1 : step;
  final drop = ((over + s - 1) ~/ s * s).clamp(over, starts.length - 1);
  return history.sublist(starts[drop]);
}

/// [recentTurns] 的窗口一次挪几轮:上下文轮数的四分之一(默认 20 轮时是 5 轮)。
int historyWindowStep(int turns) => turns < 8 ? 1 : turns ~/ 4;

/// 回带给模型的对话历史([entries]),和开头有几条以后几轮都逐字不变([stable])。
typedef ReplayHistory = ({List<Map<String, String>> entries, int stable});

/// 已完成回合 → 发给模型的历史,按 [turns] 轮截好(窗口见 [recentTurns])。
///
/// AI 轮带上当初那个 `nai_draw` 围栏(见 [replayText]),但只留最近 [keepFences] 个:
/// 围栏装的是完整提示词,最新那条是「现在什么样」,上一条是「刚才那版」,再往前只留正文。
/// 失败的那一轮连同它的提问一起丢掉。
///
/// [ReplayHistory.stable] 数到第一条还带着围栏的 AI 回复为止:再出一版图它的围栏就剥了,
/// 从它往后整段对不上;它前面的已经剥过,以后几轮不会再变(直到窗口往前挪)。
ReplayHistory replayHistory(
  List<AssistantMsg> msgs, {
  required int turns,
  int keepFences = 2,
}) {
  final withFence = historyFenceIds(msgs, keepFences);
  final out = <Map<String, String>>[];
  // 按对象认,不按内容:两轮回复一字不差也是两条
  final fenced = Set<Map<String, String>>.identity();
  String? pendingUser;
  for (final m in msgs) {
    switch (m.role) {
      case MsgRole.user:
        pendingUser = m.text;
      case MsgRole.ai:
        // 只发成对的一问一答:没有提问的孤立回复、什么字都没有的回复(图像模型
        // 纯出图那种)连同它的提问一起跳过;只附了图没写字的提问补个占位
        final user = pendingUser;
        pendingUser = null;
        if (user == null) break;
        final fence = withFence.contains(m.id);
        final replay = fence ? replayText(m) : withAskText(m, m.text);
        if (replay.trim().isEmpty) break;
        out.add({
          'role': 'user',
          'content': user.trim().isEmpty ? '[图片]' : user,
        });
        final entry = {'role': 'assistant', 'content': replay};
        out.add(entry);
        if (fence) fenced.add(entry);
      case MsgRole.error:
        pendingUser = null;
    }
  }
  final entries = recentTurns(out, turns, step: historyWindowStep(turns));
  final first = entries.indexWhere(fenced.contains);
  return (entries: entries, stable: first < 0 ? entries.length : first);
}

/// 回带历史时,哪几轮该带上 `nai_draw` 围栏 —— 从后往前数最近 [keep] 个有产出的
/// AI 轮,返回它们的消息 id。
///
/// 只留最近几个而不是全带:围栏装的是完整提示词不是增量,再往前翻是同一幅画的
/// 旧版本,按每个一两百 token 算,一屏历史堆下来比整份预设还大,每个请求都付一遍。
///
/// 也不能只留一个:最新那条说的是**现在**什么样,而「还是把刚才那个加回来吧」
/// 指的是上一版 —— 只留一个模型就看不见刚被去掉的是什么。
Set<String> historyFenceIds(List<AssistantMsg> msgs, int keep) {
  final out = <String>{};
  if (keep <= 0) return out;
  for (var i = msgs.length - 1; i >= 0; i--) {
    final m = msgs[i];
    if (m.role != MsgRole.ai || m.draw == null) continue;
    out.add(m.id);
    if (out.length >= keep) break;
  }
  return out;
}

/// AI 这一轮**提议**的画面。**它不会自己写进创作页** —— 用户点「导入」才写
/// (或者不导入、直接拿它生成)。
///
/// 存的是 AI 的原始产出:角色没有 id,站位可能是空串(AI 只在用户明说方位时才给)。
/// 真正落到创作页时由 [GenerateNotifier.applyAgentCharacters] 补 id、给没摆位的挑空格。
class DrawProposal {
  const DrawProposal({
    this.positive = '',
    this.negative = '',
    this.characters = const [],
    this.width = 0,
    this.height = 0,
    this.count = 1,
    this.variants = const [],
    this.locked = const {},
    this.hidden = const {},
    this.approval = Approval.none,
  });

  final String positive;
  final String negative;
  final List<AgentCharacter> characters;

  /// AI 定的尺寸;0 = 没定,照创作页。超出免费档的要 [sizeApproval] 放行才用。
  final int width;
  final int height;

  /// 每个画面连出几张(换种子),1–[kMaxAgentBatch]。
  final int count;

  /// 连续出图的几个变体,各自是一份完整的画面(没写的字段已经从本体补齐)。
  /// 空 = 只有本体这一个画面。
  final List<DrawProposal> variants;

  /// 出这份提议时用户锁着的字段:导入 / 生成时这几样照创作页,不动。
  final Set<AgentField> locked;

  /// 其中没给 AI 看的提示词(也都在 [locked] 里)。提议上这几样是发问时画布的原样,
  /// 只为结果卡上显示;回带历史时([toDrawJson])抹掉,不然下一轮就漏给模型了。
  final Set<AgentField> hidden;

  /// 要花点数的那部分(超出免费档的尺寸、要扣点的连出)用户点没点头。
  /// 等着 / 不允许时尺寸按免费档、连出不自动开始。
  final Approval approval;

  int get charCount => characters.length;

  bool get hasSize => width > 0 && height > 0;

  /// AI 要的尺寸超出免费档。
  bool get paidSize => hasSize && !isFreeSize(width, height);

  /// 真正拿去出图的尺寸:免费的照用;收费的允许了才用,否则(等着 / 不允许)同比例缩回免费档。
  (int, int)? get effectiveSize {
    if (!hasSize || locked.contains(AgentField.size)) return null;
    if (!paidSize || approval == Approval.approved) return (width, height);
    return freeSizeOf(width, height);
  }

  /// 要连出的画面(尺寸、锁、授权跟着本体),最多 [kMaxAgentBatch] 个。
  ///
  /// 本体就是第 1 个画面,变体是其余的。模型也常把全部画面都写进变体、本体照抄其中一个,
  /// 那时本体和那个变体画的是同一张([_sameFrame]),只算一次 —— 不然要 3 张出 4 张。
  /// 早先只出变体、本体不出:模型照「外层 = 第 1 张,变体 = 其余」写的时候,
  /// 要 3 张只出 2 张,第 1 张导进了创作页却没人出。
  List<DrawProposal> get frames {
    if (variants.isEmpty) return [this];
    DrawProposal frame(DrawProposal v) => DrawProposal(
      positive: v.positive,
      negative: v.negative,
      characters: v.characters,
      width: width,
      height: height,
      locked: locked,
      hidden: hidden,
      approval: approval,
    );
    return [
      if (!variants.any((v) => _sameFrame(v, this))) frame(this),
      for (final v in variants) frame(v),
    ].take(kMaxAgentBatch).toList();
  }

  /// 连出一共几张;1 = 不是连出。
  int get total =>
      locked.contains(AgentField.batch) ? 1 : frames.length * count;

  bool get isBatch => total > 1;

  bool isLocked(AgentField f) => locked.contains(f);

  DrawProposal copyWith({
    String? negative,
    List<DrawProposal>? variants,
    Approval? approval,
  }) => DrawProposal(
    positive: positive,
    negative: negative ?? this.negative,
    characters: characters,
    width: width,
    height: height,
    count: count,
    variants: variants ?? this.variants,
    locked: locked,
    hidden: hidden,
    approval: approval ?? this.approval,
  );

  /// 模型写的那几样,回带历史时照这个形状(不带锁和授权这些本机记账)。
  /// 隐藏的提示词写成空的:模型当初就是这么写的,内容是本机补上去给人看的。
  Map<String, dynamic> toDrawJson() => _drawJson(redact: true);

  Map<String, dynamic> _drawJson({required bool redact, Set<AgentField>? of}) {
    final h = redact ? (of ?? hidden) : const <AgentField>{};
    return {
      'positive': h.contains(AgentField.positive) ? '' : positive,
      'negative': h.contains(AgentField.negative) ? '' : negative,
      'characters': [
        if (!h.contains(AgentField.characters))
          for (final c in characters) c.toJson(),
      ],
      if (hasSize) 'size': '${width}x$height',
      if (count > 1) 'count': count,
      if (variants.isNotEmpty)
        'variants': [
          for (final v in variants) v._drawJson(redact: redact, of: h),
        ],
    };
  }

  /// 存盘用:隐藏的内容照存(结果卡要显示),另记一份哪些是隐藏的。
  Map<String, dynamic> toJson() => {
    ..._drawJson(redact: false),
    if (locked.isNotEmpty) 'locked': [for (final f in locked) f.name],
    if (hidden.isNotEmpty) 'hidden': [for (final f in hidden) f.name],
    if (approval != Approval.none) 'approval': approval.name,
  };

  factory DrawProposal.fromJson(Map<String, dynamic> j) {
    final size = parseDrawSize(j['size']);
    return DrawProposal(
      positive: j['positive']?.toString() ?? '',
      negative: j['negative']?.toString() ?? '',
      characters: [
        if (j['characters'] case final List list)
          for (final e in list)
            if (_asStringMap(e) case final m?) AgentCharacter.fromJson(m),
      ],
      width: size?.$1 ?? 0,
      height: size?.$2 ?? 0,
      count: switch (j['count']) {
        final num n => n.toInt().clamp(1, kMaxAgentBatch),
        _ => 1,
      },
      variants: [
        if (j['variants'] case final List list)
          for (final e in list)
            if (_asStringMap(e) case final m?) DrawProposal.fromJson(m),
      ],
      locked: {
        for (final e in (j['locked'] as List? ?? const []))
          ?AgentField.values.asNameMap()['$e'],
      },
      hidden: {
        for (final e in (j['hidden'] as List? ?? const []))
          ?AgentField.values.asNameMap()['$e'],
      },
      approval: Approval.of(j['approval']),
    );
  }
}

/// 两份画面画的是不是同一张:正向和各角色的正向按 tag / 句子比,不计先后;角色名和
/// 站位也要一样(站位跟着请求发出去,挪了位置就是另一张构图)。负向不算(只换负向
/// 不是另一个画面)。用来认出「本体照抄了某个变体」。
bool _sameFrame(DrawProposal a, DrawProposal b) {
  Set<String> units(String s) => {for (final u in promptUnits(s)) u.key};
  bool same(String x, String y) {
    final ux = units(x), uy = units(y);
    return ux.length == uy.length && ux.containsAll(uy);
  }

  if (!same(a.positive, b.positive)) return false;
  if (a.characters.length != b.characters.length) return false;
  for (final (i, c) in a.characters.indexed) {
    final d = b.characters[i];
    if (c.name.trim() != d.name.trim() ||
        c.position.trim() != d.position.trim() ||
        !same(c.positive, d.positive)) {
      return false;
    }
  }
  return true;
}

/// 一次**已经落到创作页**的写回:改了什么 + 回滚要用的两份快照。
///
/// [before] 是写回**前**的状态(撤销就恢复它);[after] 是写回**后**的状态,
/// 撤销时拿它与当前值比 —— 不一致说明用户自己又改过,得先问一句再回滚,
/// 否则会连他的改动一起吃掉。
class AssistantChange {
  const AssistantChange({
    required this.before,
    required this.after,
    this.undone = false,
    this.canvasId,
    this.sizeBefore,
    this.sizeAfter,
  });

  final PromptSnapshot before;
  final PromptSnapshot after;

  /// AI 改了尺寸时,改之前 / 之后的宽高;没改是 null。撤销时尺寸还是 [sizeAfter] 才退回去
  /// —— 用户自己又调过尺寸就不动他的。
  final (int, int)? sizeBefore;
  final (int, int)? sizeAfter;

  /// 导入到的那张画布;撤销回滚到它身上。null = 多画布之前的老记录(按当前画布)。
  final String? canvasId;

  final bool undone;

  /// 新增的 tag / 句子,按 [after] 里的顺序(怎么算见 [diffPrompt])。
  List<String> get added => [
    for (final u in diffPrompt(before.positive, after.positive).added) u.text,
  ];

  /// 被移除的 tag / 句子,按 [before] 里的顺序。
  List<String> get removed => [
    for (final u in diffPrompt(before.positive, after.positive).removed) u.text,
  ];

  int get charCount => after.characters.length;

  /// 角色列表整个被换掉了吗(数量或任一条目不同)。多角色场景据此换一种回执说法。
  bool get charsChanged {
    if (before.characters.length != after.characters.length) return true;
    for (var i = 0; i < after.characters.length; i++) {
      if (before.characters[i].positive != after.characters[i].positive ||
          before.characters[i].name != after.characters[i].name) {
        return true;
      }
    }
    return false;
  }

  AssistantChange copyWith({bool? undone}) => AssistantChange(
    before: before,
    after: after,
    undone: undone ?? this.undone,
    canvasId: canvasId,
    sizeBefore: sizeBefore,
    sizeAfter: sizeAfter,
  );

  Map<String, dynamic> toJson() => {
    'before': before.toJson(),
    'after': after.toJson(),
    if (undone) 'undone': true,
    if (canvasId != null) 'canvasId': canvasId,
    if (sizeBefore case (final w, final h)) 'sizeBefore': [w, h],
    if (sizeAfter case (final w, final h)) 'sizeAfter': [w, h],
  };

  factory AssistantChange.fromJson(Map<String, dynamic> j) => AssistantChange(
    before: PromptSnapshot.fromJson(_asStringMap(j['before']) ?? const {}),
    after: PromptSnapshot.fromJson(_asStringMap(j['after']) ?? const {}),
    undone: j['undone'] == true,
    canvasId: j['canvasId'] is String ? j['canvasId'] as String : null,
    sizeBefore: _sizeOf(j['sizeBefore']),
    sizeAfter: _sizeOf(j['sizeAfter']),
  );
}

(int, int)? _sizeOf(Object? v) =>
    v is List && v.length == 2 && v[0] is int && v[1] is int
    ? (v[0] as int, v[1] as int)
    : null;

/// 对话里的一条消息。
class AssistantMsg {
  const AssistantMsg({
    required this.id,
    required this.role,
    required this.text,
    required this.at,
    this.reasoning = '',
    this.imageHashes = const [],
    this.withCanvas = false,
    this.mode = AssistantMode.normal,
    this.noDraw = false,
    this.imageIds = const [],
    this.imageBatch = 1,
    this.resources = const {},
    this.tools = const [],
    this.draw,
    this.change,
    this.imageGen,
    this.imageModel,
    this.ask,
    this.usage,
  });

  final String id;
  final MsgRole role;

  /// 这一轮用了多少 token、缓存读到多少、哪个模型、等了多久。仅 [MsgRole.ai];
  /// 老版本存的、图像模型出的那轮为 null。
  final TurnUsage? usage;

  /// AI 这一轮反过来问用户的话。仅 [MsgRole.ai]。用户点的选项(或自己打的字)
  /// 就是下一条提问。
  final AgentAsk? ask;

  /// 正文。user = 用户输入;ai = `AgentResult.replyText`;error = 原始错误内容。
  final String text;

  /// UNIX 毫秒。
  final int at;

  /// 模型这一轮的思考过程(原生思考 + 正文里的 `<Think>` 段,各跳拼起来)。仅 [MsgRole.ai]。
  ///
  /// 只供人看:不进下一轮的对话历史 —— 回带给模型的是它说出口的话,
  /// 不是它的草稿纸。空 = 这个模型不给看,或这条是老版本存的。
  final String reasoning;

  /// 用户这条带的图(blob 键,按附上的顺序)。仅 [MsgRole.user]。
  final List<String> imageHashes;

  /// 从这一轮的提议出过的图(图库条目 id,新的在后)。仅 [MsgRole.ai]。
  ///
  /// NAI 出的只在「图片显示在对话里」开着时才攒 —— 关着的时候出图会把页面切去图库,
  /// 对话里再挂一份是重复;图像模型出的始终攒。图本身**始终**入库,这里存的只是个引用;库里删了
  /// 就查不到,界面按「没有」处理,不留破图。
  final List<String> imageIds;

  /// 最近一批出了几张,即 [imageIds] 末尾这几张一起画。图像模型一轮出多张时大于 1。
  final int imageBatch;

  /// 这一轮结束时的**沿用资源账本**(画师串 / OC)。仅 [MsgRole.ai]。
  ///
  /// 每轮收尾时在本机按「还在不在这幅画里」筛(见 `mergeLedger`),随结果挂在这条消息上,
  /// 下一轮原样带回去。
  ///
  /// 挂在消息上而不是单存一份:这样它跟着会话一起落盘、一起归档,
  /// 「从这里重新开始」也天然把账本退回那一轮 —— 单存一份的话这三件事
  /// 都得各写一遍。发请求时取**最新那条 AI 消息**的。
  final Map<String, Map<String, String>> resources;

  /// **这一轮把创作页的提示词给了 AI**。用户消息与它那条回复上都记一份。
  ///
  /// 与导入同一个道理:AI 读画布也是用户按出来的,不自动发生。存下来是为了事后
  /// 能回答「这轮它到底看没看见我写的词」—— 光看回复分不出来。
  ///
  final bool withCanvas;

  /// 发这一轮时选着的模式(输入框上方的「模式」按钮)。用户消息和它那条回复上都记一份。
  ///
  /// 记的是**用户选的**,不是这一轮实际生效的:换到一份没写这个模式的预设时那一轮
  /// 什么都不加,但对话还是那段漫画对话,换回来得接着是漫画。打开历史时靠用户消息上的
  /// 这份恢复模式。
  final AssistantMode mode;

  /// 发这一轮时助手设置里「纯文本格式」开没开,决定提议怎么显示([promptAsText])。
  /// 仅 [MsgRole.ai]。
  final bool noDraw;

  /// 这一轮的提议**显示成纯文本**:「纯文本格式」开着时发的,只给复制,不出结果卡、
  /// 不导入、不出图。
  ///
  /// 看的是这一轮发出去时开没开,不是现在的设置:关掉之后,前面已经显示出来的东西
  /// 不跟着变样。
  bool get promptAsText => role == MsgRole.ai && draw != null && noDraw;

  /// 这一轮查了哪些资料。仅 [MsgRole.ai]。
  final List<ToolTrace> tools;

  /// AI 这一轮**提议**的画面。仅 [MsgRole.ai] 且有绘图产出时非空 ——
  /// 纯聊天轮为 null,界面据此不出结果卡。
  ///
  /// **有提议不等于改过创作页**:写回要用户在卡上点「导入」。
  final DrawProposal? draw;

  /// 用户点过「导入」之后才有:那一次写回的记录(含撤销要用的两份快照)。
  final AssistantChange? change;

  /// 选着图像模型时这一轮的出图请求。仅 [MsgRole.ai];这种消息没有正文,出的图在 [imageIds]。
  final ImageGenSpec? imageGen;

  /// [imageGen] 用的图像模型(`image_gen/image_models.dart` 的 key),重新生成照用它。
  final String? imageModel;

  AssistantMsg copyWith({
    String? text,
    List<ToolTrace>? tools,
    AssistantChange? change,
    List<String>? imageIds,
    int? imageBatch,
    DrawProposal? draw,
  }) => AssistantMsg(
    id: id,
    role: role,
    text: text ?? this.text,
    at: at,
    reasoning: reasoning,
    imageHashes: imageHashes,
    withCanvas: withCanvas,
    mode: mode,
    noDraw: noDraw,
    imageIds: imageIds ?? this.imageIds,
    imageBatch: imageBatch ?? this.imageBatch,
    resources: resources,
    tools: tools ?? this.tools,
    draw: draw ?? this.draw,
    change: change ?? this.change,
    imageGen: imageGen,
    imageModel: imageModel,
    ask: ask,
    usage: usage,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'role': role.name,
    'text': text,
    'at': at,
    if (reasoning.isNotEmpty) 'reasoning': reasoning,
    if (imageHashes.isNotEmpty) 'imageHashes': imageHashes,
    if (withCanvas) 'withCanvas': true,
    if (mode != AssistantMode.normal) 'mode': mode.name,
    if (noDraw) 'noDraw': true,
    if (imageIds.isNotEmpty) 'imageIds': imageIds,
    if (imageBatch > 1) 'imageBatch': imageBatch,
    if (resources.isNotEmpty) 'resources': resources,
    if (tools.isNotEmpty) 'tools': [for (final t in tools) t.toJson()],
    if (draw != null) 'draw': draw!.toJson(),
    if (change != null) 'change': change!.toJson(),
    if (imageGen != null) 'imageGen': imageGen!.toJson(),
    'imageModel': ?imageModel,
    if (ask != null) 'ask': ask!.toJson(),
    if (usage != null) 'usage': usage!.toJson(),
  };

  factory AssistantMsg.fromJson(Map<String, dynamic> j) => AssistantMsg(
    id: j['id']?.toString() ?? '',
    role: MsgRole.values.asNameMap()[j['role']] ?? MsgRole.ai,
    text: j['text']?.toString() ?? '',
    at: _optInt(j['at']) ?? 0,
    reasoning: j['reasoning']?.toString() ?? '',
    imageHashes: [
      if (j['imageHashes'] case final List list)
        for (final e in list) '$e',
      // 只带一张图时代的存档
      if (j['imageHash'] case final String h when h.isNotEmpty) h,
    ],
    withCanvas: j['withCanvas'] == true,
    mode: AssistantMode.values.asNameMap()[j['mode']] ?? AssistantMode.normal,
    noDraw: j['noDraw'] == true,
    imageIds: [
      if (j['imageIds'] case final List list)
        for (final e in list) '$e',
    ],
    imageBatch: (_optInt(j['imageBatch']) ?? 1).clamp(1, kMaxImageCount),
    resources: decodeResources(j['resources']),
    tools: [
      if (j['tools'] case final List list)
        for (final e in list)
          if (_asStringMap(e) case final m?) ToolTrace.fromJson(m),
    ],
    draw: switch (_asStringMap(j['draw'])) {
      final m? => DrawProposal.fromJson(m),
      null => null,
    },
    change: switch (_asStringMap(j['change'])) {
      final m? => AssistantChange.fromJson(m),
      null => null,
    },
    imageGen: ImageGenSpec.fromJson(j['imageGen']),
    imageModel: j['imageModel'] is String ? j['imageModel'] as String : null,
    ask: AgentAsk.fromJson(j['ask']),
    usage: TurnUsage.fromJson(j['usage']),
  );
}

/// 一段归档的对话。
class ArchivedSession {
  ArchivedSession({required this.id, required this.msgs, required this.at});

  /// = 归档时刻的 UNIX 毫秒,同时作为列表键。
  final int id;
  final List<AssistantMsg> msgs;

  /// 最后一条消息的时间(列表按它排)。
  final int at;

  late final String? _firstUserText = _computeFirstUserText();
  late final String preview = _computePreview();
  late final int turns = msgs.where((m) => m.role == MsgRole.user).length;
  late final bool hasError = msgs.any((m) => m.role == MsgRole.error);

  /// 这段对话最终攒出多少 tag —— 用户回头找它的真正理由,所以列表上只显示这个数。
  /// 和结果条上「生成了 N tag」同一个数法([countTags])。
  late final int tagCount = _computeTagCount();

  /// 标题取第一句用户输入。
  String get title => _firstUserText ?? l10nNow.untitledChat;

  String? _computeFirstUserText() {
    for (final m in msgs) {
      if (m.role == MsgRole.user && m.text.trim().isNotEmpty) {
        return m.text.trim();
      }
    }
    return null;
  }

  String _computePreview() {
    for (final m in msgs.reversed) {
      if (m.role == MsgRole.ai && m.text.trim().isNotEmpty) {
        return m.text.trim();
      }
    }
    return '';
  }

  int _computeTagCount() {
    for (final m in msgs.reversed) {
      final c = m.change;
      if (c != null && !c.undone) {
        final mainPos = c.after.sections != null
            ? joinSections(c.after.sections!, c.after.positive, positive: true)
            : c.after.positive;
        return countTags(mainPos, [
          for (final ch in c.after.characters)
            if (ch.enabled) ch.positive,
        ]);
      }
      final d = m.draw;
      if (d != null) {
        return countTags(d.positive, [
          for (final ch in d.characters) ch.positive,
        ]);
      }
    }
    return 0;
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'at': at,
    'msgs': [for (final m in msgs) m.toJson()],
  };

  factory ArchivedSession.fromJson(Map<String, dynamic> j) {
    final msgs = [
      if (j['msgs'] case final List list)
        for (final e in list)
          if (_asStringMap(e) case final m?) AssistantMsg.fromJson(m),
    ];
    return ArchivedSession(
      id: _optInt(j['id']) ?? 0,
      msgs: msgs,
      at: _optInt(j['at']) ?? (msgs.isEmpty ? 0 : msgs.last.at),
    );
  }
}

/// 历史会话列表、用量页上的相对时间:今天报时分,昨天报「昨天 HH:mm」,更早报「M/d」。
String relativeWhen(int ms) {
  if (ms <= 0) return '';
  final t = DateTime.fromMillisecondsSinceEpoch(ms);
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final that = DateTime(t.year, t.month, t.day);
  String two(int v) => v.toString().padLeft(2, '0');
  final hm = '${two(t.hour)}:${two(t.minute)}';
  final diff = today.difference(that).inDays;
  if (diff == 0) {
    return now.difference(t).inMinutes < 3 ? l10nNow.justNow : hm;
  }
  if (diff == 1) return l10nNow.dateYesterday(hm);
  return '${t.month}/${t.day}';
}
