import '../../core/util/prompt_convert.dart' show convertSdToNai;
import '../generate/auto_text.dart' show AutoTextChar, stripAutoText;
import '../generate/models.dart' show GenerateState;
import '../generate/prompt_presets.dart' show PromptPreset, detectPromptPreset;
import '../generate/section_layout.dart'
    show decodeSectionLayout, sectionLayoutMatches;
import '../import/image_metadata.dart';
import 'tag_models.dart' show TagCategory;

/// 灵感库编辑页「读图填词」:从导进来的图里认出能填进条目的提示词。
///
/// **只读图自己带着的信息** —— PNG / WebP 元数据(NovelAI / SD / ComfyUI)和
/// 图库记录的参数快照,不走 AI 反推:反推是猜,元数据是原文。
///
/// 一张图里常常不止一段能用的词:整段主提示词、本 app 存的分区(画风那一格
/// 会标出来)、V4+ 的各个角色提示词。全部列成候选,按条目类别挑一个默认的
/// (见 [ImagePrompt.preferred]),用户在卡上还能换。

/// 这些词是从哪读到的。
enum ImagePromptOrigin { novelai, stableDiffusion, comfyui, history }

/// 候选的种类:整段 / 分区 / 角色。
enum PromptPickKind { main, section, character }

/// 一段候选提示词。正负向都已是编辑器口径(NAI 权重语法、剥掉了自动加的
/// 质量词预设和 `teXt:` 块),原样填进输入框即可。
class PromptPick {
  const PromptPick({
    required this.kind,
    required this.positive,
    this.negative = '',
    this.name = '',
    this.number = 0,
    this.artist = false,
  });

  final PromptPickKind kind;
  final String positive;
  final String negative;

  /// 分区名 / 角色卡名(图库快照才有角色名);空 = 没名字,界面按序号叫。
  final String name;

  /// 角色是第几个(从 1 数),分区是第几格;整段为 0。
  final int number;

  /// 分区是从灵感库「画风」类加进去的那一格。
  final bool artist;
}

/// 一张图读出来的全部候选。
class ImagePrompt {
  const ImagePrompt({
    required this.origin,
    required this.picks,
    required this.preferred,
    this.preset,
    this.converted = false,
  });

  final ImagePromptOrigin origin;

  /// 非空。顺序:整段 → 分区 → 角色。
  final List<PromptPick> picks;

  /// 按条目类别默认选中的那一个(见 [preferredPromptPick])。
  final int preferred;

  /// 从整段里剥掉的质量词 / 负面预设;没认出(或不是 NAI 图)为 null。
  final PromptPreset? preset;

  /// 原文是 SD 的权重写法,已经转成了 NAI 的(编辑器存的始终是 NAI 语法)。
  final bool converted;
}

/// 按条目类别挑默认候选:角色类先拿第一个角色提示词,画风类先拿画风那一格,
/// 都没有(以及别的类别)拿整段。
int preferredPromptPick(List<PromptPick> picks, TagCategory cat) {
  var i = -1;
  if (cat == TagCategory.character) {
    i = picks.indexWhere((p) => p.kind == PromptPickKind.character);
  } else if (cat == TagCategory.artist) {
    i = picks.indexWhere((p) => p.kind == PromptPickKind.section && p.artist);
  }
  if (i >= 0) return i;
  final main = picks.indexWhere((p) => p.kind == PromptPickKind.main);
  return main >= 0 ? main : 0;
}

