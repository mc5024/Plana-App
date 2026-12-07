/// AI 助手的控制器:排队发问、调 [AgentRuntime] 跑一轮、把结果记进对话、会话归档。
///
/// 写回规则只有一条 —— **这一轮给了绘图产出([AgentResult.hasDraw]),才出结果卡**;
/// 写创作页要用户点「导入」(设置里可改成自动),读创作页恒为一次性的「引用创作页」。
/// 两个方向不对称:自动写进去的词下一轮又被自动读回来当基底,用户改的和 AI 改的就分不清了。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../../../core/app_info.dart' show kAppVersion;
import '../../../core/auth/bot_session_store.dart';
import '../../../core/live_progress/live_progress.dart';
import '../../../core/net/backend_config.dart';
import '../../../core/net/anlas_provider.dart';
import '../../../core/platform/background_task.dart';
import '../../../core/platform/continued_work.dart';
import '../../../core/net/gen_abort.dart';
import '../../../core/store/app_stores.dart';
import '../../../core/store/gen_settings.dart' show genSettingsProvider;
import '../../../core/util/image_ops.dart' show decodeImageSize, ensurePng;
import '../../../l10n/l10n.dart';
import '../../gallery/albums/album_state.dart' show gallerySaveTargetProvider;
import '../../gallery/gallery_state.dart' show galleryProvider;
import '../../generate/canvas_state.dart';
import '../../generate/cost.dart' show estimateCost;
import '../../generate/generate_state.dart';
import '../../generate/generation_controller.dart' show generationProvider;
import '../../generate/models.dart' show GenerateState, imageSizeOf;
import '../../inspiration/public_tags.dart'
    show mergeMineTags, myPublicTagsProvider, publicTagsProvider;
import '../../inspiration/tag_library.dart';
import '../../inspiration/tag_models.dart';
import '../agent_model.dart';
import '../agent_trace.dart';
import '../assistant_mode.dart';
import '../assistant_settings.dart';
import '../custom_endpoint.dart' show CustomEndpoint, customEndpointsProvider;
import '../domain/agent_event.dart';
import '../domain/agent_result.dart';
import '../domain/agent_scope.dart';
import '../domain/conversation.dart';
import '../domain/image_gen.dart';
import '../domain/image_model.dart';
import '../domain/turn_request.dart';
import '../domain/usage.dart';
import '../../editor/data/tag_completion.dart' show tagCompletionProvider;
import '../image_gen/image_gen_client.dart';
import '../image_gen/image_models.dart';
import '../llm/llm_image.dart' show prepareLlmImage;
import '../presets/preset_rule.dart';
import '../presets/rules_library.dart';
import '../runtime/agent_runtime.dart';
import '../tools/offline_tags.dart';
import '../tools/online_tags.dart';
import '../tools/tool_context.dart' show OnlineTags, TagLookup;
import '../tools/tool_registry.dart';
import '../tools/tool_settings.dart';
import '../tools/web_search.dart';
import 'draft_images.dart' show kMaxAttach;
import 'proposal_service.dart';
import 'session_repository.dart';
import 'trace_recorder.dart';

/// 正在跑时发的那几句:排着,上一轮跑完依次发出去。不落盘。
///
/// 发出去时那条用户消息沿用这里的 [id],对话里的气泡原地转正。
class QueuedAsk {
  const QueuedAsk({
    required this.id,
    required this.text,
    required this.at,
    this.images = const [],
    this.withCanvas = false,
  });

  final String id;
  final String text;

  /// 排进来的时刻(UNIX 毫秒)。
  final int at;
  final List<Uint8List> images;

  /// 这一句要不要引用创作页。读的是发出去那一刻的画布。
  final bool withCanvas;
}

class AssistantState {
  const AssistantState({
    this.msgs = const [],
    this.sessions = const [],
    this.running = false,
    this.queue = const [],
    this.changedUnseen = false,
    this.jobs = const {},
    this.imageRuns = const {},
    this.imageErrors = const {},
    this.mode = AssistantMode.normal,
    this.batches = const {},
  });

  /// 正在连续出图的消息:消息 id → 进度。不落盘。
  final Map<String, BatchProgress> batches;

  /// 当前这段对话。
  final List<AssistantMsg> msgs;

  /// 输入框上方选着的模式。跟着对话走:开新对话回到「无」,打开历史回到它最后用的
  /// 那个(见 [conversationMode])。不单独落盘,重启后从最后一条用户消息读回来。
  final AssistantMode mode;

  /// 已归档的历史(新的在前)。
  final List<ArchivedSession> sessions;

  final bool running;

  /// 排着等发的几句(先进先出)。停下或出错后不自动接着发,等用户再按一次发送。
  /// 队首那句在用户消息真追进 [msgs] 的同一刻才出队。
  final List<QueuedAsk> queue;

  /// 正在为某条消息出的图:消息 id → 出图任务 id。只在「图片显示在对话里」开着时才记。
  /// 不落盘:任务 id 是本次运行内的序号。
  final Map<String, String> jobs;

  /// 正在用图像模型重新生成的消息 id。不落盘。
  final Set<String> imageRuns;

  /// 图像模型重新生成没出成的原因:消息 id → 错误原文。不落盘,再出一次就清掉。
  final Map<String, String> imageErrors;

  /// 有写回、但用户还没切去创作页看过 —— 底部导航「创作」上那颗角标。
  final bool changedUnseen;

  bool get isEmpty => msgs.isEmpty;

  AssistantState copyWith({
    List<AssistantMsg>? msgs,
    List<ArchivedSession>? sessions,
    bool? running,
    List<QueuedAsk>? queue,
    bool? changedUnseen,
    Map<String, String>? jobs,
    Set<String>? imageRuns,
    Map<String, String>? imageErrors,
    AssistantMode? mode,
    Map<String, BatchProgress>? batches,
  }) => AssistantState(
    msgs: msgs ?? this.msgs,
    sessions: sessions ?? this.sessions,
    running: running ?? this.running,
    queue: queue ?? this.queue,
    changedUnseen: changedUnseen ?? this.changedUnseen,
    jobs: jobs ?? this.jobs,
    imageRuns: imageRuns ?? this.imageRuns,
    imageErrors: imageErrors ?? this.imageErrors,
    mode: mode ?? this.mode,
    batches: batches ?? this.batches,
  );
}

/// 一批连续出图走到哪了。
class BatchProgress {
  const BatchProgress({
    required this.total,
    this.done = 0,
    this.attached = 0,
    this.inline = false,
    this.stopping = false,
    this.failed = false,
  });

  final int total;
  final int done;

  /// 这一批已经挂上对话的张数:消息 [AssistantMsg.imageIds] 末尾这几张是这一批的。
  final int attached;

  /// 出的图显示在对话里(助手设置「图片显示在对话里」):对话里平铺这一批的格子。
  final bool inline;

  /// 用户按了停:手上那张出完就收。
  final bool stopping;
  final bool failed;

  BatchProgress copyWith({
    int? done,
    int? attached,
    bool? stopping,
    bool? failed,
  }) => BatchProgress(
    total: total,
    done: done ?? this.done,
    attached: attached ?? this.attached,
    inline: inline,
    stopping: stopping ?? this.stopping,
    failed: failed ?? this.failed,
  );
}

/// 正在运行的单轮高频流式状态,与主消息列表解耦,仅由等待气泡订阅。
class AssistantLiveState {
  const AssistantLiveState({
    this.liveTools = const [],
    this.stage = '',
    this.liveText = '',
    this.liveReasoning = '',
    this.turnSeq = 0,
  });

  final List<ToolTrace> liveTools;
  final String stage;
  final String liveText;
  final String liveReasoning;
  final int turnSeq;

  AssistantLiveState copyWith({
    List<ToolTrace>? liveTools,
    String? stage,
    String? liveText,
    String? liveReasoning,
    int? turnSeq,
  }) => AssistantLiveState(
    liveTools: liveTools ?? this.liveTools,
    stage: stage ?? this.stage,
    liveText: liveText ?? this.liveText,
    liveReasoning: liveReasoning ?? this.liveReasoning,
    turnSeq: turnSeq ?? this.turnSeq,
  );
}

class AssistantLiveNotifier extends Notifier<AssistantLiveState> {
  @override
  AssistantLiveState build() => const AssistantLiveState();

  void set(AssistantLiveState next) => state = next;

  void reset() => state = AssistantLiveState(turnSeq: state.turnSeq);
}

