import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ui/app_modals.dart';
import '../../core/auth/auth_mode.dart';
import '../../core/auth/bot_session_store.dart';
import '../../core/net/backend_client.dart';
import '../../core/net/remote_image.dart';
import '../../core/theme/app_skin.dart';
import '../../core/theme/app_theme.dart';
import '../../core/util/image_ops.dart';
import '../../core/util/image_pick.dart';
import '../../core/util/image_scramble.dart';
import '../../core/util/prompt_convert.dart' show convertSdToNai;
import '../char_library/char_library.dart';
import '../generate/auto_text.dart';
import '../generate/canvas_state.dart';
import '../generate/char_position.dart';
import '../generate/gen_modules.dart';
import '../generate/generate_state.dart';
import '../generate/models.dart';
import '../generate/nai_request.dart' show naiModelId;
import '../generate/prompt_presets.dart';
import '../generate/prompt_sections.dart' show joinSections;
import '../generate/section_layout.dart';
import '../generate/widgets/common.dart';
import '../lora/lora_install_queue.dart';
import '../shell/shell_state.dart';
import '../vibe_library/naiv4vibe_codec.dart' show kModelToEncodingKey;
import '../vibe_library/vibe_library.dart';
import 'image_metadata.dart';
import 'import_category.dart';
import 'import_prefs.dart';
import 'metadata_detail_page.dart';
import '../../core/util/haptics.dart';
import '../../l10n/l10n.dart';
import '../../core/ui/expressive/loading_indicator.dart';

/// 后台 isolate 算图片内容哈希。
String _sha256Hex(Uint8List bytes) => sha256.convert(bytes).toString();

/// metadata sampler API id → 本机展示名(对齐 models.dart `samplers`)。
const _samplerIdToDisplay = <String, String>{
  'k_euler_ancestral': 'Euler Ancestral',
  'k_euler': 'Euler',
  'k_dpmpp_2s_ancestral': 'DPM++ 2S A',
  'k_dpmpp_2m_sde': 'DPM++ 2M SDE',
  'k_dpmpp_2m': 'DPM++ 2M',
  'k_dpmpp_sde': 'DPM++ SDE',
};

bool _samplerSupported(String? id) =>
    id != null && _samplerIdToDisplay.containsKey(id);
bool _noiseSupported(String? n) => n != null && noiseSchedules.contains(n);

/// 来源名 → 本机模型展示名(v3 无对应,返回 null 保持当前不变;对齐 web 移动端)。
/// V5 那档不能按字面找 Curated —— 它的 source 串里根本不写档次,判据见
/// [naiSourceIsV5Full]。
String? _modelFromSource(String source) {
  final s = source.toLowerCase();
  if (s.contains('v5')) {
    if (naiSourceIsV5Medium(source)) return 'NAI 5.0 Full Medium';
    return naiSourceIsV5Full(source) ? 'NAI 5.0 Full' : 'NAI 5.0 Curated';
  }
  if (s.contains('v4.5 curated')) return 'NAI 4.5 Curated';
  if (s.contains('v4.5')) return 'NAI 4.5 Full';
  if (s.contains('v4 curated')) return 'NAI 4.0 Curated';
  if (s.contains('v4')) return 'NAI 4.0 Full';
  return null;
}

Uint8List? _tryB64(String s) {
  try {
    return base64.decode(s);
  } catch (_) {
    return null;
  }
}

/// 元数据角色 centers(0~1 坐标)→ `position`(无坐标返回 null=AUTO)。
/// 恰好落 5×5 格心 → 网格 id('A1'..'E5',V4/V4.5 干净往返);否则保留精确自由
/// 坐标串(V5 自由坐标不吸附丢位置)。统一走 [positionOfCenter]。
String? gridPosOfCenter(double? x, double? y) => positionOfCenter(x, y);

/// 这张图每个角色的站位。坐标**照实读** —— 它们到底算不算数,由整张图的
/// `use_coords` 说了算(见 [ImageMetadata.useCoords]),不是靠坐标反推。
List<String?> importPositions(List<CharacterMeta> chars) => [
  for (final c in chars) positionOfCenter(c.centerX, c.centerY),
];

/// 创作页吸底栏「导入图片」入口:选图 → 推入全屏导入面板。
Future<void> openImportPanel(BuildContext context) async {
  final file = await pickImageFile(context);
  if (file == null || !context.mounted) return;
  unawaited(
    Navigator.of(context).push(
      sharedAxisRoute(
        ImportImagePanel(
          bytes: file.bytes,
          fileName: file.name,
          displayName: file.baseName,
        ),
      ),
    ),
  );
}

/// 导入图片面板(全屏)。3a 导入主页:解析元数据、逐项勾选导入到生成页,
/// 或把整张图「用作」图生图 / 风格 / 角色参考 / 反推。无元数据时退化为纯「用作」。
class ImportImagePanel extends ConsumerStatefulWidget {
  const ImportImagePanel({
    super.key,
    required this.bytes,
    required this.fileName,
    required this.displayName,
  });

  final Uint8List bytes;
  final String fileName;
  final String displayName;

  @override
  ConsumerState<ImportImagePanel> createState() => _ImportImagePanelState();
}

class _ImportImagePanelState extends ConsumerState<ImportImagePanel> {
  bool _loading = true;
  ImageMetadata? _meta;
  late Uint8List _imageBytes;
  bool _descrambling = false;
  bool _descrambled = false;

  /// 上一次导入用过的偏好([_parse] 里取到,[_initSelections] 据此还原)。
  /// 取不到就是默认值 —— 与加这个功能之前的行为逐项一致。
  ImportPrefs _prefs = const ImportPrefs();

  /// 导入目标的模型类别(= 当前出图模型的类别,面板内可切换)。
  /// null 表示还没读到(build 时按当前模型补上)。
  ModelCategory? _target;

  // 提示词
  bool _useNegative = false;

  /// 把 a1111 权重语法转成 NAI 方言。只在「源是 a1111、目标是 NovelAI」时有意义。
  bool _convertPrompt = true;

  /// 提示词预设:true = 档位切成这张图用的那一档,false = 档位不动。
  /// 认出预设时两种都会把那段预设文本从提示词里删掉。
  bool _presetImport = true;

  /// 预设卡的详情(会被删掉的那段文本 + 说明),每次打开面板都收起。
  bool _presetExpanded = false;

  bool _promptAppend = false; // false=完全覆盖,true=新建分区

  // 正向按分区逐行列出(图里存的分区拼出来对得上时;否则只有一行主体)
  List<PromptSection>? _layout;
  final Set<int> _secOff = {}; // 取消勾选的行
  bool _secExpanded = true;

  // 角色
  final Set<int> _charChecked = {};
  bool _charExpanded = true;
  bool _charAppend = false; // false=完全覆盖,true=额外添加

  // Vibe
  final Set<int> _vibeChecked = {};
  List<Uint8List?> _vibeBytes = const [];
  bool _vibeExpanded = true;
  bool _vibeAppend = false;

  // 生成设置
  bool _settingsExpanded = true;
  bool _useModel = false;
  bool _useRes = false;
  bool _useSteps = false;
  bool _useCfg = false;
  bool _useCfgRescale = false;
  bool _useVariety = false;
  bool _useSampler = false;
  bool _useScheduler = false;
  bool _useSeed = false;

  // AI 反推结果模式:非空时面板只显示一条正向提示词(内容=反推标签)。
  String? _reverseTags;
  bool _useReverse = true;

  /// 已展开全文的提示词行(按标题键)。默认全收起 —— 面板要先让人一眼看全
  /// 有哪些可导入项,长提示词铺开会把下面的角色/Vibe/参数全顶出屏幕。
  final _expandedRows = <String>{};

  /// 图片体积文案(顶卡与详情页共用)。
  String get _sizeText {
    final b = _imageBytes.length;
    if (b >= 1024 * 1024) return '${(b / (1024 * 1024)).toStringAsFixed(2)} MB';
    if (b >= 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    return '$b B';
  }

  @override
  void initState() {
    super.initState();
    _imageBytes = widget.bytes;
    _parse();
  }

  Future<void> _parse() async {
    final m = await extractImageMetadata(_imageBytes);
    // 偏好要在 _initSelections 之前到手,否则还原不上。读失败(首次/文件坏)
    // 走默认值,不影响解析出来的元数据。
    try {
      _prefs = await ref.read(importPrefsProvider.future);
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _meta = m;
      _loading = false;
      _target ??= categoryOfModel(ref.read(generateProvider).params.model);
      // 反推页也用,没有元数据也要还原
      _promptAppend = _prefs.promptAppend;
      if (m != null) _initSelections(m);
    });
    if (m != null && m.loras.isNotEmpty) unawaited(_resolveLoras(m));
  }

  /// 使用 PNGPKG 默认的黄金分割偏移（62%）解混淆，并在当前页重新解析。
  Future<void> _descramble() async {
    if (_descrambling || _descrambled) return;
    setState(() => _descrambling = true);
    try {
      final (width, height) = await decodeImageSize(_imageBytes);
      final restored = await transformPngPkgImage(
        _imageBytes,
        offset: pngPkgOffsetForPercent(width * height, 62),
        decrypt: true,
      );
      final meta = await extractImageMetadata(restored);
      if (!mounted) return;
      setState(() {
        _imageBytes = restored;
        _meta = meta;
        _descrambled = true;
        _reverseTags = null;
        _expandedRows.clear();
        _resetSelections();
        if (meta != null) _initSelections(meta);
      });
      if (meta != null && meta.loras.isNotEmpty) {
        unawaited(_resolveLoras(meta));
      }
      hintSnack(context, '已按默认 62% 偏移解混淆', icon: Icons.lock_open_outlined);
    } catch (_) {
      if (mounted) hintSnack(context, '解混淆失败', icon: Icons.error_outline);
    } finally {
      if (mounted) setState(() => _descrambling = false);
    }
  }

  void _resetSelections() {
    // 正向按分区逐行勾选:丢掉旧图的分区布局,勾选态由 [_initSelections] 重建
    _layout = null;
    _secOff.clear();
    _useNegative = false;
    _charChecked.clear();
    _vibeChecked.clear();
    _vibeBytes = const [];
    _loraChecked.clear();
    _loraHits = const [];
    _resolvingLoras = false;
    _useModel = false;
    _useRes = false;
    _useSteps = false;
    _useCfg = false;
    _useCfgRescale = false;
    _useVariety = false;
    _useSampler = false;
    _useScheduler = false;
    _useSeed = false;
  }

  // ---- LoRA 认领(元数据 → 本地库 / Civitai / 找不到) ----

  /// 认领结果,与 `_meta!.loras` 同下标一一对应。
  List<LoraResolveResult?> _loraHits = const [];
  bool _resolvingLoras = false;

  /// LoRA 区展开态(与 Vibe/生成设置同款折叠)。
  bool _loraExpanded = true;

  /// 完全覆盖(换成这一份)/ 额外添加(并进已挂的)。语义同角色、Vibe。
  bool _loraAppend = false;

  /// 勾了要挂载的行下标。库里有的和 Civitai 上有的默认都勾上(可取消)。
  final _loraChecked = <int>{};

  Future<void> _resolveLoras(ImageMetadata m) async {
    setState(() {
      _resolvingLoras = true;
      _loraHits = List.filled(m.loras.length, null);
    });
    try {
      final hits = await ref
          .read(backendClientProvider)
          .resolveLoras(
            sessionId: (await ref.read(botSessionProvider.future))?.sessionId,
            items: [
              for (final l in m.loras)
                (
                  name: l.name,
                  hash: l.hash ?? '',
                  weight: l.weight,
                  clipWeight: l.clipWeight,
                ),
            ],
          );
      if (!mounted) return;
      setState(() {
        _loraHits = [
          for (var i = 0; i < m.loras.length; i++)
            i < hits.length ? hits[i] : null,
        ];
        // 认领到的默认勾上 —— 点「导入」就是要这一份。
        // Civitai 上有的一并勾:导入后先占位挂着、后台下载,不在这页做决策。
        // 上次整区清空过就不预勾(见 [ImportPrefs.loraImport])。
        _loraChecked.clear();
        if (_prefs.loraImport) {
          _loraChecked.addAll([
            for (var i = 0; i < _loraHits.length; i++)
              if (_loraHits[i]?.isLocal == true ||
                  _loraHits[i]?.isCivitai == true)
                i,
          ]);
        }
      });
    } catch (_) {
      // 认领失败不影响其它导入项,LoRA 区退回纯展示
    } finally {
      if (mounted) setState(() => _resolvingLoras = false);
    }
  }

