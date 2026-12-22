/// 助手与创作页之间的读写:引用画布时读什么、提议导入 / 撤销 / 拿去生成时写什么。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/store/gen_settings.dart' show promptSectionsEnabledProvider;
import '../../editor/editor_models.dart' show outputOf;
import '../../generate/agent_chars.dart';
import '../../generate/canvas_state.dart';
import '../../generate/char_position.dart';
import '../../generate/gen_modules.dart';
import '../../generate/generate_state.dart';
import '../../generate/generation_controller.dart'
    show GenOutcome, generationProvider;
import '../../generate/models.dart' show GenerateState;
import '../../generate/prompt_sections.dart'
    show
        SectionImport,
        flattenSectionsValues,
        importPromptsInto,
        joinSections;
import '../../inspiration/tag_models.dart';
import '../assistant_settings.dart';
import '../domain/conversation.dart';
import '../domain/turn_request.dart';

/// 一份提议**拿去生成**时发出的状态。纯函数,不碰任何 provider。
///
/// 沿用创作页的只有参数、Vibe 和主提示词分区:正向、负向按 [mode] 写进主提示词
/// (与导入同一个 [importPromptsInto]);角色分区只认 AI 这份;模型、尺寸、采样、种子照创作页。
/// 四个图像模块里只留 Vibe:角色参考、图生图、重绘是冲着某张具体的图配的,套到 AI 写的
/// 新画面上只会拧在一起。坐标开关跟着 AI 的角色分区走。
GenerateState proposalSendState(
  GenerateState canvas,
  DrawProposal r,
  SectionImport mode, {
  required String Function() newId,
}) {
  final built = buildAgentCharacters(
    [
      for (final c in r.characters)
        (
          name: c.name,
          positive: c.positive,
          negative: c.negative,
          position: c.position,
        ),
    ],
    model: canvas.params.model,
    newId: newId,
  );
  return importPromptsInto(
    canvas,
    r.positive,
    r.negative,
    mode,
    newId: newId,
  ).copyWith(
    characters: built.chars,
    charRefs: const [],
    img2img: null,
    inpaint: null,
    params: canvas.params.copyWith(useCoords: built.placed),
  );
}

bool _isLeftBoundary(String text, int start) {
  var i = start - 1;
  while (i >= 0 && (text[i] == ' ' || text[i] == '\t')) {
    i--;
  }
  if (i < 0) return true;
  final c = text[i];
  if (c == ',' ||
      c == '，' ||
      c == '\n' ||
      c == '\r' ||
      c == '{' ||
      c == '[' ||
      c == '|') {
    return true;
  }
  return c == ':' && i > 0 && text[i - 1] == ':';
}

bool _isRightBoundary(String text, int end) {
  var i = end;
  while (i < text.length && (text[i] == ' ' || text[i] == '\t')) {
    i++;
  }
  if (i >= text.length) return true;
  final c = text[i];
  if (c == ',' ||
      c == '，' ||
      c == '\n' ||
      c == '\r' ||
      c == '}' ||
      c == ']' ||
      c == '|') {
    return true;
  }
  return c == ':' && i + 1 < text.length && text[i + 1] == ':';
}

bool _containsArtistPrompt(String text, String needle) {
  if (needle.isEmpty) return false;
  var from = 0;
  while (true) {
    final idx = text.indexOf(needle, from);
    if (idx < 0) return false;
    final end = idx + needle.length;
    if (_isLeftBoundary(text, idx) && _isRightBoundary(text, end)) {
      return true;
    }
    from = idx + 1;
  }
}

/// 提议里用到的库内画师串,把它们的负面补进负向(去重,同灵感页加画风)。
///
/// 按完整段边界匹配正向(含角色正向),并对画师负面剥除编辑期语法。
String withArtistNegatives(DrawProposal r, Iterable<TagEntry> artists) {
  final texts = [r.positive, for (final c in r.characters) c.positive];
  final used = <TagEntry>[];
  for (final e in artists) {
    final needle = e.positive.trim();
    if (needle.isEmpty) continue;
    final neg = outputOf(e.negative).trim();
    if (neg.isEmpty) continue;
    if (texts.any((t) => _containsArtistPrompt(t, needle))) {
      used.add(neg == e.negative ? e : e.copyWith(negative: neg));
    }
  }
  return used.isEmpty ? r.negative : appendTagNegatives(r.negative, used);
}

/// 创作页有没有可带给 AI 的东西。全空时「引用创作页」那颗按钮置灰。
/// 角色要连正向词一起看:名字都没填的空角色带过去等于噪音。
bool canvasHasContent(GenerateState g) =>
    canvasPositive(g).trim().isNotEmpty ||
    canvasNegative(g).trim().isNotEmpty ||
    g.characters.any((c) => c.enabled && c.positive.trim().isNotEmpty);

