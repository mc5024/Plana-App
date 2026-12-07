/// 在本机跑 agent 循环:规则、工具、资料、占位符、账本、回复解析与重试全在手机上做。
/// 模型经 [LlmProvider]:自定义接口直连,后端模型经后端的模型通道。工具的联网来源
/// (语义搜词、Wiki 摘要、角色候选筛选)请求后端的公开接口。
///
/// 出错后按设置重发几次;开启时最后一次重发剥掉附图。
/// 一次尝试里,工具结果和写坏的出图块回灌给模型接着跑;回复像拒绝就原地重掷。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

import '../../../core/net/gen_abort.dart';
import '../../../l10n/l10n.dart';
import '../agent_trace.dart';
import '../domain/agent_event.dart';
import '../domain/agent_result.dart';
import '../domain/agent_scope.dart';
import '../domain/turn_request.dart';
import '../domain/usage.dart';
import '../llm/llm_image.dart';
import '../llm/llm_provider.dart';
import '../presets/default_rules.dart';
import '../presets/preset_rule.dart';
import '../protocol/fenced_protocol.dart';
import '../protocol/reply_parser.dart';
import '../protocol/tool_protocol.dart';
import '../tools/agent_tool.dart';
import '../tools/ask_tool.dart';
import '../tools/my_library.dart';
import '../tools/tool_context.dart';
import '../tools/tool_registry.dart';
import '../tools/web_search.dart' show WebAccess;
import 'agent_runtime.dart';
import 'ledger.dart';
import 'placeholders.dart';
import 'prompt_assets.dart';
import 'prompt_composer.dart';
import 'refusal.dart';

/// 一次尝试里回灌让模型重写的次数上限(出图块写坏、工具轮数用完还在调)。
const _maxFixes = 2;

/// 自定义接口单跳超时(秒)。
const kCustomHopTimeout = Duration(seconds: 180);

/// 空用户历史消息占位文本。
const _kEmptyUserPlaceholder = '[图片]';

final _historyDrawFence = RegExp(
  r'^[ \t]*```[ \t]*nai_draw[ \t]*\r?\n(.*?)^[ \t]*```[ \t]*\r?$',
  multiLine: true,
  dotAll: true,
  caseSensitive: false,
);

/// 规范化历史消息:过滤空 assistant、补空 user 占位、去开头非 user、合并相邻同 role。
/// [dropTrailingUser] 为 true 时再移除末尾未配对的 user,避免与本轮 user 连续。
List<LlmMessage> normalizeHistory(
  List<LlmMessage> raw, {
  bool dropTrailingUser = false,
}) {
  final out = <LlmMessage>[];
  for (final m in raw) {
    final role = m.role == 'assistant' ? 'assistant' : 'user';
    final trimmed = m.content.trim();
    if (role == 'assistant') {
      if (trimmed.isEmpty) continue;
    }
    final content = role == 'user' && trimmed.isEmpty
        ? _kEmptyUserPlaceholder
        : m.content;
    if (out.isEmpty) {
      if (role != 'user') continue;
      out.add((role: role, content: content, images: m.images));
      continue;
    }
    final last = out.last;
    if (last.role == role) {
      out[out.length - 1] = (
        role: role,
        content: '${last.content}\n\n$content',
        images: [...last.images, ...m.images],
      );
    } else {
      out.add((role: role, content: content, images: m.images));
    }
  }
  if (dropTrailingUser) {
    while (out.isNotEmpty && out.last.role == 'user') {
      out.removeLast();
    }
  }
  return out;
}

Duration _default429Backoff(int attempt) {
  final shift = attempt.clamp(0, 3);
  return Duration(seconds: math.min(8, 1 << shift));
}

Future<void> _sleepAbortable(Duration delay, GenAbort? abort) {
  if (delay <= Duration.zero || abort?.aborted == true) {
    return Future.value();
  }
  final done = Completer<void>();
  final timer = Timer(delay, () {
    if (!done.isCompleted) done.complete();
  });
  abort?.whenAbort(() {
    timer.cancel();
    if (!done.isCompleted) done.complete();
  });
  return done.future;
}

class LocalAgentRuntime implements AgentRuntime {
  LocalAgentRuntime({
    required this.provider,
    this.route = AgentTrace.routeCustom,
    this.offline,
    this.online,
    this.web,
    this.tools = kAgentTools,
    this.protocol = const FencedToolProtocol(),
    this.hopTimeout = kCustomHopTimeout,
    this.backoff429,
  });

