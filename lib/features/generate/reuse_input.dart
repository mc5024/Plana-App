/// 图库里一张图的参数快照([ResultImage.input])整份填回创作页的当前画布 ——
/// 「这张图是怎么出的」就是这几样:提示词、分区、角色、预设、模型和采样参数、
/// Vibe、LoRA、Krea 风格参考。
///
/// **不动的**:
/// - 底图 / 重绘 / 角色参考:这些是画布上手头的素材,不是这张图的「数据」。
///   AI 助手出图时本来就不带角色参考和底图,照快照填会把用户挂着的悄悄清掉。
/// - 种子:跟读图导入同一个开关([ImportPrefs.useSeed]),没开就留着画布现在那个。
/// - 快照模型下看不见的模块:出图时被剥离层清空了([stripHiddenModules]),
///   快照里的「空」不代表这张图没有,留着画布原来那份。
/// - NSFW、张数、面板开合这些全局设置。
library;

import 'canvas_models.dart';
import 'gen_modules.dart';
import 'models.dart';
import 'prompt_sections.dart' show importSectionsInto;
import 'section_layout.dart' show sectionLayoutMatches;

/// 把 [input] 填进 [current],返回新的创作状态。[seed] 为 null = 种子不动。
GenerateState reuseInputInto(
  GenerateState current,
  GenerateState input,
  GenModuleSettings modules, {
  String? seed,
  required String Function() newId,
}) {
  final model = input.params.model;
  bool on(GenModule m) => modules.isVisibleFor(m, model);
  final cur = CanvasPrompts.of(current);
  var next = CanvasPrompts.of(input).copyWith(
    charRefs: cur.charRefs,
    img2img: cur.img2img,
    inpaint: cur.inpaint,
  );
  if (!on(GenModule.character)) {
    next = next.copyWith(characters: cur.characters, useCoords: cur.useCoords);
  }
  if (!on(GenModule.vibe)) {
    next = next.copyWith(vibes: cur.vibes, normalizeVibe: cur.normalizeVibe);
  }
  if (!on(GenModule.kreaStyleRef)) {
    next = next.copyWith(
      kreaStyleRefs: cur.kreaStyleRefs,
      kreaStyleRefWeight: cur.kreaStyleRefWeight,
    );
  }
  if (!on(loraModuleOf(model))) {
    // 留着的那份按换模型的规矩换底模,别把另一边库的 LoRA 挂在这个模型上
    final swapped = current.withLoraBaseOf(model);
    next = next.copyWith(loras: swapped.loras, loraMem: swapped.loraMem);
  }
  var s = next.applyTo(current);
  final hires = on(GenModule.hires) ? s.params.hires : current.params.hires;
  s = s.copyWith(
    params: s.params.copyWith(seed: seed ?? current.params.seed, hires: hires),
  );

  // 快照里分区已拼进主提示词;拼出来对得上就照原样拆回几格(同读图导入)
  final rows = input.composedSections;
  if (rows.length > 1 &&
      sectionLayoutMatches(rows, input.prompt, positive: true)) {
    final negOk = sectionLayoutMatches(
      rows,
      input.negativePrompt,
      positive: false,
    );
    s = importSectionsInto(
      s,
      [for (final r in rows) negOk ? r : r.copyWith(negative: '')],
      mainNegative: negOk
          ? rows.where((x) => x.isMain).firstOrNull?.negative ?? ''
          : input.negativePrompt,
      append: false,
      newId: newId,
    );
  }
  return s;
}
