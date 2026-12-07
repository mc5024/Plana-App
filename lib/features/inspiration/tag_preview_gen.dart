import 'dart:async' show unawaited;
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/auth_mode.dart';
import '../../core/auth/bot_session_store.dart';
import '../../core/net/anlas_provider.dart';
import '../../core/net/backend_client.dart';
import '../../core/net/backend_config.dart';
import '../../core/net/bot_socket.dart';
import '../../core/net/bot_stream.dart';
import '../../core/net/nai_client.dart';
import '../../core/net/nai_gate.dart';
import '../../core/store/app_stores.dart';
import '../../core/store/gen_settings.dart';
import '../generate/bot_request.dart';
import '../generate/cost.dart';
import '../generate/models.dart';
import '../generate/nai_request.dart';
import '../stats/key_ledger.dart';
import 'tag_models.dart';
import '../../l10n/l10n.dart';

/// 编辑器预览图生成:参数与提示词模板逐字对齐 web(useOCManager
/// generatePreviewBase64 / useArtistManager buildPreviewPrompts)。
/// GenParams 默认值即 web 预览参数(4.5 Full · 28 步 · CFG5 · Euler A ·
/// karras),仅覆盖宽高与正负向;按接入方式走直连流式或 bot 任务。

const _kCommonPositive =
    'best quality, amazing quality, very aesthetic, absurdres, very aesthetic, '
    'masterpiece, no text';

/// 角色预览的固定画风前缀(web fixedPrompt)。
const _kOcStylePrefix =
    '2::1girl, solo::, 0.6::artist:shano hiyori::, 1.2::artist:min (120716) ::, '
    '0.6::artist:momoco ::, 0.6::artist:Akakura::, 1::artist:miv4t ::,'
    '::artist:aramedraw,artist:kouyafu,0.5::artist:fujiyama,'
    '::artist:motimoti067,0.8::artist:ham_melon_(iloha_24),'
    '::0.7::artist:onineko::,artist:ouchi_kaeru,0.95::artist:syagamu,'
    '::artist:konya_karasue,artist:luozhou pile,0.6::artist:hagimorijia,:: '
    '0.6::artist:yumenouchi_chiharu,1.02::artist:huang_gua,:: '
    '-2::artist collaboration,noise,film grain::, year 2024, year 2025, '
    '-0.45::flat color::, 1.3::white background,full body,stand::';

const _kOcNegative =
    '2::little dolls, extra characters,extra fingers,logo,watermark,signature,'
    'artist collaboration,deformed,what::,lowres, artistic error, film grain, '
    'scan artifacts, worst quality, bad quality, jpeg artifacts, '
    'very displeasing, chromatic aberration, dithering, halftone, screentone, '
    'multiple views, logo, too many watermarks, negative space, blank page, '
    '0.5::monochrome, blue tint, cyan tint, desaturated, cold color::';

const _kArtistNegative =
    '2::little dolls, extra characters,extra fingers,logo,watermark,signature,'
    'artist collaboration,deformed,what::, lowres, artistic error, film grain, '
    'scan artifacts, worst quality, bad quality, jpeg artifacts, '
    'very displeasing, chromatic aberration, dithering, halftone, screentone, '
    'multiple views, logo, too many watermarks, negative space, blank page, 1';

/// 画师串四张预览的随机语法模板(氛围/场景服饰/色彩情绪/构图盲测)。
List<String> artistPreviewPrompts(String artistString) => [
  '$artistString, -2::artist collaboration::, '
      '1.3::The atmosphere of ||winter|autumn|summer|spring||::, '
      '||day|night|star night|golden hour|sunset||, lively atmosphere, '
      '||cowboy shot|upper body||, 1girl, solo, $_kCommonPositive',
  '$artistString, -2::artist collaboration::, '
      '||outdoors, nature|indoors, room|city street|fantasy ruins||, '
      '||casual wear|school uniform|fantasy clothing|elegant dress||, '
      '||standing|sitting|dynamic pose||, full body, 1girl, solo, '
      '$_kCommonPositive',
  '$artistString, -2::artist collaboration::, '
      '||vibrant colors|pastel colors|dark moody colors|monochrome||, '
      '||smile|expressionless|crying|angry||, '
      '||looking at viewer|looking away||, close-up, portrait, 1girl, solo, '
      '$_kCommonPositive',
  '$artistString, -2::artist collaboration::, '
      '||scenery, no humans, wide angle|2girls, interacting, cowboy shot|'
      '1boy, solo, upper body|1girl, solo, extreme dynamic angle||, '
      '||highly detailed background|simple background||, $_kCommonPositive',
];