/// 图片元数据 → 候选。没有一段能用的词返回 null。
///
/// [presets] 用来认出 NAI 图拼进去的质量词 / 负面档并剥回去(同读图导入的
/// 口径,见 `detectPromptPreset`:正负两边都剥得掉才算,宁漏不错)。
ImagePrompt? imagePromptFromMetadata(
  ImageMetadata m, {
  required TagCategory cat,
  List<PromptPreset> presets = const [],
}) {
  final a1111 = m.promptSyntax == PromptSyntax.a1111;
  String prep(String s) => (a1111 ? convertSdToNai(s) : s).trim();

  var positive = prep(
    stripAutoText(
      m.prompt,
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
    ),
  );
  var negative = prep(m.negativePrompt);

  PromptPreset? preset;
  if (m.isNovelAI && presets.isNotEmpty) {
    final hit = detectPromptPreset(
      presets,
      positive,
      negative,
      hintQt: m.tagHintQt,
      hintUcPreset: m.tagHintUcPreset,
    );
    if (hit != null) {
      positive = hit.positive.trim();
      negative = hit.negative.trim();
      preset = hit.preset;
    }
  }

  final picks = <PromptPick>[
    if (positive.isNotEmpty)
      PromptPick(
        kind: PromptPickKind.main,
        positive: positive,
        negative: negative,
      ),
  ];

  // 本 app 出的图带着分区原文;拼回去和整段对得上才用(对不上说明中间被
  // 改过,比如 NSFW 开关夹进去的词,那时只给整段)。
  final rows = decodeSectionLayout(m.sectionLayout);
  if (rows != null &&
      rows.length > 1 &&
      positive.isNotEmpty &&
      sectionLayoutMatches(rows, positive, positive: true)) {
    final negOk = sectionLayoutMatches(rows, negative, positive: false);
    var n = 0;
    for (final r in rows) {
      n++;
      if (r.positive.trim().isEmpty) continue;
      picks.add(
        PromptPick(
          kind: PromptPickKind.section,
          positive: r.positive.trim(),
          negative: negOk ? r.negative.trim() : '',
          name: r.name.trim(),
          number: n,
          artist: r.artist,
        ),
      );
    }
  }

  for (final (i, c) in m.characters.indexed) {
    final p = prep(c.prompt);
    if (p.isEmpty) continue;
    picks.add(
      PromptPick(
        kind: PromptPickKind.character,
        positive: p,
        negative: prep(c.uc ?? ''),
        number: i + 1,
      ),
    );
  }

  if (picks.isEmpty) return null;
  return ImagePrompt(
    origin: switch (m.sourceType) {
      ImageSourceType.stableDiffusion => ImagePromptOrigin.stableDiffusion,
      ImageSourceType.comfyui => ImagePromptOrigin.comfyui,
      _ => ImagePromptOrigin.novelai,
    },
    picks: picks,
    preferred: preferredPromptPick(picks, cat),
    preset: preset,
    converted:
        a1111 &&
        (convertSdToNai(m.prompt) != m.prompt ||
            convertSdToNai(m.negativePrompt) != m.negativePrompt),
  );
}

/// 图库记录的参数快照 → 候选。快照里存的就是编辑器原文(预设、NSFW 词都是
/// 发请求时才拼的),不用剥;角色还带着卡名。没有一段能用的词返回 null。
ImagePrompt? imagePromptFromSnapshot(
  GenerateState s, {
  required TagCategory cat,
}) {
  final positive = s.prompt.trim();
  final picks = <PromptPick>[
    if (positive.isNotEmpty)
      PromptPick(
        kind: PromptPickKind.main,
        positive: positive,
        negative: s.negativePrompt.trim(),
      ),
  ];
  final rows = s.composedSections;
  if (rows.length > 1) {
    var n = 0;
    for (final r in rows) {
      n++;
      if (r.positive.trim().isEmpty) continue;
      picks.add(
        PromptPick(
          kind: PromptPickKind.section,
          positive: r.positive.trim(),
          negative: r.negative.trim(),
          name: r.name.trim(),
          number: n,
          artist: r.artist,
        ),
      );
    }
  }
  var n = 0;
  for (final c in s.characters) {
    if (!c.enabled) continue;
    n++;
    if (c.positive.trim().isEmpty) continue;
    picks.add(
      PromptPick(
        kind: PromptPickKind.character,
        positive: c.positive.trim(),
        negative: c.negative.trim(),
        name: c.name.trim(),
        number: n,
      ),
    );
  }
  if (picks.isEmpty) return null;
  return ImagePrompt(
    origin: ImagePromptOrigin.history,
    picks: picks,
    preferred: preferredPromptPick(picks, cat),
  );
}