  /// 认领结果 → 可挂载条目。权重/CLIP 权重按元数据带回;触发词已经在导入的
  /// 提示词里了,不再重复拼(挂载项只带库里的全量清单供 UI 勾选)。
  ActiveLora _activeLoraOf(LoraResolveResult h) => ActiveLora(
    name: h.item!.name,
    displayName: h.item!.displayName,
    weight: h.weight ?? h.item!.recommendedWeight,
    clipWeight: h.clipWeight,
    hasTe: h.item!.hasTe,
    triggerWords: h.item!.triggerWords,
    previewUrl: h.item!.previewUrl,
    type: h.item!.type,
  );

  /// 机房还没有的:入队后台下载 + 生成一条占位条目先挂上。
  /// 导入这一步不再问「要不要下载」——用户导的就是这张图的那份配置。
  /// 机房直拉慢则数分钟,队列跑在 provider 上,退出本页也继续;装好后就地转正。
  ActiveLora? _pendingLoraOf(LoraResolveResult h) {
    final vid = h.civitaiVersionId;
    if (vid == null) return null;
    final label = h.civitaiName.isNotEmpty ? h.civitaiName : h.name;
    ref
        .read(loraInstallQueueProvider.notifier)
        .enqueue(
          versionId: vid,
          name: label,
          // 跟着当前模型的底模走:k2 的 LoRA 装进 anima 库等于白装
          // (krea 侧的列表里根本看不到它)
          base: _loraBase,
          weight: h.weight,
          clipWeight: h.clipWeight,
        );
    return ActiveLora(
      name: pendingLoraKey(vid),
      displayName: label,
      weight: h.weight ?? h.civitaiRecommendedWeight,
      clipWeight: h.clipWeight,
      triggerWords: h.civitaiTriggerWords,
      previewUrl: h.civitaiPreviewUrl,
      type: h.civitaiType,
      pending: LoraPending(versionId: vid),
    );
  }

  // ---- 类别路由 ----

  ModelCategory get _targetCategory =>
      _target ?? categoryOfModel(ref.read(generateProvider).params.model);

  /// 这张图最匹配哪个类别(用于「切换到 xx 模型」);认不出的 ComfyUI 图为 null。
  ModelCategory? get _imageCategory => categoryOfImage(_meta);

  /// 图用的是我们支持的哪个 ComfyUI 模型;认不出 = null(不影响参数导入)。
  ModelCategory? get _imageModel => comfyModelOfImage(_meta);

  /// 跨**家族**(NAI ↔ ComfyUI,含「图两套都不沾」如 SD/A1111):只放行提示词。
  /// 同家族内模型对不上不算跨类别 —— 那种情况逐项判断,见 [_settingItems]。
  bool get _crossCategory => isCrossCategory(_meta, _targetCategory);

  bool get _inNai => !_crossCategory && _targetCategory == ModelCategory.nai;

  /// 落在两条 Modal 渠道(anima / krea)之一 —— 参数按**当前模型**那套落地。
  bool get _inModal => !_crossCategory && !_inNai;

  /// LoRA 库跟当前模型走(两边编号互不通用)。
  String get _loraBase =>
      _targetCategory == ModelCategory.krea ? 'krea' : 'anima';

  /// LoRA 区是否放行。**底模对不上时整块不出现** —— 这是「不支持就屏蔽」里最实的
  /// 一条:k2 的 LoRA 挂到 anima 上 ComfyUI 不报错、只是静默无效,导进来纯属误导。
  /// 认不出模型的第三方 ComfyUI 图放行:那多半是 Civitai 上的 LoRA,装进当前库能用。
  bool get _inLora =>
      _inModal && (_imageModel == null || _imageModel == _targetCategory);

  /// 只在「源是 a1111 语法、目标是 NovelAI」时给转换开关,别的情况转了也白转。
  bool get _showConvert => needsPromptConversion(_meta, _targetCategory);

  /// 提示词落地前的统一预处理:需要时把 a1111 权重语法转成 NAI 方言 ——
  /// 编辑器里存的始终是 NAI 语法,发 Anima 时由服务端翻回 ComfyUI 语法。
  String _prep(String s) =>
      _convertPrompt && _showConvert ? convertSdToNai(s) : s;

  /// 正向提示词的预处理,额外剥掉 autoText 自动加的 `teXt:` 块。
  /// 那段是发送时加在最外层的,不剥的话再导回来,输入框里会挂着一段用户
  /// 没写过的内容(剥不干净时 stripAutoText 会原样返回,不会误伤手写的)。
  String _preparedPositive(ImageMetadata m) => stripAutoText(
    _prep(m.prompt),
    characters: [
      for (final c in m.characters)
        AutoTextChar(
          prompt: c.prompt,
          center: c.centerX != null && c.centerY != null
              ? (x: c.centerX!, y: c.centerY!)
              : null,
        ),
    ],
    useCoords: m.characters.isNotEmpty,
  );

  ({
    ImageMetadata meta,
    bool convert,
    ModelCategory target,
    List<PromptPreset> presets,
    ({PromptPreset preset, String positive, String negative})? result,
  })?
  _presetMatchCache;

  /// 认出这张图用的是哪条预设 —— 面板文案与导入落地共用同一次计算。
  ///
  /// **两边的证据都吃**,哪怕用户只勾了一边导入:少一半信息就认不准。
  ({PromptPreset preset, String positive, String negative})? get _presetMatch {
    final m = _meta;
    if (m == null || !m.isNovelAI) return null;
    final presets = ref.read(promptPresetsProvider).value?.presets;
    if (presets == null) return null;
    final target = _targetCategory;
    final cached = _presetMatchCache;
    if (cached != null &&
        identical(cached.meta, m) &&
        cached.convert == _convertPrompt &&
        cached.target == target &&
        identical(cached.presets, presets)) {
      return cached.result;
    }
    final result = detectPromptPreset(
      presets,
      _preparedPositive(m),
      _prep(m.negativePrompt),
      hintQt: m.tagHintQt,
      hintUcPreset: m.tagHintUcPreset,
    );
    _presetMatchCache = (
      meta: m,
      convert: _convertPrompt,
      target: target,
      presets: presets,
      result: result,
    );
    return result;
  }

  /// 这张图认出预设了没有。**在这里 watch**:预设是异步载入的,载入完成前
  /// [_presetMatch] 恒为 null —— 不 watch 的话「认出来了」这一行永远不会出现。
  bool get _presetRecognized {
    ref.watch(promptPresetsProvider);
    return _presetMatch != null;
  }

  /// Anima / Krea 都走服务端 Modal 后端,只有 Bot 授权登录能用;
  /// 切不过去就别给按钮。
  bool get _canSwitchCategory =>
      _imageCategory == ModelCategory.nai ||
      (_imageCategory != null &&
          ref.read(authModeProvider).value == AuthMode.bot);

  void _initSelections(ImageMetadata m) {
    _layout = decodeSectionLayout(m.sectionLayout);
    _secOff.clear();
    _secExpanded = _prefs.sectionExpanded;
    _useNegative = m.negativePrompt.isNotEmpty;
    _convertPrompt = needsPromptConversion(m, _targetCategory);
    // ↓ 以下几项与这张图无关,还原上一次导入用的(见 [ImportPrefs])
    _presetImport = _prefs.presetImport;
    _charAppend = _prefs.charAppend;
    _vibeAppend = _prefs.vibeAppend;
    _loraAppend = _prefs.loraAppend;
    _charExpanded = _prefs.charExpanded;
    _vibeExpanded = _prefs.vibeExpanded;
    _settingsExpanded = _prefs.settingsExpanded;
    _loraExpanded = _prefs.loraExpanded;
    _charChecked.clear();
    _vibeChecked.clear();
    _vibeBytes = const [];
    if (_inNai) {
      // 上次把整区清空过就别再勾满(见 [ImportPrefs.charImport])。逐行的下标不还原
      // ——那是逐图的,第 3 个角色在两张图里根本不是同一个人。
      if (_prefs.charImport) {
        _charChecked.addAll([for (var i = 0; i < m.characters.length; i++) i]);
      }
      _vibeBytes = [
        for (final v in m.vibes) v.image != null ? _tryB64(v.image!) : null,
      ];
      if (_prefs.vibeImport) {
        _vibeChecked.addAll([
          for (var i = 0; i < m.vibes.length; i++)
            if (_vibeImportable(m, i)) i,
        ]);
      }
    }
    // 超出本机支持面的单项不预勾(勾了也导不了,还让计数虚高);支持的按上次
    // 的勾选还原,**缺席即勾上** —— 所以第一次用、以及用户从没动过的项,
    // 行为跟以前完全一样。
    final specs = _settingItems;
    for (final e in specs) {
      e.set(e.unsupportedReason == null && (_prefs.settings[e.label] ?? true));
    }
    _useSeed = _prefs.useSeed; // 默认仍是不导入种子(对齐定稿 4/5)
  }

  /// 切到图片所属的模型类别,切完面板就地重算出完整字段。
  void _switchCategory() {
    final target = _imageCategory;
    final m = _meta;
    if (target == null || m == null || !_canSwitchCategory) return;
    // 先把模型切过去:setModel 会套用该档推荐采样参数,必须发生在
    // _initSelections 之前,否则导入的具体数值会被档位默认值盖掉。
    final model = switch (target) {
      ModelCategory.comfy =>
        animaModelFromSource(m.source) ?? animaModels.first,
      ModelCategory.krea => kreaModelFromSource(m.source) ?? kreaModels.first,
      ModelCategory.nai => _modelFromSource(m.source) ?? models.first,
    };
    ref.read(generateProvider.notifier).setModel(model);
    setState(() {
      _target = target;
      _initSelections(m);
    });
    hintSnack(
      context,
      context.l10n.switchedToModel(categoryLabel(target)),
      icon: Icons.swap_horiz,
    );
  }

  // ---- 模块可用性 ----

  /// 这个功能模块在**当前模型**下能不能用;不能用返回禁用原因。
  ///
  /// 判定直接借主页那条统一可见性谓词([GenModuleSettings.isVisibleFor]),
  /// **不另立门槛**:主页上因型号能力(NAI 5 之于 Vibe、非 4.5 之于角色参考)
  /// 或用户隐藏而收走的模块,从这里导进去也会被 stripHiddenModules 原样剥掉 ——
  /// 让人按得下去、转一圈没效果,比按不动更难懂。
  ///
  /// 用 read 不用 watch:[_initSelections] 在 build 之外也要问同一件事。模型
  /// 只会由本页的「切换到 xx 模型」改动,那条路自带 setState。
  String? _moduleBlocked(GenModule m) {
    final model = ref.read(generateProvider).params.model;
    final mods =
        ref.read(genModulesProvider).value ?? const GenModuleSettings();
    if (mods.isVisibleFor(m, model)) return null;
    final def = genModuleDef(m);
    final p = providerOfModel(model);
    // 三种拦法说清是哪一种:功能归别的渠道 / 这一档型号不支持 / 用户自己关的。
    // 头一条照实说「归谁」而不是「你没有」—— Krea 有自己的风格参考卡,说成
    // 「Krea 2 没有风格」会对不上他在创作页看到的东西。
    if (def.provider != p) {
      return context.l10n.moduleOfProvider(
        genModuleLabel(context.l10n, def),
        providerLabel(def.provider),
      );
    }
    if (!def.supportsModel(model)) {
      return context.l10n.paramUnsupported(
        modelName(model),
        genModuleLabel(context.l10n, def),
      );
    }
    return context.l10n.moduleHidden(genModuleLabel(context.l10n, def));
  }

  // ---- Vibe 可导入性 ----

  /// 来源模型可识别时,元数据里编码串对应的 encodings 键(v4-5full 等)。
  /// vibe 编码是按模型算的,来源模型不明(V3 等)就没法归档,只能拒收。
  String? get _vibeEncKey {
    final display = _importModel;
    return display == null ? null : kModelToEncodingKey[naiModelId(display)];
  }

  /// 当前模型有没有 Vibe Transfer 这个模块;没有则整组不可导。
  String? get _vibeModuleBlocked => _moduleBlocked(GenModule.vibe);