final assistantLiveProvider =
    NotifierProvider<AssistantLiveNotifier, AssistantLiveState>(
      AssistantLiveNotifier.new,
    );

/// 创建单轮对话运行时的工厂；默认走 [agentRuntimeFor]。
typedef AgentRuntimeFactory = AgentRuntime Function({
  required CustomEndpoint? endpoint,
  required String backendBase,
  required String sessionId,
  required String backendModel,
  required String imageModel,
  TagLookup? offline,
  OnlineTags? online,
  WebAccess? web,
});

final agentRuntimeFactoryProvider = Provider<AgentRuntimeFactory>(
  (_) => agentRuntimeFor,
);

/// 图像模型请求使用的 HTTP 客户端工厂。
final assistantHttpClientFactoryProvider = Provider<http.Client Function()>(
  (_) => http.Client.new,
);

final assistantProvider = NotifierProvider<AssistantController, AssistantState>(
  AssistantController.new,
);

/// 历史里保留 `nai_draw` 围栏的 AI 轮数(见 [historyFenceIds])。
const _keepFences = 2;

/// 排队消息条数与附图总量上限。
const kMaxQueuedAsks = 10;
const kMaxQueuedImages = 16;
const kMaxQueuedImageBytes = 48 * 1024 * 1024;

/// 规范化对话历史：仅产出成对的 user / assistant，跳过空图轮与孤立回复，
/// 纯附图提问补非空占位 `[图片]`。
List<Map<String, String>> buildConversationHistory(
  List<AssistantMsg> msgs, {
  int historyTurns = 0,
  int keepFences = _keepFences,
}) => replayHistory(msgs, turns: historyTurns, keepFences: keepFences).entries;

/// 发一轮时等公共库列表(我发布的画风 / OC)最多多久,过了这轮只用本机条目。
const _publicLibraryWait = Duration(seconds: 5);

/// 等后端图像模型列表最多多久,过了只看自定义接口。
const _imageChannelsWait = Duration(seconds: 5);

/// 发问那一刻的编辑范围:不让改的([ToolSettings.locked])、其中不给看的,和当时画布
/// 的完整一份(锁着的提示词在提议上照它显示,只留在本机)。
typedef _Scope = ({
  Set<AgentField> locked,
  Set<AgentField> hidden,
  CanvasSnapshot keep,
});

class AssistantController extends Notifier<AssistantState> {
  StreamSubscription<AgentEvent>? _sub;
  GenAbort? _runAbort;

  /// 正在跑的那一轮图像模型请求;停的时候关掉它。
  http.Client? _imageClient;

  /// 各消息正在重生成图像时托管的客户端，切会话/停止/销毁时一并关闭。
  final Map<String, http.Client> _regenClients = {};

  /// 正在触发 NAI 生成的消息 id 集合，防止重复连点。
  final Set<String> _genFromBusy = {};

  /// 发号作废:取消 / 又发了一次时,回来的旧事件对不上号,整轮丢弃。
  int _seq = 0;

  /// 图像重生成代际号：停止 / 切会话 / 销毁时递增。
  int _regenEpoch = 0;

  /// 会话代际号：归档 / 切换会话 / 销毁时递增。
  int _sessionEpoch = 0;

  /// 归档单调 id 水位线，避免同毫秒撞车。
  int _lastArchiveId = 0;

  /// [send] 已经进门、还没把 running 立起来(前面在等授权、存图)。
  bool _starting = false;

  bool get _busy => state.running || _starting;

  bool get _appForeground =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  int _idSeq = 0;

  SessionRepository get _repo => ref.read(appStoresProvider).assistant;

  late TraceRecorder _traces;
  late ProposalService _proposals;

  void _closeRegenClients() {
    _regenEpoch++;
    if (_regenClients.isEmpty) return;
    final clients = _regenClients.values.toList();
    _regenClients.clear();
    for (final c in clients) {
      try {
        c.close();
      } catch (_) {}
    }
  }

  void _abortActiveRuns({String? traceReason}) {
    if (traceReason != null) _traces.finish(traceReason);
    _seq++;
    _runAbort?.abort();
    _runAbort = null;
    final sub = _sub;
    _sub = null;
    if (sub != null) unawaited(sub.cancel().catchError((_) {}));
    _imageClient?.close();
    _imageClient = null;
    _closeRegenClients();
    LiveProgress.instance.cancelAssistant();
  }

  int _nextArchiveId() {
    var maxId = _lastArchiveId;
    for (final s in state.sessions) {
      if (s.id > maxId) maxId = s.id;
    }
    final next = math.max(_now, maxId + 1);
    _lastArchiveId = next;
    return next;
  }

  @override
  AssistantState build() {
    ref.onDispose(() {
      _sessionEpoch++;
      _abortActiveRuns();
    });
    final repo = _repo;
    _traces = TraceRecorder(repo);
    _proposals = ProposalService(ref);
    return AssistantState(
      msgs: repo.initialCurrent,
      sessions: repo.initialSessions,
      mode: conversationMode(repo.initialCurrent),
    );
  }

  /// 换模式。只影响之后发的消息。
  void setMode(AssistantMode mode) {
    if (state.mode == mode) return;
    _set(state.copyWith(mode: mode), persist: false);
  }

  String _newId() => '${DateTime.now().microsecondsSinceEpoch}-${_idSeq++}';

  AssistantMsg? _msg(String id) =>
      state.msgs.where((m) => m.id == id).firstOrNull;

  int get _now => DateTime.now().millisecondsSinceEpoch;

  /// 先改状态(立即生效),再尽力落盘。[persist] = false 用于纯运行态的改动。
  void _set(AssistantState next, {bool persist = true}) {
    state = next;
    if (persist) _repo.schedule(next.msgs, next.sessions);
  }

  // ---- 排队 ----

  /// 当前是否还能再排一条提问（检查条数与附图总量上限）。
  bool canEnqueue({List<Uint8List> images = const []}) {
    if (state.queue.length >= kMaxQueuedAsks) return false;
    final imgs = images.length > kMaxAttach
        ? images.sublist(0, kMaxAttach)
        : images;
    if ((_busy || state.queue.isNotEmpty) && imgs.isNotEmpty) {
      var count = imgs.length;
      var bytes = 0;
      for (final b in imgs) {
        bytes += b.length;
      }
      for (final q in state.queue) {
        count += q.images.length;
        for (final b in q.images) {
          bytes += b.length;
        }
      }
      if (count > kMaxQueuedImages || bytes > kMaxQueuedImageBytes) {
        return false;
      }
    }
    return true;
  }

  /// 发一句。正在跑或前面还排着别的,就排到队尾,按顺序一句句发。
  Future<void> submit(
    String text, {
    List<Uint8List> images = const [],
    bool withCanvas = false,
  }) {
    if (text.trim().isEmpty && images.isEmpty) return Future.value();
    final imgs = images.length > kMaxAttach
        ? images.sublist(0, kMaxAttach)
        : images;
    if (!canEnqueue(images: imgs)) return Future.value();
    _set(
      state.copyWith(
        queue: [
          ...state.queue,
          QueuedAsk(
            id: _newId(),
            text: text,
            at: _now,
            images: imgs,
            withCanvas: withCanvas,
          ),
        ],
      ),
      persist: false,
    );
    return _drain();
  }

  /// 停下 / 出错之后接着发排着的。
  Future<void> resumeQueue() => _drain();

  void unqueue(String id) => _set(
    state.copyWith(
      queue: [
        for (final q in state.queue)
          if (q.id != id) q,
      ],
    ),
    persist: false,
  );

  Future<void> _drain() {
    if (_busy || state.queue.isEmpty) return Future.value();
    final next = state.queue.first;
    return send(
      next.text,
      images: next.images,
      withCanvas: next.withCanvas,
      queuedId: next.id,
    );
  }

  // ---- 发一轮 ----

  /// 已完成回合的对话历史,按「上下文轮数」截好(见 [replayHistory])。
  ReplayHistory _history() => replayHistory(
    state.msgs,
    turns: assistantSettingsOf(ref).historyTurns,
    keepFences: _keepFences,
  );