  final LlmProvider provider;

  @override
  final String route;

  /// 离线词库;null = 读不出来。
  final TagLookup? offline;

  /// 联网的标签服务;null = 没有后端地址。
  final OnlineTags? online;

  /// 搜网页 / 读网页;null = 没配好。
  final WebAccess? web;

  /// 全部工具;这一轮用哪些看工具设置。
  final List<AgentTool> tools;

  final ToolProtocol protocol;

  /// 单跳请求超时(传递给 [LlmProvider.chat])。
  final Duration hopTimeout;

  /// 429 重试退避时长计算(未传时用 1s/2s/4s/8s 指数退避)。
  final Duration Function(int attempt)? backoff429;

  @override
  Stream<AgentEvent> run(
    AgentTurnRequest req, {
    AgentTrace? trace,
    GenAbort? abort,
  }) async* {
    if (abort?.aborted == true) return;
    final client = http.Client();
    abort?.whenAbort(client.close);
    try {
      final texts = await PromptTexts.load();
      if (abort?.aborted == true) return;
      final rules =
          req.customRules ?? await bundledRules(rulesFamilyOf(req.imageModel));
      if (abort?.aborted == true) return;
      final active = enabledTools(req.tools, tools);
      final placeholders = req.tools.ocPlaceholders;
      final artists = libArtistsOf(req.artists);
      final remembered = healRememberedArtists(req.resources, artists);
      final ctx = ToolContext(
        userText: req.userText,
        settings: req.tools,
        texts: texts,
        artists: artists,
        ocs: libOcsOf(req.ocs),
        remembered: remembered,
        offline: offline,
        online: online,
        web: web,
      );

      // 附图逐张串行解码压缩,避免多张大图并发全解码 OOM;预取与其并行执行
      Future<List<LlmImage>> prepareImages() async {
        final out = <LlmImage>[];
        for (final i in req.images) {
          if (abort?.aborted == true) return out;
          out.add(await prepareLlmImage(i));
        }
        return out;
      }

      final (blocks, imgs) = await (
        Future.wait([for (final t in active) _prefetch(t, ctx)]),
        prepareImages(),
      ).wait;
      if (abort?.aborted == true) return;
      // 账本里记着的画师串都进映射:历史里的完整串要折回占位符
      for (final e in (remembered['artist'] ?? const {}).entries) {
        if (e.key.isNotEmpty && e.value.isNotEmpty) {
          ctx.artistPlan.add(e.key, e.value);
        }
      }
      final baseThisTurn = <String, Map<String, String>>{};
      for (final b in blocks.nonNulls) {
        _mergeResources(baseThisTurn, b.resources);
      }
      final block = [for (final b in blocks.nonNulls) b.text].join('\n\n');

      final system = composeSystemPrompt(
        rules: rules,
        modes: req.modeKeys,
        prefix: req.prefixPrompt,
        toolLayer: active.isEmpty ? '' : await protocol.conventions(),
        outputFormat: await outputFormatText(),
        toolList: await protocol.toolList(active),
        notes: [
          for (final t in active) await t.systemNote(ctx),
          ...scopeNotes(req, texts),
        ],
      );
      if (abort?.aborted == true) return;
      final artistTokens = ctx.artistPlan.tokens;
      final ocTokens = ctx.ocPlan.tokens;
      trace
        ?..prequery = {
          'tools': [for (final t in active) t.name],
          'block': block,
          'this_turn': baseThisTurn,
          'artist_placeholders': artistTokens,
          if (placeholders) 'oc_placeholders': ocTokens,
        }
        ..system = system;

      // 用户输入、画布和历史里认得出的完整资源折成占位符 —— 画师串始终折叠,OC 受开关控制
      String collapse(String v) {
        var out = collapseArtistStrings(v, artistTokens);
        if (placeholders) out = collapseArtistStrings(out, ocTokens);
        return out;
      }

      final canvas = req.canvas;
      final canvasBlock = canvas == null
          ? ''
          : canvasBlockOf(canvas, texts.get('canvas_intro'));
      final history = normalizeHistory([
        for (final h in req.history)
          (
            role: h['role'] ?? 'user',
            content: _collapseHistoryContent(h['content'] ?? '', collapse),
            images: const <LlmImage>[],
          ),
      ], dropTrailingUser: true);
      final asked = [
        collapse(req.userText),
        collapse(canvasBlock),
      ].where((s) => s.isNotEmpty);
      // 当前尺寸跟着本轮这条走,不进系统提示(见 [sizeNote])
      final size = sizeNote(req, texts);

      // 本轮这条用户消息。剥图重发时去掉附图,末尾补一句说明
      List<LlmMessage> messagesFor({required bool noImage}) {
        final parts = [
          ...asked,
          if (noImage && asked.isEmpty && block.isEmpty)
            texts.get('retry_image_only'),
          if (size.isNotEmpty) size,
          if (block.isNotEmpty) block,
          if (noImage) texts.get('retry_no_image'),
        ];
        return [
          ...history,
          (
            role: 'user',
            content: parts.join('\n\n'),
            images: noImage ? const <LlmImage>[] : imgs,
          ),
        ];
      }

      // 逐字显示要设置开着、模型也能边写边吐
      final live = req.stream && provider.capabilities.streaming;
      final attempts = req.retries + 1;
      // 各次尝试的用量记在一起:断线重发的那次也花了钱
      final usage = <TokenUsage?>[];
      bool stripOn(int attempt) =>
          req.retryStripImage &&
          imgs.isNotEmpty &&
          attempt > 0 &&
          attempt == attempts - 1;
      for (var attempt = 0; ; attempt++) {
        if (abort?.aborted == true) return;
        final msgs = messagesFor(noImage: stripOn(attempt));
        if (attempt == 0) {
          trace?.messages = [
            for (final m in msgs)
              {
                'role': m.role,
                'content': m.content,
                if (m.images.isNotEmpty)
                  'images': [
                    for (final i in m.images)
                      '<${i.mime} base64 ${i.data.length} 字符>',
                  ].join(' '),
              },
          ];
        }
        final turn = _Turn(
          req: req,
          live: live,
          trace: trace,
          client: client,
          provider: provider,
          protocol: protocol,
          texts: texts,
          active: active,
          ctx: ctx,
          system: system,
          artists: artists,
          remembered: remembered,
          thisTurn: {
            for (final e in baseThisTurn.entries)
              e.key: Map<String, String>.of(e.value),
          },
          hopTimeout: hopTimeout,
          usage: usage,
          abort: abort,
        );
        try {
          await for (final e in turn.attempt(msgs)) {
            if (abort?.aborted == true) return;
            yield e;
          }
          return;
        } on _Refused catch (e) {
          if (abort?.aborted == true) return;
          // 同一份上下文重掷过还在拒绝,降级也救不回来。报错收场,这一轮不进历史
          throw AgentFailure(
            l10nNow.assistantRefused('${req.rerolls}', e.keyword),
            retryable: false,
          );
        } catch (e) {
          if (abort?.aborted == true) return;
          if (attempt + 1 >= attempts || !_retryable(e)) rethrow;
          if (e is AgentFailure && e.status == 429) {
            final delay = (backoff429 ?? _default429Backoff)(attempt);
            await _sleepAbortable(delay, abort);
            if (abort?.aborted == true) return;
          }
          trace?.event('retry', {
            'error': '$e',
            'no_image': stripOn(attempt + 1),
          });
          yield const AgentDelta(reset: true);
        }
      }
    } finally {
      client.close();
    }
  }