  /// 有原图 → 可导入(生成时按当前模型现场编码);
  /// 仅编码 → 来源模型可识别才可导入(挂到该模型的编码键下)。
  ///
  /// 前置一道模块门槛:当前模型没有 Vibe 这个模块(NAI 5 预载期屏蔽)时逐行
  /// 全部不可导 —— 勾得上、导进去,生成前又被整组剥掉,等于白勾一趟。
  bool _vibeImportable(ImageMetadata m, int i) =>
      _vibeModuleBlocked == null &&
      (_vibeBytes[i] != null ||
          (m.vibes[i].encoding != null && _vibeEncKey != null));

  // ---- 生成设置可用性 ----

  /// 来源可映射到本机模型时的展示名(v3 等无对应返回 null)。
  String? get _importModel {
    final m = _meta;
    return (m != null && m.isNovelAI) ? _modelFromSource(m.source) : null;
  }

  bool get _hasModel => _importModel != null;
  bool get _hasRes => (_meta?.width ?? 0) > 0 && (_meta?.height ?? 0) > 0;
  bool get _hasSteps => _meta?.steps != null;
  bool get _hasCfg => _meta?.scale != null;
  bool get _hasCfgRescale => _meta?.cfgRescale != null;
  bool get _hasVariety => _meta?.varietyPlus != null;
  bool get _hasSampler => _meta?.sampler != null;
  bool get _hasScheduler => _meta?.noiseSchedule != null;
  bool get _hasSeed => (_meta?.seed ?? '').isNotEmpty;

  // ---- 生成设置清单(按类别分叉) ----

  /// 当前类别下可导入的生成设置字段。跨类别时为空 —— 那种情况只放行提示词。
  /// 这张图能导入哪些生成设置字段。
  ///
  /// 清单按**当前模型**的能力面生成,不是按图的模型 —— ComfyUI 是通用执行器,
  /// 一张第三方模型的图照样解析得出尺寸/步数/CFG,没道理因为「模型不认识」就把
  /// 这些一起封掉。对不上的项各自带 unsupportedReason 单项禁用。
  /// 只有**跨家族**才整块返回空,那是参数体系真的对不上。
  List<_SettingSpec> get _settingItems {
    final m = _meta;
    if (m == null || _crossCategory) return const [];
    return switch (_targetCategory) {
      ModelCategory.nai => _naiSettingItems(m),
      ModelCategory.comfy => _animaSettingItems(m),
      ModelCategory.krea => _kreaSettingItems(m),
    };
  }

  List<_SettingSpec> _naiSettingItems(ImageMetadata m) => [
    if (_hasModel)
      _SettingSpec(
        '模型',
        modelName(_importModel!),
        _useModel,
        (v) => _useModel = v,
      ),
    if (_hasRes)
      _SettingSpec(
        '分辨率',
        '${m.width}×${m.height}',
        _useRes,
        (v) => _useRes = v,
      ),
    if (_hasSteps)
      _SettingSpec('Steps', m.steps!, _useSteps, (v) => _useSteps = v),
    if (_hasCfg) _SettingSpec('CFG', m.scale!, _useCfg, (v) => _useCfg = v),
    if (_hasCfgRescale)
      _SettingSpec(
        'CFG Rescale',
        m.cfgRescale!,
        _useCfgRescale,
        (v) => _useCfgRescale = v,
      ),
    // 叫 Variety+ 而不是「多样性」:创作页高级设置里就是这个名字,
    // 两处对不上的话用户认不出导的是哪一项。
    if (_hasVariety)
      _SettingSpec(
        'Variety+',
        m.varietyPlus! ? context.l10n.on : context.l10n.off,
        _useVariety,
        (v) => _useVariety = v,
      ),
    if (_hasSampler)
      _SettingSpec(
        'Sampler',
        _samplerIdToDisplay[m.sampler!] ?? m.sampler!,
        _useSampler,
        (v) => _useSampler = v,
      ),
    if (_hasScheduler)
      _SettingSpec(
        'Scheduler',
        m.noiseSchedule!,
        _useScheduler,
        (v) => _useScheduler = v,
      ),
    if (_hasSeed) _SettingSpec('Seed', m.seed, _useSeed, (v) => _useSeed = v),
  ];

  /// Anima(ComfyUI)类别的字段。只认我们前端真正支持的那一面:6 个采样器、
  /// 5 个调度器、步数 6–50、CFG 1.0–7.0、三个模型档位。超出的**单项禁用并写明原因**,
  /// 不静默钳到范围内 —— 悄悄改成一个用户没选的值,比明说导不了更坏。
  List<_SettingSpec> _animaSettingItems(ImageMetadata m) {
    final tier = animaModelFromSource(m.source);
    final steps = int.tryParse(m.steps ?? '');
    final cfg = double.tryParse(m.scale ?? '');
    return [
      if (m.source.isNotEmpty)
        _SettingSpec(
          '模型',
          tier ?? m.source,
          _useModel,
          (v) => _useModel = v,
          unsupportedReason: tier == null
              ? foreignModelReason(m, ModelCategory.comfy)
              : null,
        ),
      if (_hasRes)
        _SettingSpec(
          '分辨率',
          '${m.width}×${m.height}',
          _useRes,
          (v) => _useRes = v,
        ),
      if (steps != null)
        _SettingSpec(
          'Steps',
          m.steps!,
          _useSteps,
          (v) => _useSteps = v,
          unsupportedReason: animaStepsSupported(steps)
              ? null
              : '支持 ${animaStepsRange.min}–${animaStepsRange.max}',
        ),
      if (cfg != null)
        _SettingSpec(
          'CFG',
          m.scale!,
          _useCfg,
          (v) => _useCfg = v,
          unsupportedReason: animaCfgSupported(cfg)
              ? null
              : '支持 ${animaCfgRange.min}–${animaCfgRange.max}',
        ),
      if (m.sampler != null)
        _SettingSpec(
          'Sampler',
          animaSamplerLabel(m.sampler) ?? m.sampler!,
          _useSampler,
          (v) => _useSampler = v,
          unsupportedReason: animaSamplerLabel(m.sampler) == null
              ? '不支持的采样器'
              : null,
        ),
      if (m.noiseSchedule != null)
        _SettingSpec(
          'Scheduler',
          animaSchedulerLabel(m.noiseSchedule) ?? m.noiseSchedule!,
          _useScheduler,
          (v) => _useScheduler = v,
          unsupportedReason: animaSchedulerLabel(m.noiseSchedule) == null
              ? '不支持的调度器'
              : null,
        ),
      if (_hasSeed) _SettingSpec('Seed', m.seed, _useSeed, (v) => _useSeed = v),
    ];
  }

  /// Krea 2 类别的字段。字段集与 anima 一致(2026-08-10 起 sampler / scheduler
  /// 也可导入,此前服务端不读这两项、列出来等于骗用户)。范围/白名单取 krea 自己
  /// 那套而不是 anima 的:两张表眼下内容相同,但它们是各自模型的约定。
  /// 超范围或不在白名单的单项禁用并写明原因,不静默钳。
  List<_SettingSpec> _kreaSettingItems(ImageMetadata m) {
    final tier = kreaModelFromSource(m.source);
    final steps = int.tryParse(m.steps ?? '');
    final cfg = double.tryParse(m.scale ?? '');
    return [
      if (m.source.isNotEmpty)
        _SettingSpec(
          '模型',
          tier ?? m.source,
          _useModel,
          (v) => _useModel = v,
          unsupportedReason: tier == null
              ? foreignModelReason(m, ModelCategory.krea)
              : null,
        ),
      if (_hasRes)
        _SettingSpec(
          '分辨率',
          '${m.width}×${m.height}',
          _useRes,
          (v) => _useRes = v,
        ),
      if (steps != null)
        _SettingSpec(
          'Steps',
          m.steps!,
          _useSteps,
          (v) => _useSteps = v,
          unsupportedReason: kreaStepsSupported(steps)
              ? null
              : '支持 ${kreaStepsRange.min}–${kreaStepsRange.max}',
        ),
      if (cfg != null)
        _SettingSpec(
          'CFG',
          m.scale!,
          _useCfg,
          (v) => _useCfg = v,
          unsupportedReason: kreaCfgSupported(cfg)
              ? null
              : '支持 ${kreaCfgRange.min}–${kreaCfgRange.max}',
        ),
      if (m.sampler != null)
        _SettingSpec(
          'Sampler',
          kreaSamplerLabel(m.sampler) ?? m.sampler!,
          _useSampler,
          (v) => _useSampler = v,
          unsupportedReason: kreaSamplerLabel(m.sampler) == null
              ? '不支持的采样器'
              : null,
        ),
      if (m.noiseSchedule != null)
        _SettingSpec(
          'Scheduler',
          kreaSchedulerLabel(m.noiseSchedule) ?? m.noiseSchedule!,
          _useScheduler,
          (v) => _useScheduler = v,
          unsupportedReason: kreaSchedulerLabel(m.noiseSchedule) == null
              ? '不支持的调度器'
              : null,
        ),
      if (_hasSeed) _SettingSpec('Seed', m.seed, _useSeed, (v) => _useSeed = v),
    ];
  }

  /// 含 UI 不支持的值(未知 sampler / noise)时,整个生成设置禁止导入。
  /// 只对 NovelAI 类别成立 —— Anima 侧是逐项禁用(见 [_animaSettingItems])。
  String? get _settingsUnsupportedReason {
    final m = _meta;
    if (m == null || !_inNai) return null;
    final issues = <String>[];
    if (m.noiseSchedule != null && !_noiseSupported(m.noiseSchedule)) {
      issues.add('noise schedule: ${m.noiseSchedule}');
    }
    if (m.sampler != null && !_samplerSupported(m.sampler)) {
      issues.add('sampler: ${m.sampler}');
    }
    return issues.isEmpty ? null : issues.join('、');
  }

  /// 正向要不要导:分区模式看勾了几格。
  bool get _positiveOn => _posOn.isNotEmpty;

  /// 正向那几行里勾着的(行序)。
  List<int> get _posOn => [
    for (var i = 0; i < _posRows.length; i++)
      if (!_secOff.contains(i)) i,
  ];

  /// 正向那几行:图里存的分区(主体没词就不列),对不上 / 没存就一行主体放整串。
  List<PromptSection> get _posRows {
    final m = _meta;
    if (m == null || m.prompt.isEmpty) return const [];
    final rows = _secRows;
    if (rows == null) {
      return [
        PromptSection(id: kMainSectionId, name: '主体', positive: m.prompt),
      ];
    }
    return [
      for (final r in rows)
        if (!r.isMain || r.positive.trim().isNotEmpty) r,
    ];
  }

  /// 即将导入的正 / 负向(剥过预设,同导入落地)。
  ({String positive, String negative}) _importTexts(ImageMetadata m) {
    final hit = _presetMatch;
    return (
      positive: hit?.positive ?? _preparedPositive(m),
      negative: hit?.negative ?? _prep(m.negativePrompt),
    );
  }

  /// 图里存的分区,拼出来和要导入的正向对得上才用,否则按整串导入。
  List<PromptSection>? get _secRows {
    final rows = _layout, m = _meta;
    if (rows == null || m == null || !_inNai || m.prompt.isEmpty) return null;
    return sectionLayoutMatches(rows, _importTexts(m).positive, positive: true)
        ? rows
        : null;
  }

  bool get _hasAnySelection {
    if (_positiveOn || _useNegative) return true;
    if (_charChecked.isNotEmpty) return true;
    if (_vibeChecked.isNotEmpty) return true;
    if (_inLora && _loraChecked.isNotEmpty) return true;
    if (_settingsUnsupportedReason == null &&
        _settingItems.any((e) => e.on && e.unsupportedReason == null)) {
      return true;
    }
    return false;
  }

  bool _acting = false;