/// 生成一张预览。[slot] 对画师串选模板(0-3);角色恒用固定前缀 + 条目正向。
/// 失败抛异常(message 可直接展示)。
Future<Uint8List> generateTagPreview(
  WidgetRef ref, {
  required TagCategory cat,
  required String positive,
  required int slot,
  void Function(int step, int total)? onStep,
}) async {
  final p = positive.trim();
  final (int w, int h, String prompt, String negative) = switch (cat) {
    TagCategory.character => (832, 1216, '$_kOcStylePrefix, $p', _kOcNegative),
    TagCategory.artist => (
      1216,
      832,
      artistPreviewPrompts(p)[slot % 4],
      _kArtistNegative,
    ),
    _ => throw StateError(l10nNow.noPreviewForCat),
  };

  final s = GenerateState.initial().copyWith(
    prompt: prompt,
    negativePrompt: negative,
    params: const GenParams().copyWith(width: w, height: h),
  );

  final anlasNotifier = ref.read(anlasProvider.notifier);

  if (ref.read(authModeProvider).value == AuthMode.bot) {
    final session = ref.read(botSessionProvider).value;
    if (session == null) throw BackendException('暂未开放');
    final base = await ref.read(backendBaseProvider.future);
    if (base.isEmpty) throw BackendException('未配置后端地址');
    BotSocket.instance.warm(base, session.sessionId);
    final client = ref.read(backendClientProvider);
    final params = buildBotParams(
      s,
      seed: Random().nextInt(1 << 31),
      presetId: 'none',
    );
    final sub = await client.botGenerate(
      sessionId: session.sessionId,
      params: params,
    );
    if (!sub.success || sub.taskId == null) {
      throw BackendException(sub.message.isEmpty ? '任务提交失败' : sub.message);
    }
    // 预览恒是单张:上面那份 params 是现搭的(`const GenParams()`),
    // batchCount 就是默认的 1,不会继承创作页里选的张数。
    final out = await streamBotTask(
      baseUrl: base,
      sessionId: session.sessionId,
      taskId: sub.taskId!,
      client: client,
      onProgress: (step, total, _, _) => onStep?.call(step, total),
    );
    try {
      unawaited(anlasNotifier.refresh().catchError((_) {}));
    } catch (_) {}
    return out.first;
  }

  KeyLedgerStore? ledger;
  try {
    ledger = ref.read(appStoresProvider).ledger;
  } catch (_) {}

  final isOpus = ref.read(anlasProvider).asData?.value?.isOpus ?? false;
  final v5Charged = ref.read(v5ChargedProvider);
  final cost = estimateCost(s, isOpus: isOpus, v5Charged: v5Charged);

  final streaming = ref.read(genSettingsProvider).value?.streamGen ?? true;
  final last = await ref.read(naiGateProvider).run(paid: cost > 0, (
    token,
    base,
  ) async {
    if (token == null || token.isEmpty) {
      throw NaiException(l10nNow.setTokenFirst);
    }
    // 打哪台机器跟着闸门给的那把 Key 走。
    final client = ref.read(naiClientProvider(base));
    final built = buildNaiPayload(
      s,
      presetId: 'none',
      thirdParty: base.isNotEmpty,
      vibes: const [],
      img2img: null,
      charRefs: const [],
    );
    if (!streaming) {
      return client.generateImage(token: token, body: built.body);
    }
    Uint8List? got;
    await for (final f in client.generateImageStream(
      token: token,
      body: built.body,
    )) {
      got = f.bytes;
      onStep?.call(f.isFinal ? s.params.steps : (f.step ?? 0), s.params.steps);
      if (f.isFinal) break;
    }
    return got;
  });
  if (last == null) throw NaiException(l10nNow.noImageData);
  try {
    ledger?.recordGen(
      pts: cost,
      width: w,
      height: h,
      steps: s.params.naiSteps,
      model: s.params.model,
      v5: isNai5Model(s.params.model),
    );
  } catch (_) {}
  try {
    unawaited(anlasNotifier.refresh().catchError((_) {}));
  } catch (_) {}
  return last;
}