  /// 参数错、鉴权错、余额不足、资源不存在、或已标记不可重试的错误不再外层重试;429 保留退避重试。
  static bool _retryable(Object e) =>
      !(e is AgentFailure &&
          (!e.retryable ||
              const {400, 401, 402, 403, 404, 422}.contains(e.status)));

  /// 预取失败不拖垮这一轮:没有这块资料,模型还能自己调工具查。
  static Future<ToolBlock?> _prefetch(AgentTool t, ToolContext ctx) async {
    try {
      return await t.prefetch(ctx);
    } catch (_) {
      return null;
    }
  }
}

typedef _CallResult = ({ToolOutcome? outcome, String? error});

/// 原地重掷用完仍像拒绝。
class _Refused implements Exception {
  const _Refused(this.keyword);

  final String keyword;
}

/// 一轮里各次尝试共用的东西。
class _Turn {
  _Turn({
    required this.req,
    required this.live,
    required this.trace,
    required this.client,
    required this.provider,
    required this.protocol,
    required this.texts,
    required this.active,
    required this.ctx,
    required this.system,
    required this.artists,
    required this.remembered,
    required this.thisTurn,
    required this.hopTimeout,
    required this.usage,
    this.abort,
  });

  final AgentTurnRequest req;

  /// 逐字显示:每帧推给气泡。
  final bool live;
  final AgentTrace? trace;
  final http.Client client;
  final LlmProvider provider;
  final ToolProtocol protocol;
  final PromptTexts texts;
  final List<AgentTool> active;
  final ToolContext ctx;
  final String system;
  final List<LibArtist> artists;
  final Map<String, Map<String, String>> remembered;