  // ---- 导入执行 ----
  void _import() {
    if (_acting) return;
    final m = _meta;
    if (m == null) return;
    _acting = true;
    // 先把这一套记下来(见 [ImportPrefsNotifier.save]:只在真正导入时写)。
    // 参数项只存**被取消**的,缺席即勾上 —— 免得把三类模型各自的字段写满一表。
    final canPickChar = _inNai && m.characters.isNotEmpty;
    final canPickVibe =
        _inNai &&
        _moduleBlocked(GenModule.vibe) == null &&
        List.generate(
          m.vibes.length,
          (i) => _vibeImportable(m, i),
        ).any((v) => v);
    final canPickLora =
        _inLora &&
        !_resolvingLoras &&
        _loraHits.any((h) => h?.isLocal == true || h?.isCivitai == true);
    unawaited(
      ref
          .read(importPrefsProvider.notifier)
          .save(
            _prefs.copyWith(
              presetImport: _presetImport,
              // 区级「这类要不要导」。只在当前模型与认领状态下确实有可选项时才更新。
              charImport: canPickChar
                  ? _charChecked.isNotEmpty
                  : _prefs.charImport,
              vibeImport: canPickVibe
                  ? _vibeChecked.isNotEmpty
                  : _prefs.vibeImport,
              loraImport: canPickLora
                  ? _loraChecked.isNotEmpty
                  : _prefs.loraImport,
              promptAppend: _promptAppend,
              charAppend: _charAppend,
              vibeAppend: _vibeAppend,
              loraAppend: _loraAppend,
              useSeed: _useSeed,
              sectionExpanded: _secExpanded,
              charExpanded: _charExpanded,
              vibeExpanded: _vibeExpanded,
              settingsExpanded: _settingsExpanded,
              loraExpanded: _loraExpanded,
              settings: {
                ..._prefs.settings,
                for (final e in _settingItems)
                  if (e.unsupportedReason == null) e.label: e.on,
              },
            ),
          ),
    );
    final before = _before();
    final notifier = ref.read(generateProvider.notifier);
    final msgs = <String>[];

    // 提示词(替换)。见 _prep / _preparedPositive。
    String? pos, neg;
    final secRows = _secRows;
    if (_positiveOn && m.prompt.isNotEmpty) pos = _preparedPositive(m);
    if (_useNegative && m.negativePrompt.isNotEmpty) {
      neg = _prep(m.negativePrompt);
    }

    // 提示词预设。认出时剥掉被勾选要导的那一侧的预设文本;勾上预设再把档位
    // 切成这张图用的那一档。
    //
    // **认不出就什么都不做** —— 没有文本可剥,也不动用户当前的档位。
    // 原先认不出会一律切到「无」,理由是"万一图里烤着剥不掉的预设文本,留着当前
    // 档下次生成就会在它之上再拼一遍"。但那是拿一个**猜测**去改用户明确选过的
    // 设置:绝大多数认不出的图根本没有预设文本(手写提示词、别处导来的),代价是
    // 每导一张这样的图,用户的质量档就被悄悄清掉一次。宁可漏防也不误伤。
    if (pos != null || neg != null) {
      final hit = _presetMatch;
      if (hit == null) {
        // 认不出:不剥、不改档位、也不报消息
      } else {
        if (pos != null) pos = hit.positive;
        if (neg != null) neg = hit.negative;
        if (_presetImport) {
          // 跨系列导入(4.5 图导进 V5)剥的是 4.5 的文本、落的是目标模型的同强度
          // 档,与「切模型自动映射档位」一致。
          final presets = ref.read(promptPresetsProvider).value?.presets;
          if (presets != null) {
            final target =
                (_useModel ? _importModel : null) ??
                ref.read(generateProvider).params.model;
            unawaited(
              ref
                  .read(promptPresetsProvider.notifier)
                  .setActive(
                    remapPromptPresetId(hit.preset.id, presets, target),
                  ),
            );
          }
          msgs.add(
            context.l10n.importedPreset(
              presetDisplayName(context.l10n, hit.preset),
            ),
          );
        }
      }
    }

    // 图里存的分区:勾的几格照原样放回;负面也对得上时各格带着自己的负面
    if (secRows != null && pos != null) {
      final negOk =
          neg != null && sectionLayoutMatches(secRows, neg, positive: false);
      final rows = _posRows;
      notifier.importSections(
        [
          for (final i in _posOn)
            negOk ? rows[i] : rows[i].copyWith(negative: ''),
        ],
        mainNegative: !negOk
            ? neg
            : secRows.where((x) => x.isMain).firstOrNull?.negative ?? '',
        append: _promptAppend,
      );
    }
    // 完全覆盖:导了正向则分区整列清掉(这串本身就是一张图的全部);
    // 新建分区:正负向成一格接在最后
    else if (pos != null || neg != null) {
      if (_promptAppend) {
        notifier.addPromptSection(positive: pos ?? '', negative: neg ?? '');
      } else {
        notifier.replacePrompts(positive: pos, negative: neg);
      }
    }

    // 角色(站位跟着角色勾选一起走,不单独设开关)
    if (_inNai && _charChecked.isNotEmpty) {
      final idx = _charChecked.toList()..sort();
      final positions = importPositions(m.characters);
      final chars = [
        for (final i in idx)
          (
            positive: m.characters[i].prompt,
            negative: m.characters[i].uc ?? '',
            position: positions[i],
          ),
      ];
      notifier.addCharactersFrom(chars, replace: !_charAppend);
      // AI's Choice / Custom 是整张图的属性,跟着角色一起导。元数据里没有这个
      // 字段(V3 / 非 NAI 图)时按官方默认 false 落 —— 那种图本来也没有站位可言。
      notifier.setUseCoords(m.useCoords ?? false);
    }

    // 生成设置(NAI 类别、无不支持值)
    if (_inNai && _settingsUnsupportedReason == null) {
      final applyRes = _useRes && _hasRes;
      notifier.applyImportedSettings(
        model: _useModel ? _importModel : null,
        width: applyRes ? m.width : null,
        height: applyRes ? m.height : null,
        steps: _useSteps && m.steps != null ? int.tryParse(m.steps!) : null,
        cfg: _useCfg && m.scale != null ? double.tryParse(m.scale!) : null,
        cfgRescale: _useCfgRescale && m.cfgRescale != null
            ? double.tryParse(m.cfgRescale!)
            : null,
        varietyPlus: _useVariety ? m.varietyPlus : null,
        sampler: _useSampler && m.sampler != null
            ? _samplerIdToDisplay[m.sampler!]
            : null,
        noiseSchedule: _useScheduler && m.noiseSchedule != null
            ? m.noiseSchedule
            : null,
        seed: _useSeed && m.seed.isNotEmpty ? m.seed : null,
      );
    }

    // 生成设置(两条 Modal 渠道)。白名单/范围校验在字段清单里做过(超出的项
    // 压根勾不上),这里只做落地。**按当前模型那套字段落**,不是按图的模型 ——
    // 清单本来就是按当前模型的能力面算的,落地必须用同一个基准,否则会出现
    // 「面板按 Anima 的范围放行、却写进了 krea 的 state」这种错位。
    // 模型档位走 applyImportedSettings 而不是 setModel —— 后者会连带套用该档的
    // 推荐采样参数,把用户**没勾**的 Steps/CFG 一起改掉。
    if (_inModal) {
      final applyRes = _useRes && _hasRes;
      final isKrea = _targetCategory == ModelCategory.krea;
      final steps = int.tryParse(m.steps ?? '');
      final cfg = double.tryParse(m.scale ?? '');
      notifier.applyImportedSettings(
        model: !_useModel
            ? null
            : (isKrea
                  ? kreaModelFromSource(m.source)
                  : animaModelFromSource(m.source)),
        width: applyRes ? m.width : null,
        height: applyRes ? m.height : null,
        animaSteps: !isKrea && _useSteps ? steps : null,
        animaCfg: !isKrea && _useCfg ? cfg : null,
        animaSampler: !isKrea && _useSampler ? m.sampler : null,
        animaScheduler: !isKrea && _useScheduler ? m.noiseSchedule : null,
        kreaSteps: isKrea && _useSteps ? steps : null,
        kreaCfg: isKrea && _useCfg ? cfg : null,
        kreaSampler: isKrea && _useSampler ? m.sampler : null,
        kreaScheduler: isKrea && _useScheduler ? m.noiseSchedule : null,
        seed: _useSeed && m.seed.isNotEmpty ? m.seed : null,
      );
    }

    if (_inLora) {
      // LoRA:勾中的都挂上(权重/CLIP 权重按元数据带回)。库里没有的走占位 +
      // 后台下载,装好就地转正。触发词已经在导入的提示词里了,不再重复拼。
      final picked = <ActiveLora>[];
      for (var i = 0; i < _loraHits.length; i++) {
        final h = _loraHits[i];
        if (h == null || !_loraChecked.contains(i)) continue;
        if (h.isLocal && h.item != null) {
          picked.add(_activeLoraOf(h));
        } else if (h.isCivitai) {
          final p = _pendingLoraOf(h);
          if (p != null) picked.add(p);
        }
      }
      if (picked.isNotEmpty) {
        // applyLoraSelection 语义是「按这份整体替换」,追加时先并上已挂的
        // (同名以导入的为准 —— 用户要的是图里那个权重)。
        final toApply = _loraAppend
            ? <ActiveLora>[
                for (final old in ref.read(generateProvider).loras)
                  if (!picked.any((p) => p.name == old.name)) old,
                ...picked,
              ]
            : picked;
        final n = notifier.applyLoraSelection(toApply);
        msgs.add('$n 个 LoRA');
      }
    }

    // Vibe:有原图的带图导入(生成时按当前模型现场编码);仅编码的挂到
    // 来源模型的编码键下(换模型生成时无原图可重编码,会被停用提示)。
    if (_inNai && _vibeChecked.isNotEmpty) {
      if (!_vibeAppend) notifier.restoreVibes(const []);
      final idx = _vibeChecked.toList()..sort();
      final encKey = _vibeEncKey;
      var added = 0, encOnly = 0;
      for (final i in idx) {
        final b = _vibeBytes[i];
        final enc = m.vibes[i].encoding;
        if (b == null && (enc == null || encKey == null)) continue;
        notifier.addVibe(
          image: b,
          name: '导入的 Vibe ${added + 1}',
          strength: m.vibes[i].strength,
          infoExtracted: m.vibes[i].informationExtracted ?? 1.0,
          encodedByModel: b == null ? {encKey!: enc!} : null,
        );
        added++;
        if (b == null) encOnly++;
      }
      if (encOnly > 0) {
        msgs.add(
          context.l10n.vibesEncodingOnly(encOnly, modelName(_importModel!)),
        );
      }
    }

    _finish(
      msgs.isEmpty
          ? context.l10n.importedToCreate
          : context.l10n.importedWith(msgs.join(' · ')),
      Icons.download_done,
      before,
    );
  }

  /// 写创作页之前记一份整体状态和当时的画布,给提示条上的「撤销」用。
  ({GenerateState state, String canvasId}) _before() => (
    state: ref.read(generateProvider),
    canvasId: ref.read(canvasWorkspaceProvider).activeId,
  );

  /// 顶部 toast 提示并关闭面板(toast 挂 root overlay,pop 后仍然在)。
  /// 导入/用作都是写创作页,按硬约束自动切回创作 tab(从图库进来时生效)。
  /// 「撤销」整份放回写入前的状态,词还给当时那张画布(见 undoWrite)。
  void _finish(
    String text,
    IconData icon,
    ({GenerateState state, String canvasId}) before,
  ) {
    final canvases = ref.read(canvasWorkspaceProvider.notifier);
    hintSnack(
      context,
      text,
      icon: icon,
      actionLabel: context.l10n.undo,
      onAction: () => canvases.undoWrite(before.state, before.canvasId),
    );
    ref.read(shellIndexProvider.notifier).select(kTabCreate);
    Navigator.of(context).pop();
  }

  // ---- 用作 ----
  Future<void> _useAsImg2img() async {
    if (_acting) return;
    setState(() => _acting = true);
    var popped = false;
    try {
      final bytes = _imageBytes;
      final (int rw, int rh) size;
      try {
        size = await decodeImageSize(bytes);
      } catch (_) {
        if (mounted) {
          hintSnack(
            context,
            context.l10n.readImageFailed,
            icon: Icons.error_outline,
          );
        }
        return;
      }
      if (!mounted) return;
      final res = img2imgResolution(size.$1, size.$2);
      final before = _before();
      ref
          .read(generateProvider.notifier)
          .setImg2ImgImage(image: bytes, width: res.w, height: res.h);
      final p = before.state.params;
      final changed = p.width != res.w || p.height != res.h;
      popped = true;
      _finish(
        changed
            ? context.l10n.setAsBaseImageRes(res.w, res.h)
            : context.l10n.setAsBaseImage,
        Icons.image_outlined,
        before,
      );
    } finally {
      if (!popped && mounted) setState(() => _acting = false);
    }
  }