  /// 用户自己那份画师串 / OC,和灵感页「我的」同一份:本机条目 + 公共库里我发布、
  /// 本机没副本的(见 [mergeMineTags])。
  ///
  /// 公共库列表拉取失败或超时时回落读取已持久化的 [myPublicTagsProvider]。
  Future<({List<Map<String, dynamic>> artists, List<Map<String, dynamic>> ocs})>
  _webLibrary() async {
    TagLibraryState? lib;
    try {
      lib = await ref.read(tagLibraryProvider.future);
    } catch (_) {
      lib = null;
    }
    String? myId;
    try {
      myId = (await ref.read(botSessionProvider.future))?.botUserId;
    } catch (_) {}
    if (lib == null && myId == null) {
      return (
        artists: const <Map<String, dynamic>>[],
        ocs: const <Map<String, dynamic>>[],
      );
    }
    Future<List<TagEntry>> mine(TagCategory c) async {
      List<TagEntry>? pub;
      if (myId != null) {
        try {
          pub = await ref
              .read(publicTagsProvider(c).future)
              .timeout(_publicLibraryWait);
        } catch (_) {}
        if (pub == null) {
          try {
            final cached = await ref
                .read(myPublicTagsProvider.future)
                .timeout(_publicLibraryWait);
            pub = cached[c];
          } catch (_) {
            pub = ref.read(myPublicTagsProvider).value?[c];
          }
        }
      }
      return mergeMineTags(lib?.of(c) ?? const <TagEntry>[], myId, pub);
    }

    final (artists, ocs) = await (
      mine(TagCategory.artist),
      mine(TagCategory.character),
    ).wait;
    return (
      artists: [
        for (final e in artists)
          if (e.positive.trim().isNotEmpty)
            {'id': e.name, 'name': e.name, 'prompt': e.positive},
      ],
      ocs: [
        for (final e in ocs)
          if (e.positive.trim().isNotEmpty)
            {
              // 没发布过的本地 OC 没有 en_name,拿本地 id 顶上(只当键用)
              'en_name': e.publicId ?? e.id,
              'zh_name': e.name,
              'zh_aliases': e.aliases,
              'tag_group': e.positive,
            },
      ],
    );
  }

  /// 发一轮。[images] 是用户带的图(原始字节),发给模型并存进 blob。
  ///
  /// [withCanvas] = 把创作页**当前**的正向 / 负向 / 角色一并发过去,让 AI 在它上面改。
  /// 模式用输入框上方现在选着的,「纯文本格式」看助手设置里现在的开关。
  ///
  /// [queuedId] = 发的是队里那一句:用户消息用它当 id,并在同一刻出队;发之前被拦下时也
  /// 同步移出队列,避免卡死后续发送。
  Future<void> send(
    String text, {
    List<Uint8List> images = const [],
    bool withCanvas = false,
    String? queuedId,
  }) async {
    if (_busy) return;
    final trimmed = text.trim();
    if (trimmed.isEmpty && images.isEmpty) return;
    _starting = true;
    try {
      // iOS 等回复时切走:要一段后台时间把这一轮收完(见 BackgroundTask)
      await BackgroundTask.run(
        'assistant',
        () => _send(
          trimmed,
          images: images,
          withCanvas: withCanvas,
          queuedId: queuedId,
        ),
      );
    } finally {
      _starting = false;
    }
  }