  /// 本轮命中的资源(预取块 + 工具结果)。
  final Map<String, Map<String, String>> thisTurn;

  final Duration hopTimeout;
  final GenAbort? abort;

  /// 拒绝重掷已用的次数。
  var rerolls = 0;

  /// 这一轮每次请求模型的用量,按先后,出错重发、拒绝重掷的那几次也算(钱一样花了)。
  /// null = 那次接口没报。每次尝试换一个 [_Turn],这份由外面传进来接着记。
  final List<TokenUsage?> usage;

  /// 一次尝试:从 [base] 起一跳跳问模型,直到交出能用的回复。
  Stream<AgentEvent> attempt(List<LlmMessage> base) async* {
    final msgs = List.of(base);
    // 同工具同参数的结果,一次尝试里只真跑一次
    final cache = <String, ToolOutcome>{};
    var rounds = 0;
    var fixes = 0;
    // 每一跳的思考都留着:查资料那几跳里想的(「先查一下这个角色」)和最后一跳一样
    // 是这一轮怎么想出来的,只留最后一跳就看不出它为什么去查
    final thoughts = <String>[];
    while (true) {
      if (abort?.aborted == true) return;
      final hopStart = trace?.sinceStart() ?? 0;
      var raw = '';
      var native = '';
      TokenUsage? used;
      var heard = false;
      String? lastLiveText;
      String? lastLiveReasoning;
      try {
        await for (final c in provider.chat(
          LlmRequest(
            system: system,
            messages: msgs,
            think: req.think,
            turnStart: base.length - 1,
            stable: req.historyStable.clamp(0, req.history.length),
          ),
          client: client,
          stream: live,
          timeout: hopTimeout,
          onUsage: (u) => used = u,
        )) {
          if (abort?.aborted == true) {
            if (heard || used != null) usage.add(used);
            return;
          }
          heard = true;
          raw = c.text;
          native = c.reasoning;
          // 关着逐字显示时一帧都不推:气泡老老实实转圈到出结果。
          // 内容没变的帧(只带用量、心跳)不重复推
          if (live) {
            final delta = liveDeltaOf(c);
            if (delta.text != lastLiveText ||
                delta.reasoning != lastLiveReasoning) {
              lastLiveText = delta.text;
              lastLiveReasoning = delta.reasoning;
              yield delta;
            }
          }
        }
      } catch (_) {
        // 答到一半断了、要重发:这次也记上,模型已经开始答,钱多半花了。
        // 连上就被拒(429、5xx)的不记 —— 那种不计费
        if (heard || used != null) usage.add(used);
        rethrow;
      }
      final think = joinThoughts([native, streamView(raw).think]);
      usage.add(used);
      if (abort?.aborted == true) return;
      final hop = <String, Object?>{
        't': hopStart,
        'ms': (trace?.sinceStart() ?? 0) - hopStart,
        'reply': raw,
        if (think.isNotEmpty) 'reasoning': think,
        if (used case final u?) 'usage': u.toJson(),
      };
      trace?.hops.add(hop);
      if (raw.trim().isEmpty) throw AgentFailure(l10nNow.modelEmptyReply);

      final calls = active.isEmpty
          ? const ParsedToolCalls([])
          : protocol.parse(raw);
      // 反问用户:不执行、不回灌,这一轮就此收尾(pi 的 terminate)。同一跳里别的调用
      // 一并作废 —— 问题的答案可能让它们都不必查了
      final asked = active.any((t) => t.name == AskUserTool.toolName)
          ? calls.calls
                .where((c) => c.name == AskUserTool.toolName)
                .map((c) => askOf(c.args))
                .nonNulls
                .firstOrNull
          : null;
      if (asked != null) {
        thoughts.add(think);
        hop['ask'] = asked.toJson();
        ParsedReply parsed;
        try {
          parsed = parseReply(
            raw,
            texts,
            positiveOptional: req.locked.contains(AgentField.positive),
          );
        } on OutputFailure {
          parsed = ParsedReply(streamView(raw).body, null);
        }
        yield AgentDone(
          _finish(
            // 问的那一轮不出图:答案回来再画
            ParsedReply(parsed.reply, null, parsed.repairs),
            reasoning: [
              for (final t in thoughts)
                if (t.isNotEmpty) t,
            ].join('\n\n'),
            ask: asked,
          ),
        );
        return;
      }
      if (!calls.isEmpty) {
        if (rounds < req.maxToolRounds) {
          rounds++;
          thoughts.add(think);
          msgs.add((role: 'assistant', content: raw, images: const []));
          hop['tool_calls'] = [
            for (final c in calls.calls) {'name': c.name, 'arguments': c.args},
            for (final b in calls.broken) {'broken': b.body, 'error': b.error},
          ];
          final results = <ToolCallResult>[];
          await for (final e in _runCalls(calls.calls, cache, results)) {
            if (abort?.aborted == true) return;
            yield e;
          }
          if (abort?.aborted == true) return;
          final message = protocol.resultMessage(results, calls.broken, texts);
          hop['tool_results'] = message;
          msgs.add((role: 'user', content: message, images: const []));
          continue;
        }
        if (fixes < _maxFixes) {
          fixes++;
          thoughts.add(think);
          _feedback(msgs, hop, raw, texts.get('tool_limit'));
          continue;
        }
      }

      final ParsedReply parsed;
      try {
        parsed = parseReply(
          raw,
          texts,
          positiveOptional: req.locked.contains(AgentField.positive),
        );
      } on OutputFailure catch (e) {
        if (fixes >= _maxFixes) {
          throw AgentFailure(
            _clip('${l10nNow.modelBadDraw('$_maxFixes')}\n${raw.trim()}'),
            retryable: false,
          );
        }
        fixes++;
        thoughts.add(think);
        _feedback(msgs, hop, raw, e.instruction);
        continue;
      }
      if (parsed.repairs.isNotEmpty) hop['repairs'] = parsed.repairs;
      if (parsed.reply.isEmpty && parsed.draw == null) {
        throw AgentFailure(l10nNow.modelEmptyReply);
      }
      // 重掷关着就不判拒绝,回复照常交出去
      if (parsed.draw == null && req.rerolls > 0) {
        if (refusalHit(parsed.reply, req.refusalKeywords) case final hit?) {
          hop['refusal'] = hit;
          if (rerolls >= req.rerolls) throw _Refused(hit);
          rerolls++;
          // 原地重掷:什么都不回灌,同一份上下文再要一次。拒绝的话进了上下文,
          // 模型看着自己刚说过的更容易顺着说下去
          if (live) yield const AgentDelta();
          continue;
        }
      }
      thoughts.add(think);
      if (abort?.aborted == true) return;
      // 被判拒绝重掷掉的那几跳不算:那段回复已经扔了,它的思考跟着扔
      yield AgentDone(
        _finish(
          parsed,
          // 跳与跳之间空一行
          reasoning: [
            for (final t in thoughts)
              if (t.isNotEmpty) t,
          ].join('\n\n'),
        ),
      );
      return;
    }
  }