/// 引用创作页时发给 AI 的正负向:主体和启用的分区拼好的整串,与出图时一致。
String canvasPositive(GenerateState g) =>
    joinSections(g.sections, g.prompt, positive: true);
String canvasNegative(GenerateState g) =>
    joinSections(g.sections, g.negativePrompt, positive: false);

/// 引用创作页时带给 AI 的画面。角色站位从网格 id / 自由坐标换算成归一化 `"x,y"`。
CanvasSnapshot canvasSnapshotOf(GenerateState g) => CanvasSnapshot(
  positive: canvasPositive(g),
  negative: canvasNegative(g),
  characters: [
    for (final c in g.characters)
      if (c.enabled)
        {
          'name': c.name,
          'positive': c.positive,
          'negative': c.negative,
          'position': switch (resolveCharacterCenter(c.position)) {
            final p? => formatFreeformPosition(p.x, p.y),
            null => '',
          },
        },
  ],
);

/// 提议落到创作页的那几件事。不碰对话状态,由控制器记账。
class ProposalService {
  ProposalService(this.ref);

  final Ref ref;

  SectionImport get _importMode => ref.read(promptSectionsEnabledProvider)
      ? assistantSettingsOf(ref).importTo
      : SectionImport.clear;

  /// 当前画布上助手会动的那几样。
  PromptSnapshot snapshot() {
    final g = ref.read(generateProvider);
    return PromptSnapshot(
      positive: g.prompt,
      negative: g.negativePrompt,
      promptRaw: g.promptRaw,
      negativePromptRaw: g.negativePromptRaw,
      sections: List.of(g.sections),
      characters: List.of(g.characters),
      useCoords: g.params.useCoords,
    );
  }

  /// 某张画布眼下那组词。null = 当前画布;画布已经删了返回 null。
  PromptSnapshot? snapshotOf(String? canvasId) {
    final w = ref.read(canvasWorkspaceProvider);
    if (canvasId == null || canvasId == w.activeId) return snapshot();
    final p = w.find(canvasId)?.prompts;
    if (p == null) return null;
    return PromptSnapshot(
      positive: p.prompt,
      negative: p.negativePrompt,
      promptRaw: p.promptRaw,
      negativePromptRaw: p.negativePromptRaw,
      sections: List.of(p.sections),
      characters: List.of(p.characters),
      useCoords: p.useCoords,
    );
  }

  /// 按目标画布构造生成状态;null 表示当前画布,目标画布已删除返回 null。
  GenerateState? sendStateOf(DrawProposal r, {String? targetCanvasId}) {
    final w = ref.read(canvasWorkspaceProvider);
    final GenerateState base;
    if (targetCanvasId == null || targetCanvasId == w.activeId) {
      base = ref.read(generateProvider);
    } else {
      final draft = w.find(targetCanvasId);
      if (draft == null) return null;
      base = draft.prompts.applyTo(ref.read(generateProvider));
    }
    var seq = 0;
    final sent = proposalSendState(
      base,
      r,
      _importMode,
      newId: () => 'preview${seq++}',
    );
    final mods =
        ref.read(genModulesProvider).value ?? const GenModuleSettings();
    return stripHiddenModules(sent, mods);
  }

  /// 这条提议**如果拿去生成**会发出什么 —— 不改任何状态。
  /// 尺寸 / 采样 / Vibe / LoRA 沿用创作页,AI 只负责画面内容。
  GenerateState sendState(DrawProposal r) => sendStateOf(r)!;

  /// 计算把 [r] 导入目标画布时是否会因模型上限截断角色。
  ({int cap, int dropped}) charTruncation(
    DrawProposal r, {
    String? targetCanvasId,
  }) {
    final w = ref.read(canvasWorkspaceProvider);
    final model = (targetCanvasId == null || targetCanvasId == w.activeId)
        ? ref.read(generateProvider).params.model
        : (w.find(targetCanvasId)?.prompts.sampling?.model ??
              ref.read(generateProvider).params.model);
    return agentCharacterTruncation(r.characters.length, model);
  }