  Future<void> _send(
    String trimmed, {
    List<Uint8List> images = const [],
    required bool withCanvas,
    String? queuedId,
  }) async {
    final sessionEpoch = _sessionEpoch;
    // 选着可用图像模型时直接走图像模型，失效时平滑回落到对话模型
    final imageChoice = ref.read(assistantImageModelProvider);
    if (imageChoice != null) {
      return _sendImage(
        trimmed,
        images: images,
        queuedId: queuedId,
        modelKey: imageChoice.key,
      );
    }
    // 界面已经挡了,这儿再挡一道:自动生成、重试这些不经过界面
    final model = ref.read(generateProvider).params.model;
    if (!assistantSupportsModel(model)) {
      _pushError(l10nNow.assistantNoModal, dropQueuedId: queuedId);
      return;
    }

    final base = ref.read(backendBaseProvider).value ?? '';
    var sid = '';
    try {
      sid = (await ref.read(botSessionProvider.future))?.sessionId ?? '';
    } catch (_) {}
    if (!ref.mounted || sessionEpoch != _sessionEpoch) return;
    final endpoint = ref.read(assistantEndpointProvider);
    // 没有 Bot 授权时后端那条只能用免费模型:列表得先到货才知道是哪条
    if (sid.isEmpty && endpoint == null) {
      try {
        await ref.read(agentModelsProvider.future);
      } catch (_) {}
      if (!ref.mounted || sessionEpoch != _sessionEpoch) return;
      if (ref.read(assistantModelKeyProvider).isEmpty) {
        _pushError(l10nNow.builtinModelUnavailable, dropQueuedId: queuedId);
        return;
      }
    }

    // 历史必须在把这条 user 消息追进去之前取
    final (entries: history, :stable) = _history();

    ToolSettings toolSettings;
    try {
      toolSettings = await ref.read(toolSettingsProvider.future);
    } catch (_) {
      toolSettings = const ToolSettings();
    }
    if (!ref.mounted || sessionEpoch != _sessionEpoch) return;
    // 画布是空的就当没勾 —— 记在消息上的也是这个结果。提示词有一样设成「只看」时
    // 画布自动带上:AI 得看见它不能改的是什么,才能原样留着。设成「隐藏」的从画布里
    // 整个拿掉,也不再拉着画布一起发;只剩隐藏的内容时等于没画布。
    final g = ref.read(generateProvider);
    if (!assistantSupportsModel(g.params.model)) {
      _pushError(l10nNow.assistantNoModal, dropQueuedId: queuedId);
      return;
    }
    final locked = toolSettings.locked;
    final hidden = toolSettings.hiddenFields;
    final viewOnly = kPromptFields.any(
      (f) => locked.contains(f) && !hidden.contains(f),
    );
    final canvas =
        (withCanvas || viewOnly) && canvasHasContent(g, hidden: hidden);
    // 锁着的提示词照创作页:结果卡上就显示发问时这份(隐藏的那几样也在这里,只留在本机)
    final scope = (locked: locked, hidden: hidden, keep: canvasSnapshotOf(g));
    // 回复回来时人可能已经切去别的画布,自动导入 / 出图只对发问时这张生效
    final sourceCanvasId = ref.read(canvasWorkspaceProvider).activeId;
    final picked = state.mode;
    final settings = assistantSettingsOf(ref);
    final noDraw = settings.noDraw;

    final hashes = [for (final i in images) ?await _repo.putImage(i)];
    if (!ref.mounted || sessionEpoch != _sessionEpoch) return;

    final seq = ++_seq;
    ref
        .read(assistantLiveProvider.notifier)
        .set(AssistantLiveState(stage: l10nNow.thinking, turnSeq: seq));
    _set(
      state.copyWith(
        msgs: [
          ...state.msgs,
          AssistantMsg(
            id: queuedId ?? _newId(),
            role: MsgRole.user,
            text: trimmed,
            at: _now,
            imageHashes: hashes,
            withCanvas: canvas,
            mode: picked,
          ),
        ],
        queue: [
          for (final q in state.queue)
            if (q.id != queuedId) q,
        ],
        running: true,
      ),
    );
    // 跟出图共用那条前台服务:退到后台等回复时进程不被冻结 / 回收
    if (ref.read(genSettingsProvider).value?.genNotify ?? true) {
      LiveProgress.instance.beginAssistant();
    }
    final imageModel = agentImageModel(g.params.model);
    // 选的那家没配好也给:搜索会退到免密钥的那几家,读网页本来就不用配
    WebSearchConfig cfg;
    try {
      cfg = await ref.read(webSearchConfigProvider.future);
    } catch (_) {
      cfg = const WebSearchConfig();
    }
    final WebAccess web = HttpWebAccess(cfg);
    final runtime = ref.read(agentRuntimeFactoryProvider)(
      endpoint: endpoint,
      backendBase: base,
      sessionId: sid,
      backendModel: ref.read(assistantModelKeyProvider),
      imageModel: imageModel,
      offline: ref.read(offlineTagsProvider),
      online: base.isEmpty
          ? null
          : CompletionOnlineTags(
              ref.read(tagCompletionProvider),
              sessionId: sid,
            ),
      web: web,
    );
    // 记录跟着这条提问一起开:下面还要等灵感库、规则,这期间按了停止也得收尾
    final trace = _traces.begin(route: runtime.route, userText: trimmed);
    // 回复底下那行用量注明是哪个模型回的:中途换了模型,前面的照旧
    final modelName =
        ref.read(assistantModelProvider)?.name ?? endpoint?.model ?? '';

    final lib = await _webLibrary();
    if (!ref.mounted || seq != _seq) return;

    final family = rulesFamilyOf(imageModel);
    List<PresetRule>? custom;
    try {
      custom = (await ref.read(rulesLibraryProvider.future))
          .customRulesFor(family);
    } catch (_) {
      custom = null;
    }
    if (!ref.mounted || seq != _seq) return;
    // 模式靠预设里那一段:在用的预设没写就什么都不加,消息上照旧记着用户选的那个
    var effective = picked;
    if (modeNeedsPresetSection(picked)) {
      Set<AssistantMode> supported;
      try {
        supported = await ref.read(assistantModesProvider(family).future);
      } catch (_) {
        supported = const {AssistantMode.normal};
      }
      if (!ref.mounted || seq != _seq) return;
      if (!supported.contains(picked)) effective = AssistantMode.normal;
    }
    final modeKeys = assistantModeKeys(effective);
    trace.settings.addAll({
      ..._modelSnapshot(endpoint),
      'image_model': imageModel,
      'rules': '${family.name} · ${custom == null ? '默认' : '自定义'}',
      if (settings.prefixPrompt.trim().isNotEmpty)
        'prefix_prompt_chars': settings.prefixPrompt.trim().length,
      'mode': effective.name,
      'mode_keys': modeKeys,
      'no_draw': noDraw,
      'tools': [for (final t in enabledTools(toolSettings)) t.name],
      'oc_placeholders': toolSettings.ocPlaceholders,
      if (locked.isNotEmpty) 'locked': [for (final f in locked) f.name],
      if (hidden.isNotEmpty) 'hidden': [for (final f in hidden) f.name],
      'history_turns': settings.historyTurns,
      'retries': settings.retries,
      'retry_strip_image': settings.retryStripImage,
      'rerolls': settings.rerolls,
      if (!settings.defaultRefusalKeywords)
        'refusal_keywords': settings.refusalKeywords,
      'history_entries': history.length,
      'with_canvas': canvas,
      if (images.isNotEmpty) 'image_bytes': [for (final i in images) i.length],
    });
    final request = AgentTurnRequest(
      userText: trimmed,
      images: images,
      history: history,
      historyStable: stable,
      canvas: canvas ? canvasSnapshotOf(g, hidden: hidden) : null,
      imageModel: imageModel,
      customRules: custom,
      modeKeys: modeKeys,
      tools: toolSettings,
      artists: lib.artists,
      ocs: lib.ocs,
      resources: latestResources(state.msgs),
      think: settings.thinkLevel,
      stream: settings.stream,
      retries: settings.retries,
      retryStripImage: settings.retryStripImage,
      rerolls: settings.rerolls,
      refusalKeywords: settings.refusalKeywords,
      prefixPrompt: settings.prefixPrompt,
      locked: locked,
      hidden: hidden,
      canvasWidth: g.params.width,
      canvasHeight: g.params.height,
    );
    // 上面几处 await 期间可能已经点了停止,或者又发了一条:这一轮作废。
    // runtime 只有 listen 才发请求,在这儿拦住就不花钱。
    if (!ref.mounted || seq != _seq) return;
    final prevSub = _sub;
    _sub = null;
    if (prevSub != null) await prevSub.cancel().catchError((_) {});
    if (!ref.mounted || seq != _seq) return;
    _runAbort?.abort();
    final abort = _runAbort = GenAbort();
    final tools = <ToolTrace>[];
    _sub = _traces
        .track(runtime.run(request, trace: trace, abort: abort))
        .listen(
          (ev) {
            if (!ref.mounted || seq != _seq) return;
            switch (ev) {
              case AgentToolCall(:final name, :final args):
                // 参数里的「查什么」当场留下 —— tool_result 只回计数
                tools.add(ToolTrace(name: name, subject: toolSubject(args)));
                final live = ref.read(assistantLiveProvider);
                ref
                    .read(assistantLiveProvider.notifier)
                    .set(
                      live.copyWith(
                        liveTools: List.of(tools),
                        stage: l10nNow.lookingUp,
                      ),
                    );
              case AgentToolResult(:final name, :final summary):
                // 同一跳的结果按调用顺序回来,配最早那个还没结果的
                final i = tools.indexWhere((t) => t.name == name && !t.done);
                if (i >= 0) {
                  tools[i] = tools[i].copyWith(summary: summary);
                } else {
                  tools.add(ToolTrace(name: name, summary: summary));
                }
                final live = ref.read(assistantLiveProvider);
                ref
                    .read(assistantLiveProvider.notifier)
                    .set(
                      live.copyWith(
                        liveTools: List.of(tools),
                        stage: l10nNow.thinking,
                      ),
                    );
              case AgentDelta(:final text, :final reasoning, :final reset):
                final live = ref.read(assistantLiveProvider);
                if (reset) {
                  tools.clear();
                  ref
                      .read(assistantLiveProvider.notifier)
                      .set(
                        live.copyWith(
                          liveTools: const [],
                          liveText: text,
                          liveReasoning: reasoning,
                          stage: l10nNow.thinking,
                        ),
                      );
                  break;
                }
                if (text == live.liveText && reasoning == live.liveReasoning) {
                  break;
                }
                // 整块替换,仅刷新等待气泡,不落盘
                ref
                    .read(assistantLiveProvider.notifier)
                    .set(
                      live.copyWith(liveText: text, liveReasoning: reasoning),
                    );
              case AgentDone(:final result):
                if (identical(_runAbort, abort)) _runAbort = null;
                _sub = null;
                _finish(
                  result,
                  tools,
                  canvas,
                  picked,
                  noDraw,
                  sourceCanvasId,
                  scope,
                  usage: TurnUsage(
                    requests: result.usage,
                    model: modelName,
                    ms: _now - trace.startedAt,
                  ),
                );
            }
          },
          onError: (Object e) {
            if (!ref.mounted || seq != _seq) return;
            if (identical(_runAbort, abort)) _runAbort = null;
            // 没授权被后端拒了:多半是那条免费模型刚被收回,重取列表
            if (sid.isEmpty &&
                endpoint == null &&
                e is AgentFailure &&
                (e.status == 401 || e.status == 403)) {
              ref.invalidate(agentModelsProvider);
            }
            _pushError('$e');
          },
          onDone: () {
            if (!ref.mounted || seq != _seq) return;
            if (identical(_runAbort, abort)) _runAbort = null;
            _sub = null;
            if (state.running) _pushError(l10nNow.turnInterrupted);
          },
          cancelOnError: true,
        );
  }

  /// 「用的哪个模型」,调试记录用。自定义接口只记名字、格式、模型和域名,不记密钥。
  Map<String, Object?> _modelSnapshot(CustomEndpoint? e) => e == null
      // 空串 = 后端的全局默认
      ? {'model': ref.read(assistantModelKeyProvider)}
      : {
          'endpoint': {
            'name': e.name,
            'format': e.format.name,
            'model': e.model,
            'host': e.chatUri.host,
          },
        };

  /// 当前对话记了几轮。
  int get traceCount => _traces.count;

  /// 助手设置里「导出对话记录」的全文,见 [renderTraceExport]。
  String exportTrace() => renderTraceExport(
    traces: _traces.traces,
    settings: {
      ..._modelSnapshot(ref.read(assistantEndpointProvider)),
      ...assistantSettingsOf(ref).toJson()..remove('introVersion'),
    },
    nextHistory: _history().entries,
    resources: latestResources(state.msgs),
    messages: [for (final m in state.msgs) m.toJson()],
    now: _now,
    appVersion: kAppVersion,
  );

  /// 记一条错误消息。[msg] 原样显示。
  void _pushError(String msg, {String? dropQueuedId}) {
    _traces.finish(msg);
    _runAbort?.abort();
    _runAbort = null;
    final sub = _sub;
    _sub = null;
    if (sub != null) unawaited(sub.cancel().catchError((_) {}));
    LiveProgress.instance.endAssistant(success: false, keep: !_appForeground);
    ref.read(assistantLiveProvider.notifier).reset();
    _set(
      state.copyWith(
        msgs: [
          ...state.msgs,
          AssistantMsg(id: _newId(), role: MsgRole.error, text: msg, at: _now),
        ],
        queue: dropQueuedId == null
            ? null
            : [
                for (final q in state.queue)
                  if (q.id != dropQueuedId) q,
              ],
        running: false,
      ),
    );
  }