  /// 同一跳的调用并行跑。同工具同参数只真跑一次,重复的给上次结果 + 提醒:
  /// 直接报错反而容易让模型换个写法再试。
  Stream<AgentEvent> _runCalls(
    List<ToolCall> calls,
    Map<String, ToolOutcome> cache,
    List<ToolCallResult> results,
  ) async* {
    if (abort?.aborted == true) return;
    final keys = [for (final c in calls) _signature(c)];
    final pending = <String, Future<_CallResult>>{};
    final repeat = <bool>[];
    for (final (i, c) in calls.indexed) {
      if (abort?.aborted == true) return;
      yield AgentToolCall(c.name, c.args);
      final cached = cache[keys[i]];
      repeat.add(cached != null || pending.containsKey(keys[i]));
      pending[keys[i]] ??= cached != null
          ? Future.value((outcome: cached, error: null))
          : _call(c);
    }
    final done = <String, _CallResult>{};
    for (final e in pending.entries) {
      if (abort?.aborted == true) return;
      done[e.key] = await e.value;
    }
    if (abort?.aborted == true) return;
    for (final (i, c) in calls.indexed) {
      if (abort?.aborted == true) return;
      final r = done[keys[i]]!;
      final outcome = r.outcome;
      if (outcome != null && !repeat[i]) {
        cache[keys[i]] = outcome;
        // 工具查到的画师串记进映射:模型照着返回的 placeholder 写,出图前要认得出来
        for (final e in (outcome.resources['artist'] ?? const {}).entries) {
          ctx.artistPlan.add(e.key, e.value);
        }
        _mergeResources(thisTurn, outcome.resources);
      }
      yield AgentToolResult(c.name, outcome?.summary ?? r.error ?? '');
      results.add(
        ToolCallResult(
          c,
          data: outcome?.data,
          error: r.error,
          repeat: repeat[i] && outcome != null,
        ),
      );
    }
  }