  Future<void> _useAsVibe() async {
    if (_acting) return;
    setState(() => _acting = true);
    var popped = false;
    try {
      final bytes = _imageBytes;
      final hash = await compute(_sha256Hex, bytes);
      if (!mounted) return;
      try {
        await ref
            .read(vibeLibraryProvider.notifier)
            .importImageBytes(bytes, widget.displayName, knownHash: hash);
      } catch (_) {}
      if (!mounted) return;
      final before = _before();
      final hadCharRefs = before.state.enabledCharRefs > 0;
      ref
          .read(generateProvider.notifier)
          .addVibe(image: bytes, name: widget.displayName, imageHash: hash);
      popped = true;
      _finish(
        hadCharRefs ? context.l10n.addedVibeMutex : context.l10n.addedVibe,
        hadCharRefs ? Icons.swap_horiz : Icons.palette_outlined,
        before,
      );
    } finally {
      if (!popped && mounted) setState(() => _acting = false);
    }
  }

  Future<void> _useAsCharRef() async {
    if (_acting) return;
    setState(() => _acting = true);
    var popped = false;
    try {
      final bytes = _imageBytes;
      final hash = await compute(_sha256Hex, bytes);
      if (!mounted) return;
      try {
        await ref
            .read(charLibraryProvider.notifier)
            .importImageBytes(bytes, widget.displayName, knownHash: hash);
      } catch (_) {}
      if (!mounted) return;
      final before = _before();
      final hadVibes = before.state.enabledVibes > 0;
      ref
          .read(generateProvider.notifier)
          .addCharRef(image: bytes, name: widget.displayName, imageHash: hash);
      popped = true;
      _finish(
        hadVibes ? context.l10n.addedCharRefMutex : context.l10n.addedCharRef,
        hadVibes ? Icons.swap_horiz : Icons.face_retouching_natural,
        before,
      );
    } finally {
      if (!popped && mounted) setState(() => _acting = false);
    }
  }

  /// AI 反推:弹窗选模型 → 反推 → 成功后关弹窗,面板切到「反推结果」单条正向页。
  Future<void> _reverse() async {
    final tags = await showAppDialog<String>(
      context: context,
      builder: (_) => _ReverseDialog(bytes: _imageBytes),
    );
    if (tags == null || tags.isEmpty || !mounted) return;
    setState(() {
      _reverseTags = tags;
      _useReverse = true;
    });
  }

