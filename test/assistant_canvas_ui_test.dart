import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;

import 'package:plana_app/core/auth/bot_session_store.dart';
import 'package:plana_app/core/net/anlas_provider.dart';
import 'package:plana_app/core/net/backend_config.dart';
import 'package:plana_app/core/net/gen_abort.dart';
import 'package:plana_app/core/net/nai_client.dart' show NaiSubscription;
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/store/gen_settings.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/core/util/image_pick.dart' show PickedImage;
import 'package:plana_app/features/assistant/agent_model.dart';
import 'package:plana_app/features/assistant/agent_trace.dart';
import 'package:plana_app/features/assistant/application/assistant_controller.dart';
import 'package:plana_app/features/assistant/application/draft_images.dart';
import 'package:plana_app/features/assistant/application/proposal_service.dart';
import 'package:plana_app/features/assistant/assistant_page.dart';
import 'package:plana_app/features/assistant/assistant_settings.dart';
import 'package:plana_app/features/assistant/custom_endpoint.dart';
import 'package:plana_app/features/assistant/domain/agent_event.dart';
import 'package:plana_app/features/assistant/domain/agent_result.dart';
import 'package:plana_app/features/assistant/domain/conversation.dart';
import 'package:plana_app/features/assistant/domain/image_gen.dart';
import 'package:plana_app/features/assistant/image_gen/image_models.dart';
import 'package:plana_app/features/assistant/presets/preset_rule.dart';
import 'package:plana_app/features/assistant/presets/rules_library.dart';
import 'package:plana_app/features/assistant/rules_preset_detail_page.dart';
import 'package:plana_app/features/assistant/runtime/agent_runtime.dart';
import 'package:plana_app/features/assistant/domain/turn_request.dart';
import 'package:plana_app/features/assistant/tools/tool_settings.dart';
import 'package:plana_app/features/assistant/tools/web_search.dart';
import 'package:plana_app/features/assistant/widgets/inline_images.dart';
import 'package:plana_app/features/assistant/widgets/proposal_actions.dart';
import 'package:plana_app/features/generate/agent_chars.dart';
import 'package:plana_app/features/generate/canvas_state.dart';
import 'package:plana_app/features/generate/generate_state.dart';
import 'package:plana_app/features/generate/models.dart';
import 'package:plana_app/features/generate/prompt_sections.dart';
import 'package:plana_app/features/inspiration/public_tags.dart';
import 'package:plana_app/features/inspiration/tag_library.dart';
import 'package:plana_app/features/inspiration/tag_models.dart';
import 'package:plana_app/l10n/app_localizations.dart';

Directory _tempRoot(String prefix) {
  final root = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() async {
    for (var i = 0; i < 10; i++) {
      try {
        if (root.existsSync()) root.deleteSync(recursive: true);
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });
  return root;
}

Uint8List _png1x1() {
  final im = img.Image(width: 1, height: 1);
  im.setPixelRgba(0, 0, 200, 100, 50, 255);
  return Uint8List.fromList(img.encodePng(im));
}

class _FixedBotSession extends BotSessionNotifier {
  _FixedBotSession(this.session, {this.error});
  final BotSession? session;
  final Object? error;

  @override
  Future<BotSession?> build() async {
    if (error != null) throw error!;
    return session;
  }
}

class _FixedBackendBase extends BackendBaseNotifier {
  _FixedBackendBase(this.url);
  final String url;

  @override
  Future<String> build() async => url;
}

class _FixedAssistantSettings extends AssistantSettingsNotifier {
  _FixedAssistantSettings(this.initial);
  final AssistantSettings initial;

  @override
  Future<AssistantSettings> build() async => initial;
}

class _FixedModelPref extends AssistantModelPrefNotifier {
  _FixedModelPref(this.initial);
  final String initial;

  @override
  Future<String> build() async => initial;
}

class _FixedEndpoints extends CustomEndpointsNotifier {
  _FixedEndpoints(this.list);
  final List<CustomEndpoint> list;

  @override
  Future<List<CustomEndpoint>> build() async => list;
}

class _FixedToolSettings extends ToolSettingsNotifier {
  @override
  Future<ToolSettings> build() async => const ToolSettings();
}

/// 联网搜索配置平时读加密存储;widget 测试的假时钟里平台通道不回,这里给死默认值。
class _FixedWebSearchConfig extends WebSearchConfigNotifier {
  @override
  Future<WebSearchConfig> build() async => const WebSearchConfig();
}

class _FixedRulesLibrary extends RulesLibraryNotifier {
  _FixedRulesLibrary([this.initial = const RulesLibrary()]);
  final RulesLibrary initial;

  @override
  Future<RulesLibrary> build() async => initial;
}

class _FixedTagLibrary extends TagLibrary {
  _FixedTagLibrary(this.entries);
  final List<TagEntry> entries;

  @override
  Future<TagLibraryState> build() async => TagLibraryState(entries: entries);
}

class _FixedMyPublicTags extends MyPublicTags {
  _FixedMyPublicTags(this.cached);
  final Map<TagCategory, List<TagEntry>> cached;

  @override
  Future<Map<TagCategory, List<TagEntry>>> build() async => cached;
}

class _FixedGenSettings extends GenSettingsNotifier {
  @override
  Future<GenSettings> build() async => const GenSettings(genNotify: false);
}

class _FixedAnlas extends AnlasNotifier {
  _FixedAnlas(this.sub);
  final NaiSubscription? sub;

  @override
  Future<NaiSubscription?> build() async => sub;
}

class _FakeRuntime implements AgentRuntime {
  _FakeRuntime(this.onRun);

  final Stream<AgentEvent> Function(AgentTurnRequest req, GenAbort? abort)
  onRun;

  @override
  String get route => AgentTrace.routeCustom;

  @override
  Stream<AgentEvent> run(
    AgentTurnRequest request, {
    AgentTrace? trace,
    GenAbort? abort,
  }) => onRun(request, abort);
}

class _BlockingHttpClient extends http.BaseClient {
  final _closed = Completer<void>();
  bool closed = false;
  int sendCount = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    sendCount++;
    await _closed.future;
    throw http.ClientException('Client is closed', request.url);
  }

  @override
  void close() {
    closed = true;
    if (!_closed.isCompleted) _closed.complete();
  }
}