  Future<_CallResult> _call(ToolCall c) async {
    final tool = active.where((t) => t.name == c.name).firstOrNull;
    if (tool == null) {
      return (
        outcome: null,
        error: texts.get('unknown_tool', {'name': c.name}),
      );
    }
    try {
      return (outcome: await tool.call(ctx, c.args), error: null);
    } catch (e) {
      return (outcome: null, error: '$e');
    }
  }

  /// 回复读不出来:把它和要求重写的话接进消息里,让模型再写一次。
  void _feedback(
    List<LlmMessage> msgs,
    Map<String, Object?> hop,
    String raw,
    String instruction,
  ) {
    hop['feedback'] = instruction;
    msgs
      ..add((role: 'assistant', content: raw, images: const []))
      ..add((role: 'user', content: instruction, images: const []));
  }

  AgentResult _finish(
    ParsedReply parsed, {
    String reasoning = '',
    AgentAsk? ask,
  }) {
    final placeholders = req.tools.ocPlaceholders;
    final resolve = artistResolver(ctx.artistPlan, artists);
    final expanded = expandDraw(parsed.draw, resolve);
    final draw = placeholders ? expandOcDraw(expanded, ctx.ocPlan) : expanded;
    final named = namesInReply(parsed.reply, resolve);
    final reply = placeholders ? namesInOcReply(named, ctx.ocPlan) : named;
    final ledger = mergeLedger(
      remembered,
      thisTurn,
      draw,
      rememberOcs: placeholders,
    );
    trace?.event('final', {
      'reply': reply,
      'draw': parsed.draw,
      if (draw != parsed.draw) 'draw_expanded': draw,
      'resources': ledger,
    });
    return _resultOf(
      reply,
      draw,
      ledger,
      reasoning: reasoning,
      ask: ask,
      usage: List.of(usage),
    );
  }
}

/// 编辑范围的说明,补在系统提示末尾。真正的拦截在写回那头(见
/// `proposalSendState`),这里只是让模型别白写。
///
/// 只放设置(改得少):当前尺寸这种一轮一变的放在本轮那条消息里(见 [sizeNote]),
/// 不然系统提示一变,后面整段历史的缓存全作废。
///
/// 隐藏的提示词单独一句(别猜、留空),锁定那句只列看得见的 —— 「照画面原样抄回来」
/// 对看不见的那几样做不到。
List<String> scopeNotes(AgentTurnRequest req, PromptTexts texts) {
  final locked = [
    for (final f in AgentField.values)
      if (req.locked.contains(f) && !req.hidden.contains(f))
        texts.get('scope_${f.name}'),
  ];
  final hidden = [
    for (final f in kPromptFields)
      if (req.hidden.contains(f)) texts.get('scope_${f.name}'),
  ];
  return [
    if (locked.isNotEmpty)
      texts.get('scope_locked', {'fields': locked.join('、')}),
    if (hidden.isNotEmpty)
      texts.get('scope_hidden', {'fields': hidden.join('、')}),
  ];
}