  /// 导入反推结果:标签串替换正向提示词,或新建一格分区。
  void _importReverse() {
    final tags = _reverseTags;
    if (tags == null || !_useReverse) return;
    unawaited(
      ref
          .read(importPrefsProvider.notifier)
          .save(_prefs.copyWith(promptAppend: _promptAppend)),
    );
    final before = _before();
    final notifier = ref.read(generateProvider.notifier);
    if (_promptAppend) {
      notifier.addPromptSection(positive: tags);
    } else {
      notifier.replacePrompts(positive: tags);
    }
    _finish(
      _promptAppend ? '已导入反推结果到新分区' : '已导入反推结果到正向提示词',
      Icons.download_done,
      before,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final Widget body;
    if (_loading) {
      body = const CenteredLoading();
    } else if (_reverseTags != null) {
      body = SafeArea(top: false, child: _reverseBody(scheme));
    } else {
      body = SafeArea(
        top: false,
        child: _meta == null ? _noMetaBody(scheme) : _mainBody(scheme),
      );
    }
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.close),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text(
          _reverseTags != null ? 'AI 反推结果' : context.l10n.importImage,
        ),
        centerTitle: true,
        actions: _reverseTags != null
            ? null
            : [
                TextButton.icon(
                  onPressed: _loading || _descrambling || _descrambled
                      ? null
                      : _descramble,
                  icon: _descrambling
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.lock_open_outlined, size: 18),
                  label: Text(_descrambled ? '已解混淆' : '解混淆'),
                ),
                const SizedBox(width: 4),
              ],
      ),
      body: body,
      // 无元数据时四个「用作」按钮已移到正文居中,底栏留空,避免大片空档 + 吊底。
      bottomNavigationBar: _loading || (_meta == null && _reverseTags == null)
          ? null
          : _bottomBar(scheme),
    );
  }

  // ---- 反推结果:只有一条正向提示词 ----
  Widget _reverseBody(ColorScheme scheme) {
    final tags = _reverseTags!;
    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
      children: [
        _infoCard(scheme, reverse: true),
        const SizedBox(height: 16),
        Text(
          '反推结果',
          style: context.texts.titleMedium!.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 11),
        _fixedRow(
          scheme,
          icon: Icons.notes,
          title: context.l10n.positivePrompt,
          preview: tags,
          checked: _useReverse,
          onTap: () => setState(() => _useReverse = !_useReverse),
          footer: _promptModeSeg(scheme),
        ),
      ],
    );
  }

  /// 主提示词的导入方式,正负向共用一个(放在正向卡里,图里没正向时放负向卡)。
  Widget _promptModeSeg(ColorScheme scheme) => _overrideSeg(
    scheme,
    _promptAppend,
    (v) => setState(() => _promptAppend = v),
    options: [context.l10n.importReplace, context.l10n.importNewSection],
  );

  // ---- 无元数据:顶部信息 + 提示,四个「用作」按钮居中(不再吊在底部留大空档) ----
  Widget _noMetaBody(ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _infoCard(scheme, noMeta: true),
          const SizedBox(height: 16),
          Row(
            children: [
              Icon(Icons.info_outline, size: 16, color: scheme.outline),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  context.l10n.noParamsUseAsRef,
                  style: context.texts.bodySmall!.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    context.l10n.useImageAs,
                    textAlign: TextAlign.center,
                    style: context.texts.bodyMedium!.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 14),
                  _useAsRow(scheme, reverse: false, onPage: true),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ---- 主体 ----
  Widget _mainBody(ColorScheme scheme) {
    final m = _meta!;
    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
      children: [
        _infoCard(scheme),
        const SizedBox(height: 16),
        // 跨家族:说清这是哪个模型的图,给一键切过去;不切就只导提示词
        if (_crossCategory) ...[
          _crossCategoryBanner(scheme, m),
          const SizedBox(height: 14),
        ]
        // 同家族但模型不同(k2 图 → Anima、或第三方 ComfyUI 图):参数照导,
        // 只是「模型」那一项导不了(LoRA 区也会因底模不通用而收走)。
        // 与上面那条跨家族的封锁不是一回事,别混为一谈。
        else if (_inModal && _imageModel != _targetCategory) ...[
          _foreignModelBanner(scheme),
          const SizedBox(height: 14),
        ],
        Text(
          context.l10n.importToCreate,
          style: context.texts.titleMedium!.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 11),
        // 正向:同角色区,图里存了分区就逐格列出,没有就一行主体
        if (m.prompt.isNotEmpty) ...[
          _sectionsSection(scheme, _posRows),
          const SizedBox(height: 9),
        ],
        // 负向
        if (m.negativePrompt.isNotEmpty) ...[
          _fixedRow(
            scheme,
            icon: Icons.block,
            title: context.l10n.negativePrompt,
            preview: m.negativePrompt,
            checked: _useNegative,
            onTap: () => setState(() => _useNegative = !_useNegative),
            danger: true,
            footer: m.prompt.isEmpty ? _promptModeSeg(scheme) : null,
          ),
          const SizedBox(height: 9),
        ],
        // 权重语法转换:只在「源是 a1111、目标是 NovelAI」时出现
        if (_showConvert) ...[_convertRow(scheme), const SizedBox(height: 9)],
        // 提示词预设:识别并剥离。只对 NAI 图有意义 —— 别的来源里本来就没有
        // 预设文本,切到「无」等于白白丢掉用户当前选的档。
        //
        // **没认出来就整条不显示**:那种情况下这张卡除了一句「没认出任何内置
        // 预设的文本」之外没有可看的内容,而绝大多数图都落在这一档,常驻着只是
        // 把真正要读的几行(模型/角色/Vibe)往下挤。
        if (_inNai &&
            m.isNovelAI &&
            (m.prompt.isNotEmpty || m.negativePrompt.isNotEmpty) &&
            _presetRecognized) ...[
          _presetRow(scheme),
          const SizedBox(height: 9),
        ],
        // 角色
        if (_inNai && m.characters.isNotEmpty) ...[
          _charSection(scheme, m),
          const SizedBox(height: 9),
        ],
        // Vibe
        if (_inNai && m.vibes.isNotEmpty) ...[
          _vibeSection(scheme, m),
          const SizedBox(height: 9),
        ],
        // LoRA:哈希→名称→Civitai 三级认领,库里没有的随导入后台下载。
        // 排在生成设置之前 —— 缺 LoRA 往往要先下载(有等待),让人先看见先动手。
        // 仅 anima → anima 出现:NAI 出图链路没有 LoraLoader,摆出来点了也不会生效。
        if (_inLora && m.loras.isNotEmpty) ...[
          _loraSection(scheme, m),
          const SizedBox(height: 9),
        ],
        // 生成设置
        if (_settingItems.isNotEmpty) ...[
          _settingsSection(scheme, m),
          const SizedBox(height: 9),
        ],
      ],
    );
  }

  /// 跨类别横幅:哪个模型的图 + 当前是什么 + 一键切过去。
  Widget _crossCategoryBanner(ColorScheme scheme, ImageMetadata m) {
    final imageCat = _imageCategory;
    final text = imageCat != null
        ? context.l10n.promptOnlyCrossModel(
            categoryLabel(imageCat),
            categoryLabel(_targetCategory),
          )
        : context.l10n.promptOnlyUnknown(_sourceLabel(m.sourceType));
    return Container(
      padding: const EdgeInsets.fromLTRB(13, 11, 13, 11),
      decoration: BoxDecoration(
        color: scheme.tertiaryContainer.withValues(alpha: .45),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline, size: 18, color: scheme.tertiary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  text,
                  style: context.texts.bodySmall!.copyWith(height: 1.5),
                ),
                if (imageCat != null) ...[
                  const SizedBox(height: 9),
                  if (_canSwitchCategory)
                    FilledButton.tonalIcon(
                      onPressed: _switchCategory,
                      icon: const Icon(Icons.swap_horiz, size: 17),
                      label: Text('切换到 ${categoryLabel(imageCat)} 模型'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                    )
                  else
                    Text(
                      ref.watch(botSessionProvider).value == null
                          ? '${categoryLabel(imageCat)} 暂未开放'
                          : '${categoryLabel(imageCat)} 仅 Bot 账户可用,无法切换',
                      style: context.texts.bodySmall!.copyWith(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 同家族异模型横幅:参数体系对得上(都是 ComfyUI 那套),只是模型不是这一个。
  /// 语气比跨家族那条轻 —— 那条是「只能导提示词」,这条是「大部分照导」。
  Widget _foreignModelBanner(ColorScheme scheme) {
    final other = _imageModel;
    final imageCat = _imageCategory;
    return Container(
      padding: const EdgeInsets.fromLTRB(13, 11, 13, 11),
      decoration: BoxDecoration(
        color: context.raisedFill(scheme.surfaceContainerHigh),
        borderRadius: BorderRadius.circular(14),
        border: context.edgeBorder,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.warning_amber_rounded,
            size: 18,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  other != null
                      ? context.l10n.partialCrossModel(
                          categoryLabel(other),
                          categoryLabel(_targetCategory),
                        )
                      : context.l10n.partialUnknown,
                  style: context.texts.bodySmall!.copyWith(height: 1.5),
                ),
                if (imageCat != null && _canSwitchCategory) ...[
                  const SizedBox(height: 9),
                  FilledButton.tonalIcon(
                    onPressed: _switchCategory,
                    icon: const Icon(Icons.swap_horiz, size: 17),
                    label: Text('切换到 ${categoryLabel(imageCat)} 模型'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 提示词预设:标题 + 认出的档位名 + 勾选(勾上 = 档位切成这一档)。
  Widget _presetRow(ColorScheme scheme) {
    // 预设是异步载入的:watch 一下,载入完成后这一行的识别结果要跟着刷新
    // (_presetMatch 自己只能 read —— 它同时被导入回调调用,那里 watch 非法)。
    ref.watch(promptPresetsProvider);
    final needPrompt = !_positiveOn && !_useNegative;
    final match = _presetMatch;
    final hit = needPrompt ? null : match;
    final on = _presetImport && !needPrompt;
    final fg = needPrompt
        ? scheme.onSurfaceVariant.withValues(alpha: .5)
        : scheme.onSurface;
    final sub = needPrompt
        ? scheme.onSurfaceVariant.withValues(alpha: .5)
        : scheme.onSurfaceVariant;
    return Material(
      color: context.raisedFill(scheme.surfaceContainer),
      shape: _cardShape(),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 头部整行可点 = 展开/收起;勾选框自带手势,不连带展开。
          InkWell(
            onTap: () => setState(() => _presetExpanded = !_presetExpanded),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 13, 12),
              child: Row(
                children: [
                  Icon(
                    Icons.auto_awesome_motion_outlined,
                    size: 20,
                    color: sub,
                  ),
                  const SizedBox(width: 11),
                  Text(
                    context.l10n.promptPresets,
                    style: context.texts.bodyLarge!.copyWith(
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      match?.preset.name ?? '',
                      textAlign: TextAlign.right,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: sub),
                    ),
                  ),
                  const SizedBox(width: 8),
                  InkResponse(
                    onTap: needPrompt
                        ? null
                        : () => setState(() => _presetImport = !_presetImport),
                    radius: 22,
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: _checkBox(scheme, on),
                    ),
                  ),
                  const SizedBox(width: 5),
                  AnimatedRotation(
                    turns: _presetExpanded ? .5 : 0,
                    duration: Motion.medium,
                    curve: Motion.emphasized,
                    child: Icon(
                      Icons.expand_more,
                      size: 22,
                      color: scheme.outline,
                    ),
                  ),
                ],
              ),
            ),
          ),
          ExpandBody(
            expanded: _presetExpanded,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (needPrompt)
                    _presetNote(scheme, context.l10n.presetNeedPrompt)
                  else if (hit != null) ...[
                    // 直接把会被删掉的那段文本摊开 ——
                    // 「识别到 Heavy」看不出要删什么词
                    _presetTextBlock(scheme, hit.preset),
                    const SizedBox(height: 6),
                    _presetNote(
                      scheme,
                      _presetImport
                          ? context.l10n.presetStripSwitch(
                              presetDisplayName(context.l10n, hit.preset),
                            )
                          : context.l10n.presetStripKeep,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _presetNote(ColorScheme scheme, String text) => Text(
    text,
    style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
  );

  /// 会被剥掉的那段预设文本。正负各夹两行 —— 重度档的负面有二十来个词,
  /// 整段摊开会把面板顶下去,而用户只需要认出"哦是这一档"。
  Widget _presetTextBlock(ColorScheme scheme, PromptPreset p) => Container(
    width: double.infinity,
    padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
    decoration: BoxDecoration(
      color: scheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(10),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          p.name,
          style: context.texts.labelSmall!.copyWith(
            color: scheme.primary,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 3),
        Text(
          p.positive.isEmpty ? context.l10n.presetNoPositive : p.positive,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 11.5,
            color: p.positive.isEmpty ? scheme.outline : scheme.onSurface,
          ),
        ),
        if (p.negative.isNotEmpty) ...[
          const SizedBox(height: 2),
          Text(
            'UC: ${p.negative}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11,
              color: scheme.error.withValues(alpha: .75),
            ),
          ),
        ],
      ],
    ),
  );

  /// 自动转换提示词格式开关。
  Widget _convertRow(ColorScheme scheme) {
    return Material(
      color: context.raisedFill(scheme.surfaceContainer),
      shape: _cardShape(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => setState(() => _convertPrompt = !_convertPrompt),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 13, 12),
          child: Row(
            children: [
              Icon(Icons.translate, size: 20, color: scheme.onSurfaceVariant),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      context.l10n.autoConvertPrompt,
                      style: context.texts.bodyLarge!.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      context.l10n.autoConvertPromptHint,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              _checkBox(scheme, _convertPrompt),
            ],
          ),
        ),
      ),
    );
  }

  /// LoRA 区:与 Vibe 同一副骨架(_section 外壳 + 42px 缩略图行 + 同款勾选框),
  /// 不再是之前那种细行小字的自制样式。
  Widget _loraSection(ColorScheme scheme, ImageMetadata m) {
    // 能挂的 = 库里有的 + Civitai 上有的(后者导入后自动下载)
    final mountable = [
      for (var i = 0; i < _loraHits.length; i++)
        if (_loraHits[i]?.isLocal == true || _loraHits[i]?.isCivitai == true) i,
    ];
    final allOn =
        mountable.isNotEmpty && _loraChecked.length == mountable.length;
    return _section(
      scheme,
      icon: Icons.layers_outlined,
      iconColor: scheme.primary,
      title: 'LoRA',
      count: '${_loraChecked.length}/${mountable.length}',
      allOn: allOn,
      onToggleAll: mountable.isEmpty
          ? null
          : () => setState(() {
              if (allOn) {
                _loraChecked.clear();
              } else {
                _loraChecked
                  ..clear()
                  ..addAll(mountable);
              }
            }),
      expanded: _loraExpanded,
      onToggleExpand: () => setState(() => _loraExpanded = !_loraExpanded),
      child: Column(
        children: [
          _overrideSeg(
            scheme,
            _loraAppend,
            (v) => setState(() => _loraAppend = v),
          ),
          const SizedBox(height: 9),
          if (_resolvingLoras)
            Padding(
              padding: const EdgeInsets.only(bottom: 9),
              child: Row(
                children: [
                  const SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 9),
                  Text(
                    '正在认领…',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          for (var i = 0; i < m.loras.length; i++) ...[
            _loraRow(scheme, m.loras[i], _loraHits.elementAtOrNull(i), i),
            if (i != m.loras.length - 1) const SizedBox(height: 9),
          ],
        ],
      ),
    );
  }

  /// 一条 LoRA:缩略图 + 名字 + 状态副行 + 右侧动作(勾选 / 不可用)。
  Widget _loraRow(
    ColorScheme scheme,
    LoraInfo lora,
    LoraResolveResult? hit,
    int index,
  ) {
    final selectable = hit?.isLocal == true || hit?.isCivitai == true;
    final picked = selectable && _loraChecked.contains(index);
    // 底模对不上的装了也用不上(不生效或画崩),必须显眼。
    // Civitai 上 anima 的 baseModel 字符串是「Anima」、k2 的是「Krea 2」。
    final wrongBase =
        hit != null &&
        hit.isCivitai &&
        hit.civitaiBaseModel.isNotEmpty &&
        !hit.civitaiBaseModel.toLowerCase().contains(_loraBase);

    // 副行:状态 + 权重,和 Vibe 行的参数副行同一套排版
    final weightText = lora.clipWeight == null
        ? '权重 ${lora.weight}'
        : '权重 ${lora.weight} · CLIP ${lora.clipWeight}';
    final String status;
    Color statusColor = scheme.onSurfaceVariant;
    if (hit == null) {
      status = _resolvingLoras ? '认领中' : '未认领';
    } else if (hit.isLocal) {
      status = hit.matchedBy == 'name' ? '名称匹配·版本可能不同' : '库中已有';
      if (hit.matchedBy == 'name') statusColor = scheme.tertiary;
    } else if (hit.isCivitai) {
      status = wrongBase
          ? 'Civitai · 底模 ${hit.civitaiBaseModel}'
          : 'Civitai · 导入后自动下载';
      if (wrongBase) statusColor = scheme.error;
    } else {
      status = (lora.hash?.isNotEmpty ?? false)
          ? '库中与 Civitai 都没有'
          : '无哈希,只能靠名字找';
    }

    final preview = hit?.item?.previewUrl.isNotEmpty == true
        ? hit!.item!.previewUrl
        : (hit?.civitaiPreviewUrl ?? '');

    return Opacity(
      opacity: hit == null || hit.isLocal || hit.isCivitai ? 1 : .5,
      child: InkWell(
        onTap: selectable
            ? () => setState(() {
                if (!_loraChecked.remove(index)) _loraChecked.add(index);
              })
            : null,
        borderRadius: BorderRadius.circular(11),
        child: Container(
          padding: const EdgeInsets.all(9),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(11),
          ),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(9),
                child: SizedBox(
                  width: 42,
                  height: 42,
                  child: preview.isEmpty
                      ? Container(
                          color: scheme.surfaceContainerHighest,
                          child: Icon(
                            Icons.auto_awesome_outlined,
                            size: 20,
                            color: scheme.outline,
                          ),
                        )
                      : RemoteImage(
                          preview,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) => Container(
                            color: scheme.surfaceContainerHighest,
                            child: Icon(
                              Icons.auto_awesome_outlined,
                              size: 20,
                              color: scheme.outline,
                            ),
                          ),
                        ),
                ),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      hit?.label ?? lora.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.texts.bodyMedium!.copyWith(
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$status · $weightText',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: mono(context, size: 10.5, color: statusColor),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (selectable)
                _checkBox(scheme, picked, size: 20)
              else if (hit != null && !_resolvingLoras)
                Icon(Icons.block, size: 18, color: scheme.outline),
            ],
          ),
        ),
      ),
    );
  }

  // ---- 顶部信息卡 ----
  Widget _infoCard(
    ColorScheme scheme, {
    bool noMeta = false,
    bool reverse = false,
  }) {
    final m = _meta;
    final simple = noMeta || reverse; // 无徽标 / 无完整元数据入口
    final hasDims = m != null && (m.width > 0 || m.height > 0);
    final String subtitle;
    if (hasDims) {
      subtitle = '${m.width}×${m.height} · $_sizeText';
    } else if (noMeta && !reverse) {
      subtitle = context.l10n.noParamsSize(_sizeText);
    } else {
      subtitle = _sizeText;
    }
    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: context.raisedFill(scheme.surfaceContainer),
        borderRadius: BorderRadius.circular(16),
        border: context.edgeBorder,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(11),
            child: Image.memory(
              _imageBytes,
              width: 56,
              height: 70,
              fit: BoxFit.cover,
              cacheWidth: (56 * MediaQuery.devicePixelRatioOf(context)).round(),
            ),
          ),
          const SizedBox(width: 13),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  simple || m == null ? widget.fileName : m.source,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.texts.titleMedium!.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  subtitle,
                  style: mono(
                    context,
                    size: 12,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                if (m != null && !simple) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 5,
                    children: [
                      if (m.characters.isNotEmpty)
                        _badge(
                          scheme,
                          context.l10n.charactersBadge(m.characters.length),
                          scheme.tertiary,
                        ),
                      if (m.vibes.isNotEmpty)
                        _badge(
                          scheme,
                          '${m.vibes.length} Vibe',
                          scheme.primary,
                        ),
                      if (m.loras.isNotEmpty)
                        _badge(
                          scheme,
                          '${m.loras.length} Lora',
                          scheme.secondary,
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          // 完整元数据入口
          if (m != null && !simple)
            _RawEntry(
              onTap: () {
                Navigator.of(context).push(
                  sharedAxisRoute(
                    MetadataDetailPage(
                      meta: m,
                      bytes: _imageBytes,
                      fileName: widget.fileName,
                    ),
                  ),
                );
              },
            ),
        ],
      ),
    );
  }

  Widget _badge(ColorScheme scheme, String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .16),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10.5,
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  // ---- 固定预览行(正/负) ----
  Widget _fixedRow(
    ColorScheme scheme, {
    required IconData icon,
    required String title,
    required String preview,
    required bool checked,
    required VoidCallback onTap,
    bool danger = false,
    Widget? footer,
  }) {
    final expanded = _expandedRows.contains(title);
    final textColor = danger ? scheme.error : scheme.onSurfaceVariant;
    // 与创作页 SectionCard 同一套手势分工:**整行点 = 展开/收起**,尾部
    // chevron 只是指示器(不接手势),勾选交给独立点击域的勾选框。
    return Material(
      color: context.raisedFill(scheme.surfaceContainer),
      shape: _cardShape(),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: () => setState(
              () => expanded
                  ? _expandedRows.remove(title)
                  : _expandedRows.add(title),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 13, 12),
              child: Row(
                children: [
                  Icon(
                    icon,
                    size: 20,
                    color: danger ? scheme.error : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: context.texts.bodyLarge!.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        // 展开后全文就在下面,单行预览留着只是重复。但不能直接
                        // 拿掉:行高一变,居中的图标 / 勾选 / 箭头会瞬移半行。
                        // 让它和全文走同一套 ExpandBody 反向折叠,整行高度连续
                        // 过渡,头部元素跟着滑而不是跳。
                        ExpandBody(
                          expanded: !expanded,
                          child: Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              preview,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: textColor,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  _copyButton(scheme, text: preview, what: title),
                  const SizedBox(width: 2),
                  // 勾选:自带点击域,不连带展开
                  InkResponse(
                    onTap: onTap,
                    radius: 22,
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: _checkBox(scheme, checked),
                    ),
                  ),
                  const SizedBox(width: 5),
                  AnimatedRotation(
                    turns: expanded ? .5 : 0,
                    duration: Motion.medium,
                    curve: Motion.emphasized,
                    child: Icon(
                      Icons.expand_more,
                      size: 22,
                      color: scheme.outline,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (footer != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
              child: footer,
            ),
          // 全文:可选中,给"只想抄其中几个 tag"的场景。放在可点击行之外 ——
          // SelectableText 要吃住长按/拖拽手势,套进 InkWell 会跟点击打架。
          ExpandBody(
            expanded: expanded,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 13),
              child: SelectableText(
                preview,
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.55,
                  color: textColor,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ---- 正向 section ----
  Widget _sectionsSection(ColorScheme scheme, List<PromptSection> rows) {
    final total = rows.length;
    final on = _posOn.length;
    final allOn = on == total;
    return _section(
      scheme,
      icon: Icons.notes,
      iconColor: scheme.primary,
      title: context.l10n.positivePrompt,
      count: '$on/$total',
      allOn: allOn,
      onToggleAll: () => setState(() {
        if (allOn) {
          _secOff.addAll([for (var i = 0; i < total; i++) i]);
        } else {
          _secOff.clear();
        }
      }),
      expanded: _secExpanded,
      onToggleExpand: () => setState(() => _secExpanded = !_secExpanded),
      action: _copyButton(
        scheme,
        text: _secRows == null
            ? rows.first.positive
            : joinSections(
                rows,
                rows.where((r) => r.isMain).firstOrNull?.positive ?? '',
                positive: true,
              ),
        what: context.l10n.positivePrompt,
        size: 28,
      ),
      child: Column(
        children: [
          _promptModeSeg(scheme),
          const SizedBox(height: 9),
          for (var i = 0; i < total; i++) ...[
            _itemRow(
              scheme,
              tag: rows[i].name,
              tagColor: scheme.primary,
              text: rows[i].positive,
              copyWhat: context.l10n.positivePrompt,
              checked: !_secOff.contains(i),
              onTap: () => setState(() {
                _secOff.contains(i) ? _secOff.remove(i) : _secOff.add(i);
              }),
            ),
            if (i != total - 1) const SizedBox(height: 9),
          ],
        ],
      ),
    );
  }

  // ---- 角色 section ----
  Widget _charSection(ColorScheme scheme, ImageMetadata m) {
    final total = m.characters.length;
    final allOn = _charChecked.length == total;
    // 整批一次算完,每行都重算一遍纯属浪费
    final positions = importPositions(m.characters);
    // AUTO 是整张图的档(官方 AI's Choice = use_coords false):坐标照写在元数据
    // 里,只是出图时模型不理会。徽章得跟着这个档走 —— 否则「AI 自选」出的图导回
    // 来,面板上凭空写着 C3(第一个角色的出生格心),用户从没摆过那一格;而勾进
    // 生成页后卡片上又是 AUTO,同一张图两边对不上。
    final autoPos = m.useCoords != true;
    return _section(
      scheme,
      icon: Icons.group,
      iconColor: scheme.tertiary,
      title: context.l10n.characterPrompts,
      count: '${_charChecked.length}/$total',
      allOn: allOn,
      onToggleAll: () => setState(() {
        if (allOn) {
          _charChecked.clear();
        } else {
          _charChecked
            ..clear()
            ..addAll([for (var i = 0; i < total; i++) i]);
        }
      }),
      expanded: _charExpanded,
      onToggleExpand: () => setState(() => _charExpanded = !_charExpanded),
      child: Column(
        children: [
          _overrideSeg(
            scheme,
            _charAppend,
            (v) => setState(() => _charAppend = v),
          ),
          const SizedBox(height: 9),
          for (var i = 0; i < total; i++) ...[
            // 站位跟着角色勾选一起导入,tag 只标站位 —— 「角色 N」是行序
            // 本身就看得出来的信息,占着位置反而把真正有用的格号挤窄。
            _itemRow(
              scheme,
              tag: autoPos ? 'AUTO' : positionChipLabel(positions[i]),
              tagColor: scheme.tertiary,
              text: m.characters[i].prompt,
              copyWhat: context.l10n.characterPrompts,
              checked: _charChecked.contains(i),
              onTap: () => setState(() {
                _charChecked.contains(i)
                    ? _charChecked.remove(i)
                    : _charChecked.add(i);
              }),
            ),
            if (i != total - 1) const SizedBox(height: 9),
          ],
        ],
      ),
    );
  }

  // ---- Vibe section ----
  Widget _vibeSection(ColorScheme scheme, ImageMetadata m) {
    final total = m.vibes.length;
    final importable = [
      for (var i = 0; i < total; i++)
        if (_vibeImportable(m, i)) i,
    ];
    final allOn =
        importable.isNotEmpty && _vibeChecked.length == importable.length;
    return _section(
      scheme,
      icon: Icons.palette_outlined,
      iconColor: scheme.primary,
      title: 'Vibe',
      count: '${_vibeChecked.length}/${importable.length}',
      allOn: allOn,
      // 一条都导不了时全选不给按(与生成设置区同口径)
      onToggleAll: importable.isEmpty
          ? null
          : () => setState(() {
              if (allOn) {
                _vibeChecked.clear();
              } else {
                _vibeChecked
                  ..clear()
                  ..addAll(importable);
              }
            }),
      expanded: _vibeExpanded,
      onToggleExpand: () => setState(() => _vibeExpanded = !_vibeExpanded),
      child: Column(
        children: [
          _overrideSeg(
            scheme,
            _vibeAppend,
            (v) => setState(() => _vibeAppend = v),
          ),
          const SizedBox(height: 9),
          for (var i = 0; i < total; i++) ...[
            _vibeRow(scheme, m, i),
            if (i != total - 1) const SizedBox(height: 9),
          ],
        ],
      ),
    );
  }

  Widget _vibeRow(ColorScheme scheme, ImageMetadata m, int i) {
    final v = m.vibes[i];
    final thumb = _vibeBytes[i];
    final importable = _vibeImportable(m, i);
    final checked = _vibeChecked.contains(i);
    final params = context.l10n.vibeParams(
      v.strength.toStringAsFixed(2),
      (v.informationExtracted ?? 1.0).toStringAsFixed(1),
    );
    final String sub;
    final moduleBlocked = _vibeModuleBlocked;
    if (moduleBlocked != null) {
      // 这条跟图本身无关,是当前模型没这功能 —— 写在行里,别让人对着一排灰掉的
      // Vibe 猜是不是图坏了
      sub = moduleBlocked;
    } else if (thumb != null) {
      sub = params;
    } else if (importable) {
      sub = context.l10n.encodingOnlyParams(params);
    } else if (v.encoding != null) {
      sub = context.l10n.encodingOnlyUnknown;
    } else {
      // needsLocalMatch:元数据里只有强度参数,既无原图也无编码
      sub = context.l10n.paramsOnlyCantImport;
    }
    return Opacity(
      opacity: importable ? 1 : .5,
      child: Container(
        padding: const EdgeInsets.all(9),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(11),
        ),
        child: Row(
          children: [
            StripeThumb(width: 42, height: 42, radius: 9, image: thumb),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Vibe ${i + 1}',
                    style: context.texts.bodyMedium!.copyWith(
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    sub,
                    style: mono(
                      context,
                      size: 10.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (importable)
              GestureDetector(
                onTap: () => setState(() {
                  checked ? _vibeChecked.remove(i) : _vibeChecked.add(i);
                }),
                child: _checkBox(scheme, checked, size: 20),
              )
            else
              Icon(Icons.block, size: 18, color: scheme.outline),
          ],
        ),
      ),
    );
  }

  // ---- 生成设置 section ----
  Widget _settingsSection(ColorScheme scheme, ImageMetadata m) {
    final unsupported = _settingsUnsupportedReason;
    final items = _settingItems;
    // 计数只算真能导的项:超出支持面的格子勾不上,算进分母会让「3/8」看着像漏勾了
    final selectable = items.where((e) => e.unsupportedReason == null).toList();
    final checkedCount = unsupported != null
        ? 0
        : selectable.where((e) => e.on).length;
    final allOn =
        unsupported == null &&
        selectable.isNotEmpty &&
        selectable.every((e) => e.on);
    return _section(
      scheme,
      icon: Icons.tune,
      iconColor: scheme.primary,
      title: context.l10n.genSettings,
      count: '$checkedCount/${selectable.length}',
      allOn: allOn,
      onToggleAll: unsupported != null || selectable.isEmpty
          ? null
          : () => setState(() {
              final target = !allOn;
              for (final e in selectable) {
                e.set(target);
              }
            }),
      expanded: _settingsExpanded,
      onToggleExpand: () =>
          setState(() => _settingsExpanded = !_settingsExpanded),
      child: unsupported != null
          ? InfoNote(
              context.l10n.unsupportedParams(unsupported),
              icon: Icons.warning_amber_rounded,
            )
          : LayoutBuilder(
              builder: (context, c) {
                const gap = 8.0;
                final w = (c.maxWidth - gap) / 2;
                return Wrap(
                  spacing: gap,
                  runSpacing: gap,
                  children: [
                    // 模型/Seed 值长,分辨率凑数也整行 —— 这样满字段时正好
                    // Steps+CFG / Rescale+Variety+ / Sampler+Scheduler 三对。
                    for (final e in items)
                      SizedBox(
                        width:
                            (e.label == 'Seed' ||
                                e.label == '模型' ||
                                e.label == '分辨率')
                            ? c.maxWidth
                            : w,
                        child: _settingTile(scheme, e),
                      ),
                  ],
                );
              },
            ),
    );
  }

  Widget _settingTile(ColorScheme scheme, _SettingSpec e) {
    final blocked = e.unsupportedReason != null;
    return Material(
      color: scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(11),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: blocked ? null : () => setState(() => e.set(!e.on)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 11),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _settingLabel(context.l10n, e.label),
                      style: TextStyle(fontSize: 10, color: scheme.outline),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      e.value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          mono(
                            context,
                            size: 13,
                            color: blocked ? scheme.outline : null,
                          ).copyWith(
                            decoration: blocked
                                ? TextDecoration.lineThrough
                                : null,
                            decorationThickness: 2,
                          ),
                    ),
                    // 只废掉这一格并说明原因,不牵连整组其它字段
                    if (blocked)
                      Text(
                        e.unsupportedReason!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10, color: scheme.error),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (e.label == 'Seed') ...[
                _copyButton(
                  scheme,
                  text: e.value,
                  what: context.l10n.seed,
                  done: context.l10n.copiedSeed(e.value),
                  size: 28,
                ),
                const SizedBox(width: 4),
              ],
              if (blocked)
                Icon(Icons.block, size: 18, color: scheme.outline)
              else
                _checkBox(scheme, e.on, size: 20),
            ],
          ),
        ),
      ),
    );
  }

  // ---- 通用小部件 ----

  /// 页面上各张卡的外形:16 圆角,浮卡样式描发丝边。
  ShapeBorder _cardShape() => RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(16),
    side: switch (context.skin.edge) {
      final edge? => BorderSide(color: edge),
      null => BorderSide.none,
    },
  );

  /// 复制按钮。整行 / 整格的点击是展开或勾选,复制单独一颗,自带点击域不抢它们。
  Widget _copyButton(
    ColorScheme scheme, {
    required String text,
    required String what,
    String? done,
    double size = 34,
  }) => IconButton(
    tooltip: context.l10n.copyWhat(what),
    onPressed: () async {
      await Clipboard.setData(ClipboardData(text: text));
      if (!mounted) return;
      hintSnack(
        context,
        done ?? context.l10n.copiedWhat(what),
        icon: Icons.check,
      );
    },
    style: IconButton.styleFrom(
      fixedSize: Size.square(size),
      minimumSize: Size.square(size),
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    iconSize: size >= 34 ? 18 : 16,
    color: scheme.onSurfaceVariant,
    icon: const Icon(Icons.content_copy),
  );

  Widget _checkBox(ColorScheme scheme, bool on, {double size = 22}) {
    return AnimatedContainer(
      duration: Motion.fast,
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: on ? scheme.primary : Colors.transparent,
        borderRadius: BorderRadius.circular(6),
        border: on ? null : Border.all(color: scheme.outline, width: 1.6),
      ),
      child: on
          ? Icon(Icons.check, size: size * 0.7, color: scheme.onPrimary)
          : null,
    );
  }

  /// 完全覆盖 / 额外添加 分段(滑块式,带切换动画)
  Widget _overrideSeg(
    ColorScheme scheme,
    bool append,
    ValueChanged<bool> onChanged, {
    List<String>? options,
  }) {
    options ??= [context.l10n.importReplace, context.l10n.importAppend];
    return Row(
      children: [
        Text(
          context.l10n.importMode,
          style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
        ),
        const Spacer(),
        _SlideSeg(
          options: options,
          index: append ? 1 : 0,
          onChanged: (i) => onChanged(i == 1),
        ),
      ],
    );
  }

  /// 可展开分组容器(头部:图标 + 标题 + 计数 + 全选 + 展开箭头)。
  Widget _section(
    ColorScheme scheme, {
    required IconData icon,
    required Color iconColor,
    required String title,
    required String count,
    required bool allOn,
    required VoidCallback? onToggleAll,
    required bool expanded,
    required VoidCallback onToggleExpand,
    required Widget child,
    Widget? action,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: context.raisedFill(scheme.surfaceContainer),
        borderRadius: BorderRadius.circular(16),
        border: context.edgeBorder,
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          InkWell(
            onTap: onToggleExpand,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 13, 13, 13),
              child: Row(
                children: [
                  Icon(icon, size: 20, color: iconColor),
                  const SizedBox(width: 10),
                  Text(
                    title,
                    style: context.texts.bodyLarge!.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Text(
                    count,
                    style: mono(context, size: 12.5, color: iconColor),
                  ),
                  const Spacer(),
                  if (action != null) ...[
                    // 按钮比勾选框高,压在勾选框的高度里,头部不因它变高
                    SizedBox(
                      width: 28,
                      height: 22,
                      child: OverflowBox(maxHeight: 28, child: action),
                    ),
                    const SizedBox(width: 8),
                  ],
                  GestureDetector(
                    onTap: onToggleAll,
                    child: _checkBox(scheme, allOn),
                  ),
                  const SizedBox(width: 10),
                  AnimatedRotation(
                    turns: expanded ? 0.5 : 0,
                    duration: Motion.fast,
                    child: Icon(
                      Icons.expand_more,
                      size: 22,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
          AnimatedCrossFade(
            firstChild: const SizedBox(width: double.infinity),
            secondChild: Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 13),
              child: child,
            ),
            crossFadeState: expanded
                ? CrossFadeState.showSecond
                : CrossFadeState.showFirst,
            duration: Motion.fast,
          ),
        ],
      ),
    );
  }

  /// 角色行:标签 chip + 文本 + 勾选。
  Widget _itemRow(
    ColorScheme scheme, {
    required String tag,
    required Color tagColor,
    required String text,
    required bool checked,
    required VoidCallback onTap,
    String? copyWhat,
  }) {
    final copyable = copyWhat != null && text.isNotEmpty;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        // 带复制钮时上下各让 4:28 高的按钮正好补回来,行高不变
        padding: EdgeInsets.symmetric(
          horizontal: 11,
          vertical: copyable ? 7 : 11,
        ),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(11),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: tagColor.withValues(alpha: .16),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                tag,
                style: TextStyle(
                  fontSize: 10.5,
                  color: tagColor,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                text.isEmpty ? context.l10n.emptyParen : text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
              ),
            ),
            if (copyable) ...[
              const SizedBox(width: 4),
              _copyButton(scheme, text: text, what: copyWhat, size: 28),
              const SizedBox(width: 4),
            ] else
              const SizedBox(width: 8),
            _checkBox(scheme, checked, size: 20),
          ],
        ),
      ),
    );
  }

  // ---- 底部栏 ----
  Widget _bottomBar(ColorScheme scheme) {
    final reverse = _reverseTags != null;
    final showCta = reverse || _meta != null;
    return Docked(
      child: ColoredBox(
        color: context.raisedFill(Colors.transparent),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 9, 14, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _useAsRow(scheme, reverse: reverse),
                if (showCta) ...[
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 54,
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: _acting
                          ? null
                          : (reverse
                                ? (_useReverse ? _importReverse : null)
                                : (_hasAnySelection ? _import : null)),
                      icon: const Icon(Icons.download, size: 22),
                      label: Text(
                        context.l10n.importSelected,
                        style: const TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 四个「用作」按钮一行(反推结果页不重复提供「反推」)。
  /// [onPage]:直接压在页面上(不在底栏里)。
  Widget _useAsRow(
    ColorScheme scheme, {
    required bool reverse,
    bool onPage = false,
  }) {
    return Row(
      children: [
        _useAsBtn(
          scheme,
          Icons.image_outlined,
          context.l10n.img2img,
          _useAsImg2img,
          blocked: _moduleBlocked(GenModule.img2img),
          onPage: onPage,
        ),
        const SizedBox(width: 8),
        _useAsBtn(
          scheme,
          Icons.palette_outlined,
          'Vibe',
          _useAsVibe,
          blocked: _moduleBlocked(GenModule.vibe),
          onPage: onPage,
        ),
        const SizedBox(width: 8),
        _useAsBtn(
          scheme,
          Icons.face_retouching_natural,
          context.l10n.useAsReference,
          _useAsCharRef,
          blocked: _moduleBlocked(GenModule.charRef),
          onPage: onPage,
        ),
        if (!reverse) ...[
          const SizedBox(width: 8),
          // 反推走 Bot 的 tagger 服务,产出只是一串提示词,跟当前出图模型
          // 没有关系 —— 不跟着上面三个一起禁。
          _useAsBtn(scheme, Icons.auto_awesome, '反推', _reverse, onPage: onPage),
        ],
      ],
    );
  }

  Widget _useAsBtn(
    ColorScheme scheme,
    IconData icon,
    String label,
    VoidCallback onTap, {
    String? blocked,
    bool onPage = false,
  }) {
    final off = blocked != null;
    return Expanded(
      child: Lifted(
        radius: onPage ? BorderRadius.circular(13) : null,
        enabled: onPage,
        child: Material(
          color: onPage
              ? context.raisedFill(scheme.surfaceContainerHigh)
              : scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(13),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            // 禁用态不做成死按钮 —— 格子太小塞不下原因,点一下用提示条讲清楚,
            // 比一个按下去毫无反应的灰按钮好懂。
            onTap: _acting
                ? null
                : (off
                      ? () => hintSnack(context, blocked, icon: Icons.block)
                      : onTap),
            child: SizedBox(
              height: 58,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    icon,
                    size: 22,
                    color: off ? scheme.outline : scheme.primary,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: off ? scheme.outline : scheme.onSurface,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _sourceLabel(ImageSourceType t) => switch (t) {
    ImageSourceType.novelai => 'NovelAI',
    ImageSourceType.stableDiffusion => 'Stable Diffusion',
    ImageSourceType.comfyui => 'ComfyUI',
    ImageSourceType.unknown => context.l10n.unknownSource,
  };
}

/// 顶卡右侧「完整元数据」竖分栏入口。
class _RawEntry extends StatelessWidget {
  const _RawEntry({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: 60,
        padding: const EdgeInsets.symmetric(vertical: 6),
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: scheme.outlineVariant)),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.data_object, size: 24, color: scheme.primary),
            const SizedBox(height: 4),
            Text(
              context.l10n.fullMetadataTwoLine,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 10,
                height: 1.25,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 设置项的显示名。label 同时是记勾选的存档键,只在显示时换成译文。
String _settingLabel(AppLocalizations l, String label) => switch (label) {
  '模型' => l.model,
  '分辨率' => l.resolution,
  'Steps' => l.importSteps,
  'CFG' => l.importCfg,
  'CFG Rescale' => l.cfgRescale,
  'Variety+' => l.varietyPlus,
  'Sampler' => l.importSampler,
  'Scheduler' => l.importScheduler,
  'Seed' => l.importSeed,
  _ => label,
};

class _SettingSpec {
  _SettingSpec(
    this.label,
    this.value,
    this.on,
    this._setter, {
    this.unsupportedReason,
  });
  final String label;
  final String value;

  /// 该项超出本机支持面时的原因(采样器不在白名单、步数超范围…)。
  /// 有值 = 这一格禁选并显示原因,只废掉这一项,不牵连整组其它字段。
  final String? unsupportedReason;
  bool on;
  final void Function(bool) _setter;
  void set(bool v) {
    on = v;
    _setter(v);
  }
}

/// 滑块式分段控件:选中态是一块滑动的圆角指示块(AnimatedPositioned),
/// 文字颜色随之渐变,切换带触感。
class _SlideSeg extends StatelessWidget {
  const _SlideSeg({
    required this.options,
    required this.index,
    required this.onChanged,
  });

  final List<String> options;
  final int index;
  final ValueChanged<int> onChanged;

  /// 每格宽度,按「完全覆盖」这种四字标签定。
  static const double _optWidth = 76;
  static const double _height = 30;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      padding: const EdgeInsets.all(2.5),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(9),
      ),
      child: SizedBox(
        width: _optWidth * options.length,
        height: _height,
        child: Stack(
          children: [
            AnimatedPositioned(
              duration: Motion.medium,
              curve: Motion.emphasized,
              left: index * _optWidth,
              top: 0,
              bottom: 0,
              width: _optWidth,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: scheme.primary,
                  borderRadius: BorderRadius.circular(7),
                ),
              ),
            ),
            Row(
              children: [
                for (var i = 0; i < options.length; i++)
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      if (i == index) return;
                      Haptics.selection();
                      onChanged(i);
                    },
                    child: SizedBox(
                      width: _optWidth,
                      height: _height,
                      child: Center(
                        child: AnimatedDefaultTextStyle(
                          duration: Motion.medium,
                          curve: Motion.standard,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: i == index
                                ? scheme.onPrimary
                                : scheme.onSurfaceVariant,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(options[i], maxLines: 1),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// AI 反推弹窗:选反推模型(当前仅一个)→ 开始反推 → 成功后 pop 返回标签串。
/// 走 Bot 后端 `/api/wd-tagger`(转发 HuggingFace tagger Space)。
class _ReverseDialog extends ConsumerStatefulWidget {
  const _ReverseDialog({required this.bytes});
  final Uint8List bytes;

  @override
  ConsumerState<_ReverseDialog> createState() => _ReverseDialogState();
}

class _ReverseDialogState extends ConsumerState<_ReverseDialog> {
  bool _running = false;
  String? _error;
  int _model = 0; // 预留多模型;当前仅一个

  Future<void> _start() async {
    setState(() {
      _running = true;
      _error = null;
    });
    try {
      final session = await ref.read(botSessionProvider.future);
      if (session == null) {
        throw Exception('暂未开放');
      }
      final b64 = base64Encode(widget.bytes);
      final r = await ref
          .read(backendClientProvider)
          .wdTagger(sessionId: session.sessionId, imageBase64: b64);
      if (!r.success || r.tags.isEmpty) {
        throw Exception(r.message.isNotEmpty ? r.message : '反推失败,请稍后重试');
      }
      if (!mounted) return;
      Navigator.of(context).pop(r.tags);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _running = false;
        _error = '$e'.replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return AlertDialog(
      title: const Text('AI 反推'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '选择反推模型',
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 10),
            _modelOption(
              scheme,
              0,
              'pixai-tagger',
              'Danbooru 标签体系 · 识别角色 / 画风 / 通用标签',
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.error_outline, size: 16, color: scheme.error),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _error!,
                      style: TextStyle(fontSize: 12, color: scheme.error),
                    ),
                  ),
                ],
              ),
            ],
            if (_running) ...[
              const SizedBox(height: 14),
              Row(
                children: [
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    '反推中,请稍候…',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _running ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _running ? null : _start,
          child: const Text('开始反推'),
        ),
      ],
    );
  }

  Widget _modelOption(ColorScheme scheme, int index, String name, String desc) {
    final selected = _model == index;
    final solid = selected && context.skin.float;
    return Material(
      color: selected
          ? (solid
                ? scheme.primary
                : scheme.primaryContainer.withValues(alpha: .35))
          : scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: _running ? null : () => setState(() => _model = index),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
          child: Row(
            children: [
              Icon(
                selected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                size: 20,
                color: selected
                    ? (solid ? scheme.onPrimary : scheme.primary)
                    : scheme.outline,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      style: context.texts.bodyMedium!.copyWith(
                        fontWeight: FontWeight.w600,
                        color: solid ? scheme.onPrimary : null,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      desc,
                      style: TextStyle(
                        fontSize: 11,
                        color: solid
                            ? scheme.onPrimary.withValues(alpha: .8)
                            : scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