  /// 一轮产出 → 提议:画师负面补进去,锁着的字段记下来,要花点数的标成等用户点头。
  ///
  /// 锁着的提示词导入 / 生成时照创作页,提议上也显示发问时画布那份([_Scope.keep]):
  /// 隐藏的一律用画布的(模型没见过,写了也是瞎写),只看的模型留空才补。
  DrawProposal _proposalOf(AgentResult r, _Scope scope) {
    final _Scope(:locked, :hidden, :keep) = scope;
    final artists = _libArtists();
    DrawProposal withNeg(DrawProposal p) =>
        p.copyWith(negative: withArtistNegatives(p, artists));
    bool fromCanvas(AgentField f, bool aiEmpty) =>
        hidden.contains(f) || (locked.contains(f) && aiEmpty);
    String text(AgentField f, String ai, String canvas) =>
        fromCanvas(f, ai.trim().isEmpty) ? canvas : ai;
    final keepChars = [
      for (final c in keep.characters) AgentCharacter.fromJson(c),
    ];
    List<AgentCharacter> chars(List<AgentCharacter> ai) =>
        fromCanvas(AgentField.characters, ai.isEmpty) ? keepChars : ai;
    final size = locked.contains(AgentField.size)
        ? null
        : parseDrawSize(r.size);
    final batch = !locked.contains(AgentField.batch);
    var p = withNeg(
      DrawProposal(
        positive: text(AgentField.positive, r.positive, keep.positive),
        negative: text(AgentField.negative, r.negative, keep.negative),
        characters: chars(r.characters),
        width: size?.$1 ?? 0,
        height: size?.$2 ?? 0,
        count: batch ? r.count.clamp(1, kMaxAgentBatch) : 1,
        variants: [
          if (batch)
            for (final v in r.variants.take(kMaxAgentBatch))
              withNeg(
                DrawProposal(
                  positive: text(
                    AgentField.positive,
                    v.positive,
                    keep.positive,
                  ),
                  negative: text(
                    AgentField.negative,
                    v.negative,
                    keep.negative,
                  ),
                  characters: chars(v.characters),
                ),
              ),
        ],
        locked: locked,
        hidden: hidden,
      ),
    );
    // 总张数夹在上限内:变体多了就少抽几次
    if (p.total > kMaxAgentBatch) {
      p = DrawProposal(
        positive: p.positive,
        negative: p.negative,
        characters: p.characters,
        width: p.width,
        height: p.height,
        count: max(1, kMaxAgentBatch ~/ p.frames.length),
        variants: p.variants,
        locked: p.locked,
        hidden: p.hidden,
      );
    }
    return _needsApproval(p) ? p.copyWith(approval: Approval.pending) : p;
  }

  /// 要不要先问用户:尺寸超出免费档,或者按允许后的尺寸连出要扣点。
  bool _needsApproval(DrawProposal p) =>
      (p.paidSize && !p.isLocked(AgentField.size)) ||
      (p.isBatch && planCost(p.copyWith(approval: Approval.approved)) > 0);

  /// 一份提议照现在的样子(尺寸按 [DrawProposal.effectiveSize])全部出完要多少点:
  /// 连出就是每个画面 × 张数,不连出就是一张。
  int planCost(DrawProposal p) {
    final isOpus = ref.read(anlasProvider).asData?.value?.isOpus ?? false;
    final v5Charged = ref.read(v5ChargedProvider);
    final each = p.isBatch ? p.count : 1;
    var sum = 0;
    for (final f in p.isBatch ? p.frames : [p]) {
      sum +=
          estimateCost(
            _proposals.sendState(f),
            isOpus: isOpus,
            v5Charged: v5Charged,
          ) *
          each;
    }
    return sum;
  }

  /// 补负面用的画师串条目:本机画风库 + 公共库里我发布的画风。
  List<TagEntry> _libArtists() {
    final local = <TagEntry>[
      for (final e
          in ref.read(tagLibraryProvider).value?.entries ?? const <TagEntry>[])
        if (e.category == TagCategory.artist) e,
    ];
    final myId = ref.read(botSessionProvider).value?.botUserId;
    final pub =
        ref.read(publicTagsProvider(TagCategory.artist)).value ??
        ref.read(myPublicTagsProvider).value?[TagCategory.artist];
    return mergeMineTags(local, myId, pub);
  }

  void _finish(
    AgentResult r,
    List<ToolTrace> tools,
    bool canvas,
    AssistantMode mode,
    bool noDraw,
    String sourceCanvasId,
    _Scope scope, {
    TurnUsage? usage,
  }) {
    LiveProgress.instance.endAssistant(success: true, keep: !_appForeground);
    // 产出先当成一份「提议」挂在这条消息上,用户在结果卡上点「导入」才落地。
    final draw = r.hasDraw ? _proposalOf(r, scope) : null;
    // 只问了一句、没写正文的:正文空着,问题在提问卡上
    final text = r.replyText.trim().isNotEmpty
        ? r.replyText.trim()
        : r.ask != null
        ? ''
        : (draw != null
              ? l10nNow.replyDoneFallback
              : l10nNow.replyEmptyFallback);
    final id = _newId();
    ref.read(assistantLiveProvider.notifier).reset();
    _set(
      state.copyWith(
        msgs: [
          ...state.msgs,
          AssistantMsg(
            id: id,
            role: MsgRole.ai,
            text: text,
            at: _now,
            // 不存的话气泡一换场,刚才看着它写的那段思考就没了
            reasoning: r.reasoning.trim(),
            tools: List.of(tools),
            draw: draw,
            resources: r.resources,
            withCanvas: canvas,
            mode: mode,
            noDraw: noDraw,
            ask: r.ask,
            usage: usage,
          ),
        ],
        running: false,
      ),
    );
    // 纯文本那种只给复制:不自动导入、不自动出图
    if (draw != null && !noDraw) _autoAfterDraw(id, sourceCanvasId);
    unawaited(_drain());
  }

  // ---- 图像模型 ----

  /// 选着图像模型时发一轮:原话交给图像模型出图,不走对话模型,附的图当参考图
  /// (要改对话里的图就点图上的「引用」附上)。分辨率 / 比例 / 张数按输入框上方那排,
  /// 这个模型出不了的档按自动。
  Future<void> _sendImage(
    String text, {
    List<Uint8List> images = const [],
    String? queuedId,
    required String modelKey,
  }) async {
    final sessionEpoch = _sessionEpoch;
    final hashes = [for (final i in images) ?await _repo.putImage(i)];
    if (!ref.mounted || sessionEpoch != _sessionEpoch) return;
    final settings = assistantSettingsOf(ref);
    final seq = ++_seq;
    ref
        .read(assistantLiveProvider.notifier)
        .set(AssistantLiveState(stage: l10nNow.drawingImage, turnSeq: seq));
    _set(
      state.copyWith(
        msgs: [
          ...state.msgs,
          AssistantMsg(
            id: queuedId ?? _newId(),
            role: MsgRole.user,
            text: text,
            at: _now,
            imageHashes: hashes,
            mode: state.mode,
          ),
        ],
        queue: [
          for (final q in state.queue)
            if (q.id != queuedId) q,
        ],
        running: true,
      ),
    );
    if (ref.read(genSettingsProvider).value?.genNotify ?? true) {
      LiveProgress.instance.beginAssistant();
    }
    final client = _imageClient = ref.read(
      assistantHttpClientFactoryProvider,
    )();
    try {
      if (text.isEmpty) throw AgentFailure(l10nNow.imagePromptEmpty);
      final choices = await _imageChoices();
      if (!ref.mounted || seq != _seq) return;
      final choice = imageModelOf(choices, modelKey);
      if (choice == null) throw AgentFailure(l10nNow.imageGenNoModel);
      final spec = ImageGenSpec(
        prompt: text,
        attached: images.isNotEmpty,
        size: choice.sizes.contains(settings.imageSize)
            ? settings.imageSize
            : '',
        aspect: choice.aspects.contains(settings.imageAspect)
            ? settings.imageAspect
            : '',
        count: settings.imageCount,
      );
      final (ids, partial) = await _drawImages(
        choice,
        spec,
        attached: images,
        client: client,
        keep: () => seq == _seq && ref.mounted,
      );
      if (!ref.mounted || seq != _seq) return;
      LiveProgress.instance.endAssistant(success: true, keep: !_appForeground);
      final id = _newId();
      ref.read(assistantLiveProvider.notifier).reset();
      _set(
        state.copyWith(
          msgs: [
            ...state.msgs,
            AssistantMsg(
              id: id,
              role: MsgRole.ai,
              text: '',
              at: _now,
              imageIds: ids,
              imageBatch: ids.length,
              imageGen: spec,
              imageModel: modelKey,
            ),
          ],
          running: false,
          // 没出齐:出成的照挂,原因写在图下面
          imageErrors: partial == null
              ? null
              : {...state.imageErrors, id: partial},
        ),
      );
      unawaited(_drain());
    } catch (e) {
      if (!ref.mounted || seq != _seq) return;
      _pushError('$e');
    } finally {
      client.close();
      if (identical(_imageClient, client)) _imageClient = null;
    }
  }