CustomEndpoint _chatEp({
  String id = 'ep1',
  List<String> imageModels = const [],
}) => CustomEndpoint(
  id: id,
  name: 'TestEP',
  format: AgentApiFormat.openai,
  baseUrl: 'https://llm.test/v1',
  apiKey: 'secret',
  model: 'gpt-test',
  imageModels: imageModels,
);

Future<ProviderContainer> _makeContainer({
  AppStores? stores,
  AssistantSettings settings = const AssistantSettings(
    introVersion: kAssistantIntroVersion,
  ),
  String modelPref = '',
  List<CustomEndpoint>? endpoints,
  BotSession? botSession,
  Object? botSessionError,
  AgentModelList agentModels = const AgentModelList(),
  List<TagEntry> localTags = const [],
  List<TagEntry>? publicArtists,
  Object? publicArtistsError,
  List<TagEntry>? publicOcs,
  Object? publicOcsError,
  Map<TagCategory, List<TagEntry>> myPublicTags = const {},
  Stream<AgentEvent> Function(AgentTurnRequest req, GenAbort? abort)? onRun,
  http.Client Function()? httpClientFactory,
  PlanaImageChannels? planaImageChannels,
  NaiSubscription? anlas,
  RulesLibrary rulesLibrary = const RulesLibrary(),
}) async {
  final st = stores ?? await AppStores.open(rootOverride: _tempRoot('plana_ui'));
  final eps = endpoints ?? [_chatEp()];
  final effectivePref =
      modelPref.isEmpty && eps.isNotEmpty ? customModelKey(eps.first.id, eps.first.model) : modelPref;
  final c = ProviderContainer(
    overrides: [
      appStoresProvider.overrideWithValue(st),
      backendBaseProvider.overrideWith(() => _FixedBackendBase('')),
      botSessionProvider.overrideWith(
        () => _FixedBotSession(botSession, error: botSessionError),
      ),
      assistantSettingsProvider.overrideWith(
        () => _FixedAssistantSettings(settings),
      ),
      assistantModelPrefProvider.overrideWith(
        () => _FixedModelPref(effectivePref),
      ),
      customEndpointsProvider.overrideWith(() => _FixedEndpoints(eps)),
      agentModelsProvider.overrideWith((_) async => agentModels),
      toolSettingsProvider.overrideWith(_FixedToolSettings.new),
      webSearchConfigProvider.overrideWith(_FixedWebSearchConfig.new),
      rulesLibraryProvider.overrideWith(() => _FixedRulesLibrary(rulesLibrary)),
      tagLibraryProvider.overrideWith(() => _FixedTagLibrary(localTags)),
      myPublicTagsProvider.overrideWith(() => _FixedMyPublicTags(myPublicTags)),
      genSettingsProvider.overrideWith(_FixedGenSettings.new),
      planaImageChannelsProvider.overrideWith(
        (_) async =>
            planaImageChannels ??
            const (channels: <PlanaImageChannel>[], authorized: false),
      ),
      publicTagsProvider(TagCategory.artist).overrideWith((_) async {
        if (publicArtistsError != null) throw publicArtistsError;
        return publicArtists ?? const [];
      }),
      publicTagsProvider(TagCategory.character).overrideWith((_) async {
        if (publicOcsError != null) throw publicOcsError;
        return publicOcs ?? const [];
      }),
      if (anlas != null) anlasProvider.overrideWith(() => _FixedAnlas(anlas)),
      if (onRun != null)
        agentRuntimeFactoryProvider.overrideWithValue(
          ({
            required endpoint,
            required backendBase,
            required sessionId,
            required backendModel,
            required imageModel,
            offline,
            online,
            web,
          }) => _FakeRuntime(onRun),
        ),
      if (httpClientFactory != null)
        assistantHttpClientFactoryProvider.overrideWithValue(httpClientFactory),
    ],
  );
  addTearDown(() async {
    st.flushNow();
    await st.assistant.idle;
    await st.workspace.idle;
    c.dispose();
  });
  // 等待基础异步 provider 就绪
  await c.read(assistantSettingsProvider.future);
  await c.read(assistantModelPrefProvider.future);
  await c.read(customEndpointsProvider.future);
  await c.read(genSettingsProvider.future);
  await c.read(tagLibraryProvider.future);
  return c;
}

