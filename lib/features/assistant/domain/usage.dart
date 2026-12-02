/// 模型用了多少 token:每次请求一份([TokenUsage]),一轮合起来一份([TurnUsage])。
///
/// 各家报法不一样,在 [TokenUsage.parse] 里收成同一种口径:
///   · [TokenUsage.input] 是整段输入,**含**从缓存读的和这次写进缓存的;
///   · [TokenUsage.output] 是整段输出,**含**思考。
library;

import 'dart:math' as math;

class TokenUsage {
  const TokenUsage({
    this.input = 0,
    this.cacheRead = 0,
    this.cacheWrite = 0,
    this.output = 0,
    this.reasoning = 0,
  });

  /// 整段输入。
  final int input;

  /// 输入里从缓存读的(按缓存价算,各家一到五折不等)。
  final int cacheRead;

  /// 输入里这次写进缓存的。只有要手动打缓存点的几家报(Claude、Qwen 显式缓存),
  /// 写入比全价略贵,下一跳 / 下一轮读回来才省。
  final int cacheWrite;

  /// 整段输出。
  final int output;

  /// 输出里花在思考上的。不报的接口是 0。
  final int reasoning;

  /// 没走缓存、按全价算的那截输入。
  int get fresh => math.max(0, input - cacheRead - cacheWrite);

  /// 输入里从缓存读的比例,0~1。
  double get hitRate => input <= 0 ? 0 : (cacheRead / input).clamp(0.0, 1.0);

  TokenUsage operator +(TokenUsage o) => TokenUsage(
    input: input + o.input,
    cacheRead: cacheRead + o.cacheRead,
    cacheWrite: cacheWrite + o.cacheWrite,
    output: output + o.output,
    reasoning: reasoning + o.reasoning,
  );

  /// 同一次请求里先后收到的几份并成一份:各项取大的。
  ///
  /// Claude 的输入在开头那帧、输出在收尾那帧;Gemini 每帧报到此刻为止的累计;
  /// OpenAI 兼容只在最后一帧报 —— 取大的三种都对。
  TokenUsage merge(TokenUsage o) => TokenUsage(
    input: math.max(input, o.input),
    cacheRead: math.max(cacheRead, o.cacheRead),
    cacheWrite: math.max(cacheWrite, o.cacheWrite),
    output: math.max(output, o.output),
    reasoning: math.max(reasoning, o.reasoning),
  );

  Map<String, dynamic> toJson() => {
    'input': input,
    if (cacheRead > 0) 'cache_read': cacheRead,
    if (cacheWrite > 0) 'cache_write': cacheWrite,
    'output': output,
    if (reasoning > 0) 'reasoning': reasoning,
  };

  factory TokenUsage.fromJson(Map<String, dynamic> j) => TokenUsage(
    input: _int(j['input']),
    cacheRead: _int(j['cache_read']),
    cacheWrite: _int(j['cache_write']),
    output: _int(j['output']),
    reasoning: _int(j['reasoning']),
  );

  /// 响应里的用量对象 → 统一口径。认不出、全是 0 返回 null。
  ///
  ///   · OpenAI 兼容:`prompt_tokens`(含缓存)+ `prompt_tokens_details.cached_tokens`,
  ///     DeepSeek 另报 `prompt_cache_hit_tokens`,Kimi 是顶层的 `cached_tokens`,
  ///     Qwen 显式缓存的写入在 `prompt_tokens_details.cache_creation_input_tokens`;
  ///   · Responses:`input_tokens`(含缓存)+ `input_tokens_details.cached_tokens`;
  ///   · Claude:`input_tokens` **不含**缓存,读写另报 `cache_read_input_tokens` /
  ///     `cache_creation_input_tokens`,三项加起来才是整段输入;
  ///   · Gemini:`usageMetadata` 的 `promptTokenCount`(含缓存)+ `cachedContentTokenCount`,
  ///     思考 `thoughtsTokenCount` 不算在 `candidatesTokenCount` 里。
  ///
  /// 中转把 Claude 转成 OpenAI 格式时,有的照 Claude 的口径报 `prompt_tokens`(不含缓存):
  /// 带着 Claude 原生的读写字段、却没有 OpenAI 的 `cached_tokens` 的,或者读到的缓存比
  /// 整段输入还多的,都当是这种,加回去。
  static TokenUsage? parse(Object? raw) {
    if (raw is! Map) return null;
    final TokenUsage u;
    if (raw.containsKey('promptTokenCount') ||
        raw.containsKey('candidatesTokenCount')) {
      final thoughts = _int(raw['thoughtsTokenCount']);
      u = TokenUsage(
        input: _int(raw['promptTokenCount']),
        cacheRead: _int(raw['cachedContentTokenCount']),
        output: _int(raw['candidatesTokenCount']) + thoughts,
        reasoning: thoughts,
      );
    } else {
      final inD = _map(
        raw['prompt_tokens_details'] ?? raw['input_tokens_details'],
      );
      final outD = _map(
        raw['completion_tokens_details'] ?? raw['output_tokens_details'],
      );
      final claudeRead = raw['cache_read_input_tokens'];
      final claudeWrite = raw['cache_creation_input_tokens'];
      final read = _int(
        inD['cached_tokens'] ??
            raw['prompt_cache_hit_tokens'] ??
            raw['cached_tokens'] ??
            claudeRead,
      );
      final write = _int(
        inD['cache_creation_input_tokens'] ??
            inD['cache_write_tokens'] ??
            inD['cache_creation_tokens'] ??
            claudeWrite ??
            raw['cache_write_tokens'],
      );
      var input = _int(raw['prompt_tokens'] ?? raw['input_tokens']);
      // Claude 原生的读写字段:原生接口一定不含缓存;中转转成 OpenAI 格式时,只带这两项、
      // 没带 OpenAI 的 `prompt_tokens_details.cached_tokens` 的,多半是把 Claude 的数原样
      // 搬过来(`prompt_tokens` = Claude 的 `input_tokens`,不含缓存)。两种都带的
      // (LiteLLM 这类)按 OpenAI 的口径,`prompt_tokens` 已经含了。
      final claude =
          (claudeRead != null || claudeWrite != null) &&
          (!raw.containsKey('prompt_tokens') || inD['cached_tokens'] == null);
      if (claude || read + write > input) input += read + write;
      u = TokenUsage(
        input: input,
        cacheRead: read,
        cacheWrite: write,
        output: _int(raw['completion_tokens'] ?? raw['output_tokens']),
        reasoning: _int(outD['reasoning_tokens']),
      );
    }
    return u.input == 0 && u.output == 0 ? null : u;
  }