  /// 图上的「重新生成」:照这条消息的请求再出一批,在原框里换。
  Future<void> generateImage(String msgId) async {
    final msg = _msg(msgId);
    final spec = msg?.imageGen;
    final key = msg?.imageModel;
    if (spec == null || key == null || state.imageRuns.contains(msgId)) return;
    final epoch = _regenEpoch;
    final sessionEpoch = _sessionEpoch;
    _set(
      state.copyWith(
        imageRuns: {...state.imageRuns, msgId},
        imageErrors: {...state.imageErrors}..remove(msgId),
      ),
      persist: false,
    );
    String? error;
    var ids = const <String>[];
    final client = ref.read(assistantHttpClientFactoryProvider)();
    _regenClients[msgId] = client;
    try {
      final choices = await _imageChoices();
      if (!ref.mounted ||
          epoch != _regenEpoch ||
          sessionEpoch != _sessionEpoch) {
        return;
      }
      final choice = imageModelOf(choices, key);
      if (choice == null) throw AgentFailure(l10nNow.imageGenNoModel);
      final attached = <Uint8List>[
        if (spec.attached)
          for (final h in askOf(msgId)?.imageHashes ?? const <String>[])
            ?await _repo.image(h),
      ];
      if (!ref.mounted ||
          epoch != _regenEpoch ||
          sessionEpoch != _sessionEpoch) {
        return;
      }
      (ids, error) = await _drawImages(
        choice,
        spec,
        attached: attached,
        client: client,
        keep: () =>
            ref.mounted &&
            epoch == _regenEpoch &&
            sessionEpoch == _sessionEpoch,
      );
    } catch (e) {
      if (epoch == _regenEpoch && sessionEpoch == _sessionEpoch) {
        error = '$e';
      }
    } finally {
      client.close();
      if (identical(_regenClients[msgId], client)) {
        _regenClients.remove(msgId);
      }
    }
    if (!ref.mounted || epoch != _regenEpoch || sessionEpoch != _sessionEpoch) {
      return;
    }
    final i = state.msgs.indexWhere((m) => m.id == msgId);
    if (i < 0) {
      if (state.imageRuns.contains(msgId) ||
          state.imageErrors.containsKey(msgId)) {
        _set(
          state.copyWith(
            imageRuns: {...state.imageRuns}..remove(msgId),
            imageErrors: {...state.imageErrors}..remove(msgId),
          ),
          persist: false,
        );
      }
      return;
    }
    final errors = {...state.imageErrors}..remove(msgId);
    if (error != null) errors[msgId] = error;
    var msgs = state.msgs;
    final attach = ids.isNotEmpty;
    if (attach) {
      msgs = [...msgs];
      msgs[i] = msgs[i].copyWith(
        imageIds: [...msgs[i].imageIds, ...ids],
        imageBatch: ids.length,
      );
    }
    _set(
      state.copyWith(
        msgs: msgs,
        imageRuns: {...state.imageRuns}..remove(msgId),
        imageErrors: errors,
      ),
      persist: attach,
    );
  }

  /// 按 [spec] 让 [choice] 同时出 [ImageGenSpec.count] 张、存进图库。
  /// 按次序返回条目 id 和第一张没出成的原因;一张都没出成就抛这个原因。
  /// [attached] 是这轮提问附的图;[keep] 返回 false 之后出好的不存。
  Future<(List<String>, String?)> _drawImages(
    ImageModelChoice choice,
    ImageGenSpec spec, {
    List<Uint8List> attached = const [],
    required http.Client client,
    bool Function()? keep,
  }) async {
    final images = [for (final b in attached) await prepareLlmImage(b)];
    var sid = '';
    try {
      sid = (await ref.read(botSessionProvider.future))?.sessionId ?? '';
    } catch (_) {}
    final gen = imageGenClientFor(
      choice,
      backendBase: ref.read(backendBaseProvider).value ?? '',
      sessionId: sid,
    );
    final ImageGenInput input = (
      prompt: spec.prompt,
      images: images,
      size: spec.size,
      aspect: spec.aspect,
    );
    final (ids, error) = await drawBatch(spec.count, () async {
      final png = await ensurePng(await gen.generate(input, client: client));
      if (keep != null && !keep()) return null;
      return _saveImage(png);
    });
    if (ids.isEmpty) throw error ?? AgentFailure(l10nNow.imageGenNoImage);
    return (ids, error == null ? null : '$error');
  }

  /// 出好的图进图库,返回条目 id。
  Future<String> _saveImage(Uint8List png) async {
    final (w, h) = imageSizeOf(png) ?? await decodeImageSize(png);
    final r = await ref
        .read(galleryProvider.notifier)
        .addResultToGallery(
          bytes: png,
          width: w,
          height: h,
          seed: 0,
          target: ref.read(gallerySaveTargetProvider),
        );
    return r.id;
  }

  /// 全部图像模型。后端渠道列表最多等 [_imageChannelsWait]。
  Future<List<ImageModelChoice>> _imageChoices() async {
    PlanaImageChannels? plana;
    try {
      plana = await ref
          .read(planaImageChannelsProvider.future)
          .timeout(_imageChannelsWait);
    } catch (_) {}
    List<CustomEndpoint> endpoints;
    try {
      endpoints = await ref.read(customEndpointsProvider.future);
    } catch (_) {
      endpoints = const [];
    }
    return imageModelChoices(plana, endpoints);
  }

  /// 「自动写入创作页」/「出词后自动生成」两个开关的落点:先导入再出图。
  /// 发问之后切去了别的画布,或当前画布的模型助手不支持,两样都不自动做。
  /// 要花点数的先停在授权卡上,点了再接着走。
  void _autoAfterDraw(String msgId, String sourceCanvasId) {
    if (ref.read(canvasWorkspaceProvider).activeId != sourceCanvasId) return;
    final model = ref.read(generateProvider).params.model;
    if (!assistantSupportsModel(model)) return;
    final settings = assistantSettingsOf(ref);
    if (settings.autoImport) applyProposal(msgId);
    if (_msg(msgId)?.draw?.approval.waiting ?? true) return;
    _autoGenerate(msgId);
  }

  /// 授权之后 / 不用授权时的自动出图。
  ///
  /// 连出是 AI 照用户的话定的:免费的直接开始,要扣点的只在用户点了「允许」后开始。
  /// 单张照旧看「出词后自动生成」。
  void _autoGenerate(String msgId) {
    final d = _msg(msgId)?.draw;
    if (d == null) return;
    if (d.isBatch) {
      if (d.approval == Approval.approved || planCost(d) == 0) {
        unawaited(runBatch(msgId));
      }
      return;
    }
    if (assistantSettingsOf(ref).autoGenerate) unawaited(generateFrom(msgId));
  }

  /// 授权卡上的两颗按钮。[allow] = 允许花点数;否则尺寸按免费档、要扣点的连出不自动开始。
  ///
  /// 已经导入了的,允许之后创作页的尺寸跟着换成 AI 要的那个(撤销照样退得回去)。
  void decide(String msgId, {required bool allow}) {
    final i = state.msgs.indexWhere((m) => m.id == msgId);
    if (i < 0) return;
    final msg = state.msgs[i];
    final d = msg.draw;
    if (d == null || !d.approval.waiting) return;
    final next = d.copyWith(
      approval: allow ? Approval.approved : Approval.declined,
    );
    var change = msg.change;
    final c = change;
    final w = ref.read(canvasWorkspaceProvider);
    if (c != null &&
        !c.undone &&
        (c.canvasId == null || c.canvasId == w.activeId)) {
      if (next.effectiveSize case (final nw, final nh)) {
        final p = ref.read(generateProvider).params;
        if (p.width != nw || p.height != nh) {
          ref.read(generateProvider.notifier).setSize(nw, nh);
          change = AssistantChange(
            before: c.before,
            after: c.after,
            canvasId: c.canvasId,
            sizeBefore: c.sizeBefore ?? (p.width, p.height),
            sizeAfter: (nw, nh),
          );
        }
      }
    }
    final msgs = [...state.msgs];
    msgs[i] = msg.copyWith(draw: next, change: change);
    _set(state.copyWith(msgs: msgs));
    _autoGenerate(msgId);
  }