Future<void> _pumpMicrotasks([int rounds = 10]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

ProviderContainer _makeWidgetContainer({
  AppStores? stores,
  AssistantSettings settings = const AssistantSettings(
    introVersion: kAssistantIntroVersion,
  ),
  String modelPref = '',
  List<CustomEndpoint>? endpoints,
  BotSession? botSession,
  AgentModelList agentModels = const AgentModelList(),
  Stream<AgentEvent> Function(AgentTurnRequest req, GenAbort? abort)? onRun,
  http.Client Function()? httpClientFactory,
  NaiSubscription? anlas,
  RulesLibrary rulesLibrary = const RulesLibrary(),
}) {
  final st = stores ?? AppStores.ephemeral();
  final eps = endpoints ?? [_chatEp()];
  final effectivePref = modelPref.isEmpty && eps.isNotEmpty
      ? customModelKey(eps.first.id, eps.first.model)
      : modelPref;
  final c = ProviderContainer(
    overrides: [
      appStoresProvider.overrideWithValue(st),
      backendBaseProvider.overrideWith(() => _FixedBackendBase('')),
      botSessionProvider.overrideWith(() => _FixedBotSession(botSession)),
      assistantSettingsProvider.overrideWith(
        () => _FixedAssistantSettings(settings),
      ),
      assistantModelPrefProvider.overrideWith(
        () => _FixedModelPref(effectivePref),
      ),
      customEndpointsProvider.overrideWith(() => _FixedEndpoints(eps)),
      agentModelsProvider.overrideWith((_) async => agentModels),
      toolSettingsProvider.overrideWith(_FixedToolSettings.new),
      webSearchConfigProvider.overrideWith(_FixedWebSearchConfig.new),
      rulesLibraryProvider.overrideWith(() => _FixedRulesLibrary(rulesLibrary)),
      tagLibraryProvider.overrideWith(() => _FixedTagLibrary(const [])),
      myPublicTagsProvider.overrideWith(() => _FixedMyPublicTags(const {})),
      genSettingsProvider.overrideWith(_FixedGenSettings.new),
      planaImageChannelsProvider.overrideWith(
        (_) async =>
            const (channels: <PlanaImageChannel>[], authorized: false),
      ),
      publicTagsProvider(TagCategory.artist).overrideWith((_) async => const []),
      publicTagsProvider(
        TagCategory.character,
      ).overrideWith((_) async => const []),
      if (anlas != null) anlasProvider.overrideWith(() => _FixedAnlas(anlas)),
      if (onRun != null)
        agentRuntimeFactoryProvider.overrideWithValue(
          ({
            required endpoint,
            required backendBase,
            required sessionId,
            required backendModel,
            required imageModel,
            offline,
            online,
            web,
          }) => _FakeRuntime(onRun),
        ),
      if (httpClientFactory != null)
        assistantHttpClientFactoryProvider.overrideWithValue(httpClientFactory),
    ],
  );
  addTearDown(c.dispose);
  return c;
}

Widget _wrapApp(ProviderContainer c, Widget home) => UncontrolledProviderScope(
  container: c,
  child: MaterialApp(
    theme: AppTheme.light(),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    locale: const Locale('zh'),
    home: home,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('1. 控制器生命周期、真取消、防重入与状态隔离', () {
    test('stop() 同步触发 GenAbort、清空运行态并退回带图提问', () async {
      GenAbort? capturedAbort;
      final started = Completer<void>();
      final streamCtl = StreamController<AgentEvent>.broadcast();
      addTearDown(streamCtl.close);

      final c = await _makeContainer(
        onRun: (req, abort) {
          capturedAbort = abort;
          if (!started.isCompleted) started.complete();
          return streamCtl.stream;
        },
      );
      final ctl = c.read(assistantProvider.notifier);
      final imgBytes = _png1x1();

      unawaited(ctl.send('画一只蓝眼白猫', images: [imgBytes], withCanvas: false));
      await started.future;

      expect(c.read(assistantProvider).running, isTrue);
      expect(capturedAbort, isNotNull);
      expect(capturedAbort!.aborted, isFalse);

      final returned = await ctl.stop();
      expect(capturedAbort!.aborted, isTrue);
      expect(c.read(assistantProvider).running, isFalse);
      expect(c.read(assistantProvider).msgs, isEmpty);
      expect(returned, isNotNull);
      expect(returned!.text, '画一只蓝眼白猫');
      expect(returned.images.length, 1);
      expect(returned.images.first, imgBytes);
    });

    test('archiveCurrent / openSession 中止在途任务、清空状态并保证归档 ID 单调不撞车', () async {
      final aborts = <GenAbort>[];
      final streams = <StreamController<AgentEvent>>[];
      addTearDown(() async {
        for (final s in streams) {
          await s.close();
        }
      });

      final c = await _makeContainer(
        onRun: (req, abort) {
          if (abort != null) aborts.add(abort);
          final sc = StreamController<AgentEvent>();
          streams.add(sc);
          return sc.stream;
        },
      );
      final ctl = c.read(assistantProvider.notifier);

      unawaited(ctl.send('会话一提问'));
      await _pumpMicrotasks();
      unawaited(ctl.submit('排队项'));
      expect(c.read(assistantProvider).running, isTrue);
      expect(c.read(assistantProvider).queue.length, 1);

      // 归档会话一：在途 abort 被触发，运行态与队列清空
      expect(ctl.archiveCurrent(), isTrue);
      expect(aborts.first.aborted, isTrue);
      var st = c.read(assistantProvider);
      expect(st.running, isFalse);
      expect(st.queue, isEmpty);
      expect(st.imageRuns, isEmpty);
      expect(st.imageErrors, isEmpty);
      expect(c.read(assistantLiveProvider).liveTools, isEmpty);
      expect(st.sessions.length, 1);
      final s1Id = st.sessions.first.id;

      // 会话二再发一轮，切回会话一时同样中止会话二
      unawaited(ctl.send('会话二提问'));
      await _pumpMicrotasks();
      expect(aborts.length, 2);
      expect(aborts.last.aborted, isFalse);

      ctl.openSession(s1Id);
      expect(aborts.last.aborted, isTrue);
      st = c.read(assistantProvider);
      expect(st.running, isFalse);
      expect(st.queue, isEmpty);
      expect(st.msgs.single.text, '会话一提问');
      expect(st.sessions.length, 1);
      final s2Id = st.sessions.first.id;

      // 连续同毫秒归档，ID 严格递增不撞车
      expect(s2Id, isNot(s1Id));
      expect(ctl.archiveCurrent(), isTrue);
      final s3Id = c.read(assistantProvider).sessions.first.id;
      expect(s3Id, greaterThan(s2Id));
    });

    test('generateImage 托管 client 在切会话与销毁时关闭，不写脏 imageErrors', () async {
      final clients = <_BlockingHttpClient>[];
      final stores = await AppStores.open(rootOverride: _tempRoot('plana_img'));
      stores.assistant.initialCurrent = const [
        AssistantMsg(id: 'u1', role: MsgRole.user, text: 'cat', at: 1),
        AssistantMsg(
          id: 'a1',
          role: MsgRole.ai,
          text: '',
          at: 2,
          imageGen: ImageGenSpec(prompt: 'cat'),
          imageModel: 'custom:ep1/img-model',
        ),
      ];
      final c = await _makeContainer(
        stores: stores,
        endpoints: [_chatEp(imageModels: const ['img-model'])],
        httpClientFactory: () {
          final cl = _BlockingHttpClient();
          clients.add(cl);
          return cl;
        },
      );
      final ctl = c.read(assistantProvider.notifier);

      final fut = ctl.generateImage('a1');
      await _pumpMicrotasks();
      expect(c.read(assistantProvider).imageRuns, {'a1'});
      expect(clients.length, 1);
      expect(clients.first.closed, isFalse);

      // 切会话中止重生成，关闭 client，不污染新会话的 imageErrors
      ctl.archiveCurrent();
      await fut;
      expect(clients.first.closed, isTrue);
      expect(c.read(assistantProvider).imageRuns, isEmpty);
      expect(c.read(assistantProvider).imageErrors, isEmpty);

      // 回到旧会话再测 stop() 关闭托管的 generateImage client
      ctl.openSession(c.read(assistantProvider).sessions.first.id);
      final fut2 = ctl.generateImage('a1');
      await _pumpMicrotasks();
      expect(clients.length, 2);
      expect(clients.last.closed, isFalse);
      await ctl.stop();
      await fut2;
      expect(clients.last.closed, isTrue);
      expect(c.read(assistantProvider).imageRuns, isEmpty);
      expect(c.read(assistantProvider).imageErrors, isEmpty);
    });

    test('retryFrom 同步防双击且清掉旧分支队列', () async {
      final stores = await AppStores.open(rootOverride: _tempRoot('plana_retry'));
      final h = await stores.assistant.putImage(_png1x1());
      stores.assistant.initialCurrent = [
        AssistantMsg(
          id: 'u1',
          role: MsgRole.user,
          text: '重来一次',
          at: 1,
          imageHashes: [?h],
        ),
        const AssistantMsg(id: 'a1', role: MsgRole.ai, text: '旧回复', at: 2),
      ];
      var runCalls = 0;
      final sc = StreamController<AgentEvent>();
      addTearDown(sc.close);

      final c = await _makeContainer(
        stores: stores,
        onRun: (req, abort) {
          runCalls++;
          return sc.stream;
        },
      );
      final ctl = c.read(assistantProvider.notifier);

      // 连续两次不 await 调用 retryFrom
      final f1 = ctl.retryFrom('u1');
      final f2 = ctl.retryFrom('u1');
      await Future.wait([f1, f2]);
      await _pumpMicrotasks();

      expect(runCalls, 1);
      expect(c.read(assistantProvider).queue, isEmpty);
      expect(c.read(assistantProvider).msgs.length, 1);
      expect(c.read(assistantProvider).msgs.first.text, '重来一次');
    });

    test('truncateFrom / truncateForEdit 拦截运行态，空闲时保留附图与 withCanvas 并清队列', () async {
      final stores = await AppStores.open(rootOverride: _tempRoot('plana_trunc'));
      final imgBytes = _png1x1();
      final h = await stores.assistant.putImage(imgBytes);
      stores.assistant.initialCurrent = [
        AssistantMsg(
          id: 'u1',
          role: MsgRole.user,
          text: '原始提问',
          at: 1,
          imageHashes: [?h],
          withCanvas: true,
        ),
        const AssistantMsg(id: 'a1', role: MsgRole.ai, text: '回复一', at: 2),
      ];
      final sc = StreamController<AgentEvent>();
      addTearDown(sc.close);

      final c = await _makeContainer(
        stores: stores,
        onRun: (req, abort) => sc.stream,
      );
      final ctl = c.read(assistantProvider.notifier);

      // 运行中拦截截断
      unawaited(ctl.send('第二轮'));
      await _pumpMicrotasks();
      unawaited(ctl.submit('排队中'));
      expect(ctl.truncateFrom('u1'), isNull);
      expect(await ctl.truncateForEdit('u1'), isNull);
      expect(c.read(assistantProvider).msgs.length, 3);

      // 停下后截断编辑：保留附图和 withCanvas，并清掉旧队列
      await ctl.stop();
      expect(c.read(assistantProvider).queue.length, 1);
      final draft = await ctl.truncateForEdit('u1');
      expect(draft, isNotNull);
      expect(draft!.text, '原始提问');
      expect(draft.withCanvas, isTrue);
      expect(draft.images.length, 1);
      expect(draft.images.first, imgBytes);
      expect(c.read(assistantProvider).msgs, isEmpty);
      expect(c.read(assistantProvider).queue, isEmpty);
    });

    test('图像模型端点删除失效后，_send 平滑回落对话模型不锁死', () async {
      var chatCalled = false;
      final c = await _makeContainer(
        // 偏好指向已删除端点的图像模型 -> assistantImageModelProvider == null
        modelPref: 'image:custom:deleted_ep/flux',
        endpoints: [_chatEp()],
        botSession: const BotSession(sessionId: 'sid-1', botUserId: 'u1'),
        onRun: (req, abort) {
          chatCalled = true;
          return Stream.value(
            const AgentDone(AgentResult(replyText: '已回落对话模型')),
          );
        },
      );
      final ctl = c.read(assistantProvider.notifier);

      await ctl.send('写一段提示词');
      await _pumpMicrotasks();

      expect(chatCalled, isTrue);
      expect(c.read(assistantProvider).msgs.last.role, MsgRole.ai);
      expect(c.read(assistantProvider).msgs.last.text, '已回落对话模型');
    });

    test('排队前置拦截（不支持的模型 / 无可用免费模型）同步出队，不卡死后续发送', () async {
      var chatCalls = 0;
      final c = await _makeContainer(
        onRun: (req, abort) {
          chatCalls++;
          return Stream.value(const AgentDone(AgentResult(replyText: 'ok')));
        },
      );
      final gen = c.read(generateProvider.notifier);
      final ctl = c.read(assistantProvider.notifier);

      // 切到不支持的 Modal 模型 -> 拦截并出队
      gen.setModel('Anima XL 3.0');
      await ctl.submit('被拦下的第一条');
      expect(c.read(assistantProvider).queue, isEmpty);
      expect(c.read(assistantProvider).msgs.last.role, MsgRole.error);
      expect(chatCalls, 0);

      // 切回 NAI 4.5 -> 下一条正常发出不被卡死
      gen.setModel('NAI 4.5 Full');
      await ctl.submit('正常第二条');
      await _pumpMicrotasks();
      expect(chatCalls, 1);
      expect(c.read(assistantProvider).msgs.last.text, 'ok');

      // 无授权且无免费模型 -> 拦截并出队
      final c2 = await _makeContainer(
        endpoints: const [],
        modelPref: '',
        botSession: null,
        agentModels: const AgentModelList(),
      );
      final ctl2 = c2.read(assistantProvider.notifier);
      await ctl2.submit('没模型的第一条');
      expect(c2.read(assistantProvider).queue, isEmpty);
      expect(c2.read(assistantProvider).msgs.last.role, MsgRole.error);
    });

    test('botSessionProvider 抛异常时不导致未捕获异步错误', () async {
      final c = await _makeContainer(
        botSessionError: StateError('keystore broken'),
        onRun: (req, abort) =>
            Stream.value(const AgentDone(AgentResult(replyText: '仍可走自定义接口'))),
      );
      final ctl = c.read(assistantProvider.notifier);
      await ctl.send('你好');
      await _pumpMicrotasks();
      expect(c.read(assistantProvider).msgs.last.text, '仍可走自定义接口');
    });

    test('AgentDelta(reset: true) 清空工具轨迹，连续出队递增 turnSeq', () async {
      final liveSnapshots = <AssistantLiveState>[];
      var turn = 0;
      final c = await _makeContainer(
        onRun: (req, abort) async* {
          turn++;
          if (turn == 1) {
            yield const AgentToolCall('search_character', {'query': 'old'});
            yield const AgentToolResult('search_character', '1');
            yield const AgentDelta(text: '半截', reasoning: '旧思考');
            yield const AgentDelta(reset: true);
            yield const AgentToolCall('lookup_tag', {'query': 'halo'});
            yield const AgentToolResult('lookup_tag', '1');
            yield const AgentDone(AgentResult(replyText: '第一轮完成'));
          } else {
            yield const AgentDelta(reasoning: '第二轮思考');
            yield const AgentDone(AgentResult(replyText: '第二轮完成'));
          }
        },
      );
      c.listen(assistantLiveProvider, (_, next) => liveSnapshots.add(next));
      final ctl = c.read(assistantProvider.notifier);

      await ctl.submit('第一句');
      await _pumpMicrotasks();

      final aiMsg = c.read(assistantProvider).msgs.last;
      expect(aiMsg.text, '第一轮完成');
      expect(aiMsg.tools.map((t) => t.name).toList(), ['lookup_tag']);
      final firstSeq = c.read(assistantLiveProvider).turnSeq;

      await ctl.submit('第二句');
      await _pumpMicrotasks();
      final secondSeq = c.read(assistantLiveProvider).turnSeq;
      expect(secondSeq, greaterThan(firstSeq));
    });

    test('buildConversationHistory 跳过图像模型纯图轮与孤立回复，纯附图提问补占位', () {
      const msgs = [
        // 首条孤立 AI 消息 -> 跳过
        AssistantMsg(id: 'orphan', role: MsgRole.ai, text: '孤立回复', at: 1),
        // 图像模型纯图轮 -> 跳过整对，不留孤立 user
        AssistantMsg(id: 'u_img', role: MsgRole.user, text: '画猫', at: 2),
        AssistantMsg(
          id: 'a_img',
          role: MsgRole.ai,
          text: '',
          at: 3,
          imageGen: ImageGenSpec(prompt: '画猫'),
          imageModel: 'custom:ep1/img',
        ),
        // 纯附图提问 -> user 补非空占位 [图片]
        AssistantMsg(
          id: 'u_pic',
          role: MsgRole.user,
          text: '',
          at: 4,
          imageHashes: ['h1'],
        ),
        AssistantMsg(id: 'a_pic', role: MsgRole.ai, text: '这是一只蓝猫', at: 5),
        // 连续第二条孤立 AI -> 跳过
        AssistantMsg(id: 'a_extra', role: MsgRole.ai, text: '多余回复', at: 6),
        // 正常问答
        AssistantMsg(id: 'u_ok', role: MsgRole.user, text: '改成长发', at: 7),
        AssistantMsg(id: 'a_ok', role: MsgRole.ai, text: '已改成长发', at: 8),
      ];

      final history = buildConversationHistory(msgs, historyTurns: 10);
      expect(history, [
        {'role': 'user', 'content': '[图片]'},
        {'role': 'assistant', 'content': '这是一只蓝猫'},
        {'role': 'user', 'content': '改成长发'},
        {'role': 'assistant', 'content': '已改成长发'},
      ]);
    });

    test('公共库拉取失败回落 myPublicTagsProvider，画师负面合并公共库我发布的条目', () async {
      AgentTurnRequest? seenReq;
      const myPubArtist = TagEntry(
        id: 'pub_a1',
        publicId: 'a1',
        category: TagCategory.artist,
        name: '云画风',
        positive: 'artist:cloud_style',
        negative: 'sketch, ~disabled_neg~',
        createdBy: 'me',
      );
      const myPubOc = TagEntry(
        id: 'pub_oc1',
        publicId: 'oc1',
        category: TagCategory.character,
        name: '云角色',
        positive: '1girl, silver hair',
        createdBy: 'me',
      );

      // 场景 1：publicTagsProvider 抛错 -> _webLibrary 回落 myPublicTagsProvider
      final c1 = await _makeContainer(
        botSession: const BotSession(sessionId: 'sid', botUserId: 'me'),
        publicArtistsError: TimeoutException('slow'),
        publicOcsError: TimeoutException('slow'),
        myPublicTags: {
          TagCategory.artist: [myPubArtist],
          TagCategory.character: [myPubOc],
        },
        onRun: (req, abort) {
          seenReq = req;
          return Stream.value(
            const AgentDone(
              AgentResult(
                replyText: '完成',
                positive: 'artist:cloud_style, 1girl',
                negative: 'lowres',
              ),
            ),
          );
        },
      );
      await c1.read(assistantProvider.notifier).send('用云画风画云角色');
      await _pumpMicrotasks();

      expect(seenReq, isNotNull);
      expect(seenReq!.artists.map((a) => a['name']), ['云画风']);
      expect(seenReq!.ocs.map((o) => o['zh_name']), ['云角色']);
      // _libArtists 同样合并到了公共库我发布的画师负面，并剥除 ~disabled_neg~
      expect(
        c1.read(assistantProvider).msgs.last.draw?.negative,
        'lowres, sketch',
      );
    });
  });

  group('2. 多画布导入、分区导入、撤销保留 raw 与角色截断', () {
    test('画布 A 提问、等待期间切去画布 B：回复到达不自动导入，A、B 都不动；手动导入落到 B', () async {
      final sc = StreamController<AgentEvent>();
      addTearDown(sc.close);

      final c = await _makeContainer(
        settings: const AssistantSettings(
          autoImport: true,
          introVersion: kAssistantIntroVersion,
        ),
        onRun: (req, abort) => sc.stream,
      );
      final gen = c.read(generateProvider.notifier);
      final ws = c.read(canvasWorkspaceProvider.notifier);
      final ctl = c.read(assistantProvider.notifier);

      // 画布 A 原始内容
      final canvasA = c.read(canvasWorkspaceProvider).activeId;
      gen.setPrompts(
        positive: 'orig_A',
        positiveRaw: 'orig_A, ~hidden_A~',
        negative: 'neg_A',
      );

      unawaited(ctl.send('帮画布改词'));
      await _pumpMicrotasks();

      // 等待期间切去新建的画布 B
      final canvasB = ws.create();
      gen.setPrompts(
        positive: 'orig_B',
        positiveRaw: 'orig_B, ~hidden_B~',
        negative: 'neg_B',
      );
      expect(c.read(canvasWorkspaceProvider).activeId, canvasB);

      // 回复到达 -> 自动导入只对发问时那张(A)生效;人已经切走,两张都不碰
      sc.add(
        const AgentDone(
          AgentResult(
            replyText: '改好了',
            positive: 'ai_for_B',
            negative: 'ai_neg_B',
          ),
        ),
      );
      await sc.close();
      await _pumpMicrotasks();

      expect(c.read(generateProvider).prompt, 'orig_B');
      expect(c.read(generateProvider).negativePrompt, 'neg_B');
      final draftA = c.read(canvasWorkspaceProvider).find(canvasA)!;
      expect(draftA.prompts.prompt, 'orig_A');
      expect(draftA.prompts.negativePrompt, 'neg_A');
      final aiMsg = c.read(assistantProvider).msgs.last;
      expect(aiMsg.change, isNull);

      // 手动导入落到当前画布 B,撤销可把 B 完整恢复（含 ~hidden_B~）
      expect(ctl.applyProposal(aiMsg.id), isTrue);
      expect(c.read(generateProvider).prompt, 'ai_for_B');
      expect(c.read(generateProvider).negativePrompt, 'ai_neg_B');
      expect(c.read(assistantProvider).msgs.last.change?.canvasId, canvasB);
      expect(ctl.undo(aiMsg.id), isTrue);
      expect(c.read(generateProvider).prompt, 'orig_B');
      expect(c.read(generateProvider).promptRaw, 'orig_B, ~hidden_B~');
    });

    test('等待期间切到不支持助手的模型画布时，自动导入安全跳过且不覆写该画布', () async {
      final sc = StreamController<AgentEvent>();
      addTearDown(sc.close);

      final c = await _makeContainer(
        settings: const AssistantSettings(
          autoImport: true,
          introVersion: kAssistantIntroVersion,
        ),
        onRun: (req, abort) => sc.stream,
      );
      final gen = c.read(generateProvider.notifier);
      final ws = c.read(canvasWorkspaceProvider.notifier);
      final ctl = c.read(assistantProvider.notifier);

      gen.setPrompts(positive: 'keep_nai');
      unawaited(ctl.send('画布提问'));
      await _pumpMicrotasks();

      // 等待期间切到新建画布并改成 Anima（不支持助手）
      ws.create();
      gen.setModel('Anima');
      gen.setPrompts(positive: 'keep_anima');

      sc.add(
        const AgentDone(
          AgentResult(replyText: '完成', positive: 'should_not_overwrite'),
        ),
      );
      await sc.close();
      await _pumpMicrotasks();

      expect(c.read(generateProvider).prompt, 'keep_anima');
      expect(c.read(assistantProvider).msgs.last.change, isNull);
    });

    test('导入 → 撤销完整保留主提示词的 ~ 禁用词与 <#...> 折叠组', () async {
      final c = await _makeContainer();
      final gen = c.read(generateProvider.notifier);
      final ctl = c.read(assistantProvider.notifier);

      gen.setPrompts(
        positive: '1girl, solo',
        positiveRaw: '1girl, ~bad_tag~, <#构图: solo#>',
        negative: 'lowres',
        negativeRaw: 'lowres, ~keep_disabled~',
      );

      final svc = ProposalService(
        // 通过控制器走完整链路
        c.read(
          Provider((ref) => ref),
        ),
      );
      final change = svc.importProposal(
        const DrawProposal(positive: '2girls, smile', negative: 'blurry'),
      )!;
      expect(c.read(generateProvider).prompt, '2girls, smile');
      expect(c.read(generateProvider).promptRaw, '');

      svc.revert(change);
      expect(c.read(generateProvider).prompt, '1girl, solo');
      expect(
        c.read(generateProvider).promptRaw,
        '1girl, ~bad_tag~, <#构图: solo#>',
      );
      expect(c.read(generateProvider).negativePrompt, 'lowres');
      expect(
        c.read(generateProvider).negativePromptRaw,
        'lowres, ~keep_disabled~',
      );
      // 保持 ctl 未报错
      expect(ctl.state.msgs, isEmpty);
    });

    test('dropSectionWords 支持跨词权重、cleanPromptToken 归一与防未闭合 N:: 反转状态', () {
      const styleSections = [
        PromptSection.main(),
        PromptSection(
          id: 's1',
          name: '画风',
          positive: '0.8::artist:a, artist:b::, {artist:c, artist:d}, artist:foo_bar',
          artist: true,
        ),
      ];

      // 跨词数值权重与花括号组整组去重，避免双倍叠加
      expect(
        dropSectionWords(
          '1girl, 0.8::artist:a, artist:b::, {artist:c, artist:d}, Artist:foo bar, smile',
          styleSections,
          '',
          positive: true,
        ),
        '1girl, smile',
      );

      // AI 拆开权重外壳后仍能按 cleanPromptToken 归一去重
      expect(
        dropSectionWords(
          '1girl, artist:a, artist:b, smile',
          styleSections,
          '',
          positive: true,
        ),
        '1girl, smile',
      );

      // 未闭合 N:: 不反转后续正常权重组与标签状态
      expect(
        dropSectionWords(
          '1.2::unclosed_tag, 0.8::artist:a, artist:b::, artist:foo bar, 1girl',
          styleSections,
          '',
          positive: true,
        ),
        '1.2::unclosed_tag, 1girl',
      );

      // 含非分区词的混合组不能误删
      expect(
        dropSectionWords(
          '1girl, {artist:a, blue_eyes}, 0.8::artist:b, sunset::',
          styleSections,
          '',
          positive: true,
        ),
        '1girl, {artist:a, blue_eyes}, 0.8::artist:b, sunset::',
      );
    });

    test('importPromptsInto 收尾过 normalizeSections，消除孤立启用的主体行', () {
      final onlyDisabledMain = GenerateState.initial().copyWith(
        prompt: 'old',
        sections: [const PromptSection.main().copyWith(enabled: false)],
      );
      var i = 0;
      final out = importPromptsInto(
        onlyDisabledMain,
        '1girl, new_prompt',
        'lowres',
        SectionImport.main,
        newId: () => 'x${i++}',
      );
      expect(out.prompt, '1girl, new_prompt');
      expect(out.sections, isEmpty);
    });

    test('withArtistNegatives 边界匹配防前缀误伤且对负面执行 outputOf', () {
      const artists = [
        TagEntry(
          id: 'a1',
          category: TagCategory.artist,
          name: 'Ask',
          positive: 'artist:ask',
          negative: 'lowres, ~disabled_neg~, <#组: blurry#>',
        ),
      ];

      // 前缀相似但不是同一个画师 -> 不误伤
      expect(
        withArtistNegatives(
          const DrawProposal(
            positive: '1girl, artist:ask_(askzy), artist:ask2, artist:ask extra',
            negative: 'bad hands',
          ),
          artists,
        ),
        'bad hands',
      );

      // 完整边界命中（逗号 / 权重包裹）-> 补负面且剥除 ~disabled_neg~ 与折叠标记
      expect(
        withArtistNegatives(
          const DrawProposal(
            positive: '1girl, 0.8::artist:ask::, smile',
            negative: 'bad hands',
          ),
          artists,
        ),
        'bad hands, lowres, blurry',
      );
    });

    test('buildAgentCharacters 准确报告 V5→V4.5 超上限被截断数量', () {
      final chars = [
        for (var i = 1; i <= 8; i++)
          (name: '角色$i', positive: 'p$i', negative: '', position: ''),
      ];
      var id = 0;
      final built = buildAgentCharacters(
        chars,
        model: 'NAI 4.5 Full',
        newId: () => 'c${id++}',
      );
      expect(built.chars.length, 6);
      expect(built.dropped, 2);
      expect(agentCharacterTruncation(8, 'NAI 4.5 Full'), (cap: 6, dropped: 2));
      expect(agentCharacterTruncation(8, 'NAI 5.0 Full'), (cap: 32, dropped: 0));
    });
  });

  group('3. UI 回归、选图防 OOM 与防双击', () {
    test('DraftImages.removeAt 越界安全 & submit 队列上限保护', () async {
      final c = await _makeContainer(
        onRun: (req, abort) => StreamController<AgentEvent>().stream,
      );
      final drafts = c.read(draftImagesProvider.notifier);
      drafts.add([PickedImage('a', Uint8List.fromList([1, 2, 3]))]);
      expect(() => drafts.removeAt(-1), returnsNormally);
      expect(() => drafts.removeAt(99), returnsNormally);
      expect(c.read(draftImagesProvider).length, 1);

      final ctl = c.read(assistantProvider.notifier);
      unawaited(ctl.send('占住运行态'));
      await _pumpMicrotasks();

      // 队列最多收 kMaxQueuedAsks 条
      for (var i = 0; i < kMaxQueuedAsks + 5; i++) {
        unawaited(ctl.submit('排队 $i'));
      }
      expect(c.read(assistantProvider).queue.length, kMaxQueuedAsks);

      // 归档清掉原队列后，测试排队附图张数上限 kMaxQueuedImages
      ctl.archiveCurrent();
      unawaited(ctl.send('再次占住运行态'));
      await _pumpMicrotasks();
      final tiny = Uint8List.fromList([1, 2, 3, 4]);
      for (var i = 0; i < 6; i++) {
        unawaited(ctl.submit('图 $i', images: [tiny, tiny, tiny, tiny]));
      }
      final queuedImages = c
          .read(assistantProvider)
          .queue
          .fold<int>(0, (n, q) => n + q.images.length);
      expect(queuedImages, kMaxQueuedImages);
    });

    testWidgets('ProposalActions: V5 8 角色导入 V4.5 弹出截断提示，且价格胶囊随创作页实时更新', (
      tester,
    ) async {
      final stores = AppStores.ephemeral();
      final draw8 = DrawProposal(
        positive: '8girls',
        characters: [
          for (var i = 1; i <= 8; i++)
            AgentCharacter(name: 'C$i', positive: 'char$i'),
        ],
      );
      final msg = AssistantMsg(
        id: 'm1',
        role: MsgRole.ai,
        text: '8 角色提案',
        at: 1,
        draw: draw8,
      );
      stores.assistant.initialCurrent = [
        const AssistantMsg(id: 'u1', role: MsgRole.user, text: '8人', at: 0),
        msg,
      ];
      final c = _makeWidgetContainer(
        stores: stores,
        anlas: (
          anlas: 1000,
          fixedAnlas: 1000,
          purchasedAnlas: 0,
          isOpus: true,
          tier: 3,
          usage: null,
        ),
      );
      // 初始为 Opus 免费尺寸 832x1216, 28 步 -> 0 点
      c.read(generateProvider.notifier).setModel('NAI 4.5 Full');
      c.read(generateProvider.notifier).setSize(832, 1216);

      await tester.pumpWidget(
        _wrapApp(
          c,
          Scaffold(
            body: Center(
              child: Consumer(
                builder: (context, ref, _) {
                  final cur = ref.watch(assistantProvider).msgs.last;
                  return ProposalActions(msg: cur);
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('免费'), findsOneWidget);

      // 创作页改为付费大图 -> 价格胶囊立即实时更新（不再停在「免费」）
      c.read(generateProvider.notifier).setSize(1600, 1600);
      await tester.pumpAndSettle();
      expect(find.text('免费'), findsNothing);

      // 点导入 -> 8 角色导入 V4.5 截断为 6 个并弹提示
      await tester.tap(find.text('导入'));
      await tester.pumpAndSettle();
      expect(c.read(generateProvider).characters.length, 6);
      expect(find.text('当前模型最多支持 6 个角色，已截断 2 个'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('AssistantPage AnimatedSwitcher 300ms 内快速切回新对话与列表不抛 StateError', (
      tester,
    ) async {
      final stores = AppStores.ephemeral();
      stores.assistant.initialCurrent = const [
        AssistantMsg(id: 'u1', role: MsgRole.user, text: '第一句', at: 1),
        AssistantMsg(id: 'a1', role: MsgRole.ai, text: '回复一', at: 2),
      ];
      final c = _makeWidgetContainer(
        stores: stores,
        onRun: (req, abort) =>
            Stream.value(const AgentDone(AgentResult(replyText: '新回复'))),
      );

      await tester.pumpWidget(
        _wrapApp(c, const Scaffold(body: AssistantPage())),
      );
      await tester.pumpAndSettle();

      // 列表 -> 空对话（启动 300ms 过渡，旧列表仍在树中淡出）
      c.read(assistantProvider.notifier).archiveCurrent();
      await tester.pump(const Duration(milliseconds: 50));

      // 50ms 内立刻重新切回列表并触发滚动，不应触发 ScrollController 多位置 StateError
      unawaited(c.read(assistantProvider.notifier).submit('快速切回列表'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('快速切回列表'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('InlineImages 在 maxW == 0 约束下不触发 ResizeImage 断言', (
      tester,
    ) async {
      final stores = AppStores.ephemeral();
      const msg = AssistantMsg(
        id: 'm_img',
        role: MsgRole.ai,
        text: '',
        at: 1,
        imageGen: ImageGenSpec(prompt: 'cat'),
        imageModel: 'custom:ep1/img',
      );
      stores.assistant.initialCurrent = const [msg];
      final c = _makeWidgetContainer(
        stores: stores,
        endpoints: [_chatEp(imageModels: const ['img'])],
        httpClientFactory: _BlockingHttpClient.new,
      );
      unawaited(c.read(assistantProvider.notifier).generateImage('m_img'));

      await tester.pumpWidget(
        _wrapApp(
          c,
          const Scaffold(
            body: SizedBox(width: 0, child: InlineImages(msg: msg)),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
      c.read(assistantProvider.notifier).archiveCurrent();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('RulesPresetDetailPage 全文编辑连点保存不触发双 Navigator.pop', (
      tester,
    ) async {
      const preset = RulesPreset(
        id: 'p1',
        name: '测试预设',
        author: 'tester',
        models: {RulesFamily.nai45},
        rules: [PresetRule(name: 'role', content: 'hello rule')],
      );
      final c = _makeWidgetContainer(
        rulesLibrary: const RulesLibrary(presets: [preset]),
      );

      await tester.pumpWidget(
        _wrapApp(
          c,
          Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const RulesPresetDetailPage(presetId: 'p1'),
                  ),
                ),
                child: const Text('OPEN'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('OPEN'));
      await tester.pumpAndSettle();
      expect(find.byType(RulesPresetDetailPage), findsOneWidget);

      // 打开全文编辑
      await tester.tap(find.byIcon(Icons.notes));
      await tester.pumpAndSettle();

      // 连续快速双击保存图标（后台 isolate 解码期间第二次点击被 _saving 拦截）
      final saveBtn = find.byIcon(Icons.check);
      expect(saveBtn, findsOneWidget);
      await tester.tap(saveBtn);
      await tester.tap(saveBtn, warnIfMissed: false);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pumpAndSettle();

      // 只弹出全文编辑页，仍停留在 RulesPresetDetailPage，没有把父页面一起 pop 掉
      expect(find.byType(RulesPresetDetailPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