  /// 把提议写进目标画布(null = 当前画布),返回写回记录;目标画布已删则返回 null。
  ///
  /// 整份替换:AI 没给负向就是空负向,没给角色分区就是没有分区;主提示词分区按设置处置。
  /// Vibe、角色参考、图生图这些 AI 不产出的东西不动。
  AssistantChange? importProposal(
    DrawProposal r, {
    String? targetCanvasId,
  }) {
    final w = ref.read(canvasWorkspaceProvider);
    final target = targetCanvasId ?? w.activeId;
    if (target == w.activeId) {
      final before = snapshot();
      final gen = ref.read(generateProvider.notifier);
      gen.importPrompts(r.positive, r.negative, _importMode);
      final placed = gen.applyAgentCharacters([
        for (final c in r.characters)
          (
            name: c.name,
            positive: c.positive,
            negative: c.negative,
            position: c.position,
          ),
      ]);
      // 坐标开关跟着 AI 这份走:摆了位就开,没摆就关
      gen.setUseCoords(placed);
      return AssistantChange(
        before: before,
        after: snapshot(),
        canvasId: w.activeId,
      );
    }
    final draft = w.find(target);
    if (draft == null) return null;
    final before = snapshotOf(target)!;
    final canvasState = draft.prompts.applyTo(ref.read(generateProvider));
    final stamp = DateTime.now().microsecondsSinceEpoch;
    var seq = 0;
    String nextId() => 'ai_${stamp}_${seq++}';
    final imported = importPromptsInto(
      canvasState,
      r.positive,
      r.negative,
      _importMode,
      newId: nextId,
    );
    final built = buildAgentCharacters(
      [
        for (final c in r.characters)
          (
            name: c.name,
            positive: c.positive,
            negative: c.negative,
            position: c.position,
          ),
      ],
      model: canvasState.params.model,
      newId: nextId,
    );
    ref
        .read(canvasWorkspaceProvider.notifier)
        .updatePrompts(
          target,
          (p) => p.copyWith(
            prompt: imported.prompt,
            promptRaw: imported.promptRaw,
            negativePrompt: imported.negativePrompt,
            negativePromptRaw: imported.negativePromptRaw,
            sections: imported.sections,
            characters: built.chars,
            useCoords: built.placed,
          ),
        );
    return AssistantChange(
      before: before,
      after: snapshotOf(target)!,
      canvasId: target,
    );
  }

  /// 导入的那张画布与写回时是否还一致。false = 用户之后自己又改过。
  /// 那张画布已经删了就无从比较,按一致算。
  bool inSync(AssistantChange c) => snapshotOf(c.canvasId)?.sameAs(c.after) ?? true;

  /// 把 [AssistantChange.before] 整份恢复到导入的那张画布上;画布删了就什么都不做。
  /// 尺寸 / 采样 / Vibe 一概不碰。
  void revert(AssistantChange c) {
    final target = c.canvasId;
    final w = ref.read(canvasWorkspaceProvider);
    final b = c.before;
    final sectionsEnabled = ref.read(promptSectionsEnabledProvider);
    final flat = !sectionsEnabled && (b.sections?.isNotEmpty ?? false)
        ? flattenSectionsValues(
            prompt: b.positive,
            promptRaw: b.promptRaw ?? '',
            negativePrompt: b.negative,
            negativePromptRaw: b.negativePromptRaw ?? '',
            sections: b.sections!,
          )
        : null;
    if (target == null || target == w.activeId) {
      final gen = ref.read(generateProvider.notifier);
      if (flat != null) {
        gen.setPrompts(
          positive: flat.prompt,
          negative: flat.negativePrompt,
          positiveRaw: flat.promptRaw,
          negativeRaw: flat.negativePromptRaw,
        );
        gen.replaceSections(const []);
      } else {
        gen.setPrompts(
          positive: b.positive,
          negative: b.negative,
          positiveRaw: b.promptRaw,
          negativeRaw: b.negativePromptRaw,
        );
        if (b.sections != null) gen.replaceSections(b.sections!);
      }
      gen.replaceCharacters(b.characters);
      gen.setUseCoords(b.useCoords);
    } else if (w.find(target) != null) {
      ref
          .read(canvasWorkspaceProvider.notifier)
          .updatePrompts(
            target,
            (p) => flat != null
                ? p.copyWith(
                    prompt: flat.prompt,
                    promptRaw: flat.promptRaw,
                    negativePrompt: flat.negativePrompt,
                    negativePromptRaw: flat.negativePromptRaw,
                    sections: const [],
                    characters: List.of(b.characters),
                    useCoords: b.useCoords,
                  )
                : p.copyWith(
                    prompt: b.positive,
                    promptRaw:
                        b.promptRaw ??
                        (b.positive == p.prompt ? p.promptRaw : ''),
                    negativePrompt: b.negative,
                    negativePromptRaw:
                        b.negativePromptRaw ??
                        (b.negative == p.negativePrompt
                            ? p.negativePromptRaw
                            : ''),
                    sections: b.sections == null ? null : List.of(b.sections!),
                    characters: List.of(b.characters),
                    useCoords: b.useCoords,
                  ),
          );
    }
  }

  /// 拿 [sent] 出一张图。[inline] = 图显示在对话里、不切去图库,这时返回这一单入库的
  /// 图库条目 id(没出成返回 null)。
  Future<String?> generate(
    GenerateState sent, {
    required bool inline,
    void Function(String jobId)? onJob,
  }) async {
    var generated = const <String>[];
    final ok = await ref
        .read(generationProvider.notifier)
        .generate(
          using: sent,
          stay: inline,
          onJob: onJob,
          onResults: (ids) => generated = ids,
        );
    if (!inline || ok != GenOutcome.ok) return null;
    return generated.firstOrNull;
  }
}