  /// 连续出图:把一份提议的每个画面按张数一张张出完。出到一半失败或被停下就收手,
  /// 已经出好的照挂在这条消息上。同一条消息同时只跑一批。
  Future<void> runBatch(String msgId) async {
    final d = _msg(msgId)?.draw;
    if (d == null || _msg(msgId)!.promptAsText) return;
    if (state.batches.containsKey(msgId)) return;
    final frames = d.frames;
    final total = d.isBatch ? d.total : 1;
    final each = d.isBatch ? d.count : 1;
    final inline = assistantSettingsOf(ref).inlineImage;
    var progress = BatchProgress(total: total, inline: inline);
    void put(BatchProgress? p) {
      final next = {...state.batches};
      if (p == null) {
        next.remove(msgId);
      } else {
        next[msgId] = p;
      }
      _set(state.copyWith(batches: next), persist: false);
    }

    put(progress);
    bool stopping() => state.batches[msgId]?.stopping ?? true;
    final gen = ref.read(generationProvider.notifier);
    String? running; // 手上这一单,后台进度条按它的步数走
    // iOS 26 起切到后台也接着出(见 ContinuedWork);在系统界面点停止 = 这里的「停」,
    // 手上那张出完就不再续。
    final lease = ContinuedWork.instance.begin(
      title: l10nNow.bgBatchTitle,
      progress: () {
        final id = running;
        final f = id == null ? 0.0 : gen.jobFraction(id);
        return (
          fraction: total <= 0 ? 0 : (progress.done + f) / total,
          detail: l10nNow.bgImageOf(min(progress.done + 1, total), total),
        );
      },
      onCancel: () => stopBatch(msgId),
    );
    // 这一批真挂上对话的张数(没认出图库条目的那张不算)
    var attached = 0;
    try {
      outer:
      for (final f in frames) {
        final sent = _proposals.sendState(f);
        for (var k = 0; k < each; k++) {
          if (stopping()) break outer;
          // 后台派出去的新单活不过系统挂起(同循环,见 untilForeground);
          // 系统在担保时照常放行
          await untilForeground(cancelled: stopping);
          if (stopping()) break outer;
          final ({bool ok, String? id}) r;
          try {
            r = await _proposals.generate(
              sent,
              inline: inline,
              onJob: (jobId) {
                running = jobId;
                if (inline) _trackJob(msgId, jobId);
              },
            );
          } finally {
            running = null;
            _trackJob(msgId, null);
          }
          // 失败 / 被取消就收手:挂机连着失败没有意义,也不替用户决定重试(同循环生成)
          if (!r.ok) {
            progress = progress.copyWith(failed: true);
            break outer;
          }
          final imageId = r.id;
          // 这一批出好的都平铺在对话里,不只最新那一张。先挂图再报进度:
          // 格子里那张图和进度一起换,不先空一下
          if (imageId != null) {
            _attachImage(msgId, imageId, batch: ++attached);
          }
          progress = progress.copyWith(
            done: progress.done + 1,
            attached: attached,
          );
          if (state.batches.containsKey(msgId)) {
            put(
              progress.copyWith(
                stopping: state.batches[msgId]?.stopping ?? false,
              ),
            );
          }
        }
      }
    } finally {
      put(null);
      final l = l10nNow;
      lease.end(
        success: !progress.failed,
        title: progress.done >= total ? l.bgBatchDone : l.bgBatchStopped,
        detail: l.bgImagesDone(progress.done),
      );
    }
  }

  /// 停下这一批:手上那张出完就不再续。
  void stopBatch(String msgId) {
    final p = state.batches[msgId];
    if (p == null || p.stopping) return;
    _set(
      state.copyWith(
        batches: {...state.batches, msgId: p.copyWith(stopping: true)},
      ),
      persist: false,
    );
  }

  /// 换对话时:所有在跑的批次手上那张出完就停。
  void _stopBatches() {
    if (state.batches.isEmpty) return;
    _set(
      state.copyWith(
        batches: {
          for (final e in state.batches.entries)
            e.key: e.value.copyWith(stopping: true),
        },
      ),
      persist: false,
    );
  }

  void _attachImage(String msgId, String imageId, {int batch = 1}) {
    final i = state.msgs.indexWhere((m) => m.id == msgId);
    if (i < 0) return; // 出图这段时间里被截断/归档了
    final msgs = [...state.msgs];
    msgs[i] = msgs[i].copyWith(
      imageIds: [...msgs[i].imageIds, imageId],
      imageBatch: batch,
    );
    _set(state.copyWith(msgs: msgs));
  }

  /// 拿某条消息的提议出一张图。结果卡上的「生成」和自动生成都走这里。
  /// 显示成纯文本的那种提议不出图。[frame] 见 [previewSendState]。
  Future<void> generateFrom(String msgId, {int? frame}) async {
    if (_genFromBusy.contains(msgId)) return;
    if (_msg(msgId)?.promptAsText ?? false) return;
    final sent = previewSendState(msgId, frame: frame);
    if (sent == null) return;
    _genFromBusy.add(msgId);
    final sessionEpoch = _sessionEpoch;
    final inline = assistantSettingsOf(ref).inlineImage;
    final String? imageId;
    try {
      imageId = (await _proposals.generate(
        sent,
        inline: inline,
        // 只有内联显示才跟单:不然页面已经切去图库看进度了
        onJob: inline
            ? (jobId) {
                if (ref.mounted && sessionEpoch == _sessionEpoch) {
                  _trackJob(msgId, jobId);
                }
              }
            : null,
      )).id;
    } finally {
      _genFromBusy.remove(msgId);
      if (ref.mounted) _trackJob(msgId, null);
    }
    if (!ref.mounted || imageId == null || sessionEpoch != _sessionEpoch) {
      return;
    }
    _attachImage(msgId, imageId);
  }

  /// 记 / 清「这条消息正在出哪一单」。
  void _trackJob(String msgId, String? jobId) {
    final next = {...state.jobs};
    if (jobId == null) {
      if (next.remove(msgId) == null) return;
    } else {
      next[msgId] = jobId;
    }
    _set(state.copyWith(jobs: next), persist: false);
  }

  /// 停:立即中止在途请求并关闭托管客户端,把本轮提问(连同附图)退回输入框。
  Future<QueuedAsk?> stop() async {
    if (!state.running && _regenClients.isEmpty && state.imageRuns.isEmpty) {
      return null;
    }
    final wasRunning = state.running;
    _abortActiveRuns(traceReason: wasRunning ? '手动停止' : null);
    final last = wasRunning ? state.msgs.lastOrNull : null;
    final ask = last?.role == MsgRole.user ? last : null;
    ref.read(assistantLiveProvider.notifier).reset();
    _set(
      state.copyWith(
        msgs: ask == null
            ? state.msgs
            : state.msgs.sublist(0, state.msgs.length - 1),
        running: false,
        imageRuns: const {},
      ),
      persist: ask != null,
    );
    if (ask == null) return null;
    return QueuedAsk(
      id: ask.id,
      text: ask.text,
      at: ask.at,
      images: [for (final h in ask.imageHashes) ?await _repo.image(h)],
      withCanvas: ask.withCanvas,
    );
  }

  // ---- 写回 / 撤销 ----

  /// 某条消息提议里的一个画面([DrawProposal.frames] 的第 [frame] 个);
  /// [frame] 为 null 或越界就是本体。
  DrawProposal? _frameOf(AssistantMsg? msg, int? frame) {
    final d = msg?.draw;
    if (d == null || frame == null) return d;
    final fs = d.frames;
    return frame >= 0 && frame < fs.length ? fs[frame] : d;
  }

  /// 这条提议如果拿去生成会发出什么 —— 不改任何状态。结果卡的费用估算也用它。
  /// 连续出图的几个画面,详情弹层翻到哪个就按哪个算([frame]);不给就是本体。
  GenerateState? previewSendState(String msgId, {int? frame}) {
    final r = _frameOf(_msg(msgId), frame);
    return r == null ? null : _proposals.sendState(r);
  }

  /// 导入这条提议(或第 [frame] 个画面)时,角色数超出当前模型上限要截掉几个。
  ({int cap, int dropped}) proposalCharTruncation(String msgId, {int? frame}) {
    final r = _frameOf(_msg(msgId), frame);
    if (r == null) return (cap: 0, dropped: 0);
    return _proposals.charTruncation(r);
  }

