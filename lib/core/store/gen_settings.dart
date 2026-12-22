import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_stores.dart';
import 'prefs_store.dart';

/// 生成设置(持久化)。
/// [retryOn429]:被限流(HTTP 429)时自动重试当张,默认开;
/// 固定间隔 [retryDelaySecs] 秒(0 = 立即),最多 [retryCount] 次。
/// [genNotify]:生成进度前台通知(可上灵动岛/状态栏胶囊),默认开。
/// [streamGen]:直连流式生成(逐步预览),默认开;关了改走一次性端点。
/// [notifyPrimed]:首启的通知说明页是否已过(过了就不再挡在进主界面之前)。
/// [keepWebp]:成图保持 NAI 的无损 WebP(默认 false = 存 PNG)。
/// [promptSections]:是否启用主提示词分区功能,默认开。
class GenSettings {
  const GenSettings({
    this.retryOn429 = true,
    this.retryDelaySecs = 1,
    this.retryCount = 3,
    this.genNotify = true,
    this.notifyPrimed = false,
    this.streamGen = true,
    this.keepWebp = false,
    this.promptSections = true,
  });

  final bool retryOn429;
  final int retryDelaySecs;
  final int retryCount;
  final bool genNotify;
  final bool notifyPrimed;

  /// 直连出图走流式端点(`/ai/generate-image-stream`):边采样边回帧,画布上
  /// 能看着图一步步长出来。关了改走一次性的 `/ai/generate-image` —— 出图前
  /// 没有逐步预览,只有一根不确定进度条,画完一次性回整张。
  ///
  /// 会想关它的只有一种情况:用了第三方接口(见 `NaiKey.endpoint`),而对面
  /// 只实现了非流式那个端点。官方接口两个都在,没必要关。
  ///
  /// Bot 线不看这个:那条的进度来自后端 WS,与 NAI 的流式端点无关。
  final bool streamGen;

  /// 成图保持图片格式:true = 存 NAI 给的无损 WebP(体积约小三成),false = 存 PNG。
  /// 直连按它填 `image_format`;bot 线后端始终发 WebP,false 时在本地还原成 PNG
  /// (见 bot_stream)。像素、alpha 隐写和参数两种格式一样;保存 / 分享时按「保存格式」出。
  final bool keepWebp;

  /// 主提示词分区功能的总开关;关闭后所有入口均直接读写单一主提示词。
  final bool promptSections;

  GenSettings copyWith({
    bool? retryOn429,
    int? retryDelaySecs,
    int? retryCount,
    bool? genNotify,
    bool? notifyPrimed,
    bool? streamGen,
    bool? keepWebp,
    bool? promptSections,
  }) => GenSettings(
    retryOn429: retryOn429 ?? this.retryOn429,
    retryDelaySecs: retryDelaySecs ?? this.retryDelaySecs,
    retryCount: retryCount ?? this.retryCount,
    genNotify: genNotify ?? this.genNotify,
    notifyPrimed: notifyPrimed ?? this.notifyPrimed,
    streamGen: streamGen ?? this.streamGen,
    keepWebp: keepWebp ?? this.keepWebp,
    promptSections: promptSections ?? this.promptSections,
  );

  static int _intIn(Object? v, int fallback, int min, int max) {
    final n = v is num ? v.toInt() : fallback;
    return n.clamp(min, max);
  }

  factory GenSettings.fromJson(Map<String, dynamic> j) => GenSettings(
    retryOn429: j['retryOn429'] is bool ? j['retryOn429'] as bool : true,
    retryDelaySecs: _intIn(j['retryDelaySecs'], 1, 0, 600),
    retryCount: _intIn(j['retryCount'], 3, 1, 99),
    genNotify: j['genNotify'] is bool ? j['genNotify'] as bool : true,
    notifyPrimed: j['notifyPrimed'] == true,
    streamGen: j['streamGen'] is bool ? j['streamGen'] as bool : true,
    keepWebp: j['keepWebp'] == true,
    promptSections: j['promptSections'] is bool
        ? j['promptSections'] as bool
        : true,
  );

  Map<String, dynamic> toJson() => {
    'retryOn429': retryOn429,
    'retryDelaySecs': retryDelaySecs,
    'retryCount': retryCount,
    'genNotify': genNotify,
    'notifyPrimed': notifyPrimed,
    'streamGen': streamGen,
    'keepWebp': keepWebp,
    'promptSections': promptSections,
  };

  @override
  bool operator ==(Object other) =>
      other is GenSettings &&
      other.retryOn429 == retryOn429 &&
      other.retryDelaySecs == retryDelaySecs &&
      other.retryCount == retryCount &&
      other.genNotify == genNotify &&
      other.notifyPrimed == notifyPrimed &&
      other.streamGen == streamGen &&
      other.keepWebp == keepWebp &&
      other.promptSections == promptSections;

  @override
  int get hashCode => Object.hash(
    retryOn429,
    retryDelaySecs,
    retryCount,
    genNotify,
    notifyPrimed,
    streamGen,
    keepWebp,
    promptSections,
  );
}

const _key = 'gen_settings';

/// 首启引导走完过没有 —— 同步读内存态,给 ProviderScope 建立之前的启动检查用
/// (见 `CredentialStore`)。解析口径与 [GenSettingsNotifier.build] 一致。
bool notifyPrimedIn(PrefsStore prefs) {
  try {
    final raw = prefs.get(_key);
    if (raw == null || raw.isEmpty) return false;
    return GenSettings.fromJson(
      jsonDecode(raw) as Map<String, dynamic>,
    ).notifyPrimed;
  } catch (_) {
    return false;
  }
}

final genSettingsProvider =
    AsyncNotifierProvider<GenSettingsNotifier, GenSettings>(
      GenSettingsNotifier.new,
    );

/// 主提示词分区功能是否启用(缺省为开)。
final promptSectionsEnabledProvider = Provider<bool>(
  (ref) => ref.watch(
    genSettingsProvider.select((a) => a.value?.promptSections ?? true),
  ),
);

class GenSettingsNotifier extends AsyncNotifier<GenSettings> {
  @override
  Future<GenSettings> build() async {
    try {
      final raw = await ref.read(prefsStoreProvider).read(key: _key);
      if (raw == null || raw.isEmpty) return const GenSettings();
      return GenSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const GenSettings();
    }
  }

  /// 先改状态(立即生效),再尽力持久化。
  Future<void> patch(GenSettings Function(GenSettings) change) async {
    final next = change(state.value ?? const GenSettings());
    state = AsyncData(next);
    try {
      await ref
          .read(prefsStoreProvider)
          .write(key: _key, value: jsonEncode(next.toJson()));
    } catch (_) {}
  }
}