/// 当前尺寸那句,接在本轮那条用户消息里;尺寸锁着、不知道尺寸时是空串。
String sizeNote(AgentTurnRequest req, PromptTexts texts) {
  final w = req.canvasWidth, h = req.canvasHeight;
  if (w <= 0 || h <= 0 || req.locked.contains(AgentField.size)) return '';
  return texts.get('current_size', {
    'width': '$w',
    'height': '$h',
    'tier': texts.get(isFreeSize(w, h) ? 'size_free' : 'size_paid'),
  });
}

String _collapseHistoryContent(
  String content,
  String Function(String) collapse,
) {
  if (!content.contains('nai_draw')) return collapse(content);
  final out = StringBuffer();
  var last = 0;
  for (final m in _historyDrawFence.allMatches(content)) {
    out.write(collapse(content.substring(last, m.start)));
    final body = m[1]!.trim();
    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      decoded = null;
    }
    if (decoded is Map<String, dynamic>) {
      out.write(
        '```nai_draw\n${jsonEncode(_collapseDrawMap(decoded, collapse))}\n```',
      );
    } else {
      out.write(collapse(m[0]!));
    }
    last = m.end;
  }
  if (last == 0) return collapse(content);
  out.write(collapse(content.substring(last)));
  return out.toString();
}

Map<String, dynamic> _collapseDrawMap(
  Map<String, dynamic> draw,
  String Function(String) collapse,
) => {
  ...draw,
  if (draw['positive'] is String)
    'positive': collapse(draw['positive'] as String),
  if (draw['negative'] is String)
    'negative': collapse(draw['negative'] as String),
  if (draw['characters'] case final List chars)
    'characters': [
      for (final c in chars)
        c is Map<String, dynamic>
            ? {
                ...c,
                if (c['positive'] is String)
                  'positive': collapse(c['positive'] as String),
                if (c['negative'] is String)
                  'negative': collapse(c['negative'] as String),
              }
            : c,
    ],
};

/// 同工具同参数的认法:参数按键排好再编码,键序不同也算同一次。
String _signature(ToolCall c) => '${c.name}:${jsonEncode(_sorted(c.args))}';

Object? _sorted(Object? v) => switch (v) {
  Map() => {
    for (final k in v.keys.map((k) => '$k').toList()..sort()) k: _sorted(v[k]),
  },
  List() => [for (final x in v) _sorted(x)],
  _ => v,
};

void _mergeResources(
  Map<String, Map<String, String>> into,
  Map<String, Map<String, String>> add,
) {
  for (final e in add.entries) {
    if (e.value.isEmpty) continue;
    (into[e.key] ??= {}).addAll(e.value);
  }
}

String _clip(String s) => s.length > AgentFailure.kMaxBody
    ? '${s.substring(0, AgentFailure.kMaxBody)}…'
    : s;

AgentResult _resultOf(
  String reply,
  Map<String, dynamic>? draw,
  Map<String, Map<String, String>> resources, {
  String reasoning = '',
  AgentAsk? ask,
  List<TokenUsage?> usage = const [],
}) {
  final d = draw ?? const <String, dynamic>{};
  return AgentResult(
    usage: usage,
    // 只有出图块没有正文时空着,界面按有没有出图补一句
    replyText: reply,
    // 正面锁着 / 隐藏时模型可以留空,有没有出图块不能再只看 positive
    drew: draw != null,
    reasoning: reasoning,
    positive: d['positive']?.toString() ?? '',
    negative: d['negative']?.toString() ?? '',
    characters: _charactersOf(d),
    // 并好的账本原样带出去。不能回空:下一轮拿最新那条 AI 消息的账本发,回空等于冲掉记着的画风
    resources: resources,
    ask: ask,
    size: d['size']?.toString() ?? '',
    count: switch (d['count']) {
      final num n => n.toInt(),
      _ => 1,
    },
    variants: [
      for (final v in (d['variants'] as List? ?? const []))
        if (v is Map<String, dynamic>)
          AgentResult(
            positive: v['positive']?.toString() ?? '',
            negative: v['negative']?.toString() ?? '',
            characters: _charactersOf(v),
          ),
    ],
  );
}

List<AgentCharacter> _charactersOf(Map<String, dynamic> d) => [
  for (final c in (d['characters'] as List? ?? const []))
    if (c is Map<String, dynamic>) AgentCharacter.fromJson(c),
];