  /// 一帧(或非流式的整包)里的用量:顶层 `usage` / `usageMetadata`,Claude 开头那帧的
  /// `message.usage`,Responses 收尾那帧的 `response.usage`。
  static TokenUsage? of(Object? frame) {
    if (frame is! Map) return null;
    return parse(frame['usage']) ??
        parse(frame['usageMetadata']) ??
        parse(_map(frame['message'])['usage']) ??
        parse(_map(frame['response'])['usage']);
  }
}

/// 一轮的用量:每次请求模型一份,外加用的哪个模型、一共等了多久。
///
/// 一轮里可能请求好几次:查资料回来接着写、出图块写坏了回灌重写、像拒绝原地重掷、
/// 出错重发 —— 每次都是整段上下文再发一遍,所以缓存省的主要就在这几跳之间。
class TurnUsage {
  const TurnUsage({this.requests = const [], this.model = '', this.ms = 0});

  /// 按先后;null = 那次接口没报用量。
  final List<TokenUsage?> requests;

  /// 回这一轮的模型,界面上显示的那个名字。
  final String model;

  /// 从发出到收尾一共多久(毫秒)。
  final int ms;

  /// 报了用量的那几次加起来。
  TokenUsage get total =>
      requests.nonNulls.fold(const TokenUsage(), (a, b) => a + b);

  /// 有没有哪一次报了用量。
  bool get reported => requests.any((r) => r != null);

  TurnUsage copyWith({String? model, int? ms}) => TurnUsage(
    requests: requests,
    model: model ?? this.model,
    ms: ms ?? this.ms,
  );

  Map<String, dynamic> toJson() => {
    'requests': [for (final r in requests) r?.toJson()],
    if (model.isNotEmpty) 'model': model,
    if (ms > 0) 'ms': ms,
  };

  /// 读坏了当没有 —— 只是一行注解,不该拖累整条消息。
  static TurnUsage? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final list = raw['requests'];
    return TurnUsage(
      requests: [
        if (list is List)
          for (final r in list)
            r is Map ? TokenUsage.fromJson(r.cast<String, dynamic>()) : null,
      ],
      model: raw['model']?.toString() ?? '',
      ms: _int(raw['ms']),
    );
  }
}

int _int(Object? v) => switch (v) {
  final num n => n.toInt(),
  final String s => int.tryParse(s) ?? 0,
  _ => 0,
};

Map _map(Object? v) => v is Map ? v : const {};

/// 一个模型名下的用量(见 [UsageSummary.models])。
class ModelUsage {
  const ModelUsage({
    required this.model,
    this.usage = const TokenUsage(),
    this.requests = 0,
    this.unreported = 0,
  });

  /// 空串 = 没记下名字的那几轮。
  final String model;

  /// 报了用量的那几次加起来。
  final TokenUsage usage;

  /// 报了用量的请求次数。
  final int requests;

  /// 请求了、接口没报用量的次数。
  final int unreported;
}

/// 一段或几段对话的用量汇总:「用量」页上一个范围(这个会话 / 全部会话)的全部数字。
class UsageSummary {
  const UsageSummary({
    this.total = const TokenUsage(),
    this.turns = 0,
    this.requests = 0,
    this.unreported = 0,
    this.models = const [],
  });

  /// 报了用量的请求加起来。
  final TokenUsage total;

  /// 记了用量的轮数(接口没报的也算一轮)。
  final int turns;

  /// 报了用量的请求次数。
  final int requests;

  /// 请求了、接口没报用量的次数。
  final int unreported;

  /// 按模型分,输入多的在前;一样多按名字。
  final List<ModelUsage> models;

  bool get isEmpty => turns == 0;

  /// 每轮一份(见 `AssistantMsg.usage`),没记用量的轮不用传进来。
  factory UsageSummary.of(Iterable<TurnUsage> turns) {
    var total = const TokenUsage();
    var n = 0, requests = 0, unreported = 0;
    final by = <String, ModelUsage>{};
    for (final t in turns) {
      n++;
      final m = by[t.model] ?? ModelUsage(model: t.model);
      var u = m.usage;
      var req = m.requests, miss = m.unreported;
      for (final r in t.requests) {
        if (r == null) {
          miss++;
          unreported++;
        } else {
          u += r;
          total += r;
          req++;
          requests++;
        }
      }
      by[t.model] = ModelUsage(
        model: t.model,
        usage: u,
        requests: req,
        unreported: miss,
      );
    }
    final models = by.values.toList()
      ..sort((a, b) {
        final c = b.usage.input.compareTo(a.usage.input);
        return c != 0 ? c : a.model.compareTo(b.model);
      });
    return UsageSummary(
      total: total,
      turns: n,
      requests: requests,
      unreported: unreported,
      models: models,
    );
  }
}