  /// 把某条 AI 消息的提议导入创作页。幂等:已经导入且没撤销过就直接返回 true。
  /// [frame] 同 [previewSendState]:弹层翻到第几个画面,导入的就是那一个。
  bool applyProposal(String msgId, {int? frame}) {
    final i = state.msgs.indexWhere((m) => m.id == msgId);
    if (i < 0) return false;
    final msg = state.msgs[i];
    final r = _frameOf(msg, frame);
    if (r == null || msg.promptAsText) return false;
    if (msg.change != null && !msg.change!.undone) return true;
    final change = _proposals.importProposal(r);
    if (change == null) return false;
    final msgs = [...state.msgs];
    // 撤销过再导入:新的 change 直接覆盖那条 undone 的记录
    msgs[i] = msg.copyWith(change: change);
    _set(state.copyWith(msgs: msgs, changedUnseen: true));
    return true;
  }

  /// 导入的那张画布与那一轮写回时是否还一致。false = 用户之后自己又改过。
  bool inSyncWith(AssistantChange c) => _proposals.inSync(c);

  /// 撤销一条 AI 消息的写回:把导入前的快照整份恢复回去。
  ///
  /// 返回 false = 没有回滚,因为用户在写回之后自己又改过;调用方先问一句,
  /// 再带 `force: true` 来第二次。
  bool undo(String msgId, {bool force = false}) {
    final i = state.msgs.indexWhere((m) => m.id == msgId);
    if (i < 0) return true;
    final c = state.msgs[i].change;
    if (c == null || c.undone) return true;
    if (!force && !_proposals.inSync(c)) return false;
    _proposals.revert(c);
    final msgs = [...state.msgs];
    msgs[i] = msgs[i].copyWith(change: c.copyWith(undone: true));
    _set(state.copyWith(msgs: msgs));
    return true;
  }

  /// 用户切去创作页看过了,角标熄灭。
  void markSeen() {
    if (!state.changedUnseen) return;
    _set(state.copyWith(changedUnseen: false), persist: false);
  }

  // ---- 消息级操作 ----

  /// 「从这里重新开始」:运行中不执行;丢掉这条及之后的全部消息与排队项,返回原文。
  String? truncateFrom(String msgId) {
    if (_busy) return null;
    final i = state.msgs.indexWhere((m) => m.id == msgId);
    if (i < 0) return null;
    final text = state.msgs[i].text;
    _set(state.copyWith(msgs: state.msgs.take(i).toList(), queue: const []));
    return text;
  }

  /// 编辑历史提问:丢掉这条及之后的全部消息与排队项,返回完整草稿(含附图与引用画布状态)。
  Future<QueuedAsk?> truncateForEdit(String msgId) async {
    if (_busy) return null;
    final i = state.msgs.indexWhere((m) => m.id == msgId);
    if (i < 0) return null;
    final m = state.msgs[i];
    final sessionEpoch = _sessionEpoch;
    _starting = true;
    final List<Uint8List> images;
    try {
      images = [for (final h in m.imageHashes) ?await _repo.image(h)];
    } finally {
      _starting = false;
    }
    if (!ref.mounted || sessionEpoch != _sessionEpoch || _busy) return null;
    final idx = state.msgs.indexWhere((x) => x.id == msgId);
    if (idx < 0) return null;
    _set(state.copyWith(msgs: state.msgs.take(idx).toList(), queue: const []));
    return QueuedAsk(
      id: m.id,
      text: m.text,
      at: m.at,
      images: images,
      withCanvas: m.withCanvas,
    );
  }

  /// 从某一句提问重新来:丢掉它和之后的对话与排队项,把原话连同附图与「引没引创作页」再发一次。
  Future<void> retryFrom(String userMsgId) async {
    if (_busy) return;
    final i = state.msgs.indexWhere(
      (m) => m.id == userMsgId && m.role == MsgRole.user,
    );
    if (i < 0) return;
    final m = state.msgs[i];
    final sessionEpoch = _sessionEpoch;
    _starting = true;
    try {
      final images = [for (final h in m.imageHashes) ?await _repo.image(h)];
      if (!ref.mounted || sessionEpoch != _sessionEpoch) return;
      final idx = state.msgs.indexWhere(
        (x) => x.id == userMsgId && x.role == MsgRole.user,
      );
      if (idx < 0) return;
      _set(
        state.copyWith(msgs: state.msgs.take(idx).toList(), queue: const []),
      );
      final trimmed = m.text.trim();
      if (trimmed.isEmpty && images.isEmpty) return;
      await _send(trimmed, images: images, withCanvas: m.withCanvas);
    } finally {
      _starting = false;
    }
  }

  /// 「这轮重新生成」:回到最后一次提问之前,把原话再发一次。
  Future<void> retryLast() async {
    for (var i = state.msgs.length - 1; i >= 0; i--) {
      if (state.msgs[i].role == MsgRole.user) {
        return retryFrom(state.msgs[i].id);
      }
    }
  }

  /// 某条 AI 回复 / 报错回的是哪一句:往前找最近的那条提问。
  AssistantMsg? askOf(String msgId) {
    final i = state.msgs.indexWhere((m) => m.id == msgId);
    for (var j = i - 1; j >= 0; j--) {
      if (state.msgs[j].role == MsgRole.user) return state.msgs[j];
    }
    return null;
  }

  /// 这一句提问之后还有没有别的提问。有的话从它重来会把后面那几轮一起丢掉。
  bool hasLaterAsks(String userMsgId) {
    final i = state.msgs.indexWhere((m) => m.id == userMsgId);
    return i >= 0 && state.msgs.skip(i + 1).any((m) => m.role == MsgRole.user);
  }

  // ---- 会话 ----

  /// 「新对话」:中止在途任务,当前这段存进历史并清空运行态,模式回到「无」。
  /// 返回是否真的归档了(空对话不入库)。
  bool archiveCurrent() {
    final wasRunning = state.running;
    _abortActiveRuns();
    _sessionEpoch++;
    _traces.clear();
    _stopBatches();
    ref.read(assistantLiveProvider.notifier).reset();
    final cur = state.msgs;
    if (!cur.any((m) => m.role == MsgRole.user)) {
      if (cur.isNotEmpty ||
          wasRunning ||
          state.mode != AssistantMode.normal ||
          state.queue.isNotEmpty ||
          state.imageRuns.isNotEmpty ||
          state.imageErrors.isNotEmpty) {
        _set(
          state.copyWith(
            msgs: const [],
            mode: AssistantMode.normal,
            running: false,
            queue: const [],
            imageRuns: const {},
            imageErrors: const {},
          ),
          persist: cur.isNotEmpty,
        );
      }
      return false;
    }
    final s = ArchivedSession(id: _nextArchiveId(), msgs: cur, at: cur.last.at);
    _set(
      state.copyWith(
        msgs: const [],
        mode: AssistantMode.normal,
        running: false,
        queue: const [],
        imageRuns: const {},
        imageErrors: const {},
        sessions: [
          s,
          ...state.sessions,
        ].take(SessionRepository.maxSessions).toList(),
      ),
    );
    return true;
  }

  /// 打开一段历史:先中止在途任务,再切到目标对话;当前那段(非空)顺手归档。
  void openSession(int id) {
    final i = state.sessions.indexWhere((s) => s.id == id);
    if (i < 0) return;
    final target = state.sessions[i];
    _abortActiveRuns();
    _sessionEpoch++;
    _traces.clear();
    _stopBatches();
    ref.read(assistantLiveProvider.notifier).reset();
    final rest = [...state.sessions]..removeAt(i);
    final cur = state.msgs;
    if (cur.any((m) => m.role == MsgRole.user)) {
      rest.insert(
        0,
        ArchivedSession(id: _nextArchiveId(), msgs: cur, at: cur.last.at),
      );
    }
    _set(
      state.copyWith(
        msgs: target.msgs,
        sessions: rest.take(SessionRepository.maxSessions).toList(),
        mode: conversationMode(target.msgs),
        running: false,
        queue: const [],
        imageRuns: const {},
        imageErrors: const {},
      ),
    );
  }

  void deleteSession(int id) => _set(
    state.copyWith(
      sessions: [
        for (final s in state.sessions)
          if (s.id != id) s,
      ],
    ),
  );

  void clearSessions() => _set(state.copyWith(sessions: const []));
}
