import 'dart:async';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/util/nai_tokenizer.dart';
import '../../generate/generate_state.dart';
import '../../generate/models.dart' show tokenLimitOf;
import '../../generate/prompt_presets.dart';
import '../../generate/prompt_sections.dart' show mainEnabled, sectionTexts;
import '../editor_models.dart' show expandFolds, outputOf;
import '../editor_state.dart';
import '../../../l10n/l10n.dart';

/// 编辑器顶栏(精简):返回(=保存并退出)+ token 读数 + 文本整理 + 设置 + 满宽进度条。
/// 正/负 tab、撤销、纯文本切换都下放到底栏。整栏固定不滚。
class EditorTopBar extends ConsumerStatefulWidget {
  const EditorTopBar({
    super.key,
    required this.onBack,
    required this.onSettings,
    this.onReplaceUnderscores,
    this.charName,
    this.character = false,
    this.sectionId,
  });

  final VoidCallback onBack;
  final VoidCallback onSettings;
  final VoidCallback? onReplaceUnderscores;

  /// 标题:角色名 / 分区名;没分区的主提示词会话为 null,标题位留空。
  final String? charName;

  /// 角色会话:读数只计本角色正文。
  final bool character;

  /// 分区会话:读数照主提示词的口径算总数,这一格用编辑器里的实时文本。
  final String? sectionId;

  @override
  ConsumerState<EditorTopBar> createState() => _EditorTopBarState();
}

class _EditorTopBarState extends ConsumerState<EditorTopBar> {
  static const _debounceDelay = Duration(milliseconds: 250);

  Timer? _timer;
  int? _tokens;
  Object? _lastStructKey;
  String? _lastText;
  Map<String, String> _lastFolds = const {};

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  /// 按占位符展开后的真实定稿算:正文里折叠只是 `#名字`,直接算会把整段折叠体漏掉。
  /// [nsfw]:NSFW 开关拼的 tag(正面那侧;已经写了 nsfw 的不重复算,同出图)。
  int _computeTokens({
    required NaiT5Tokenizer? tok,
    required bool mainOn,
    required String activeText,
    required Map<String, String> foldBodies,
    required List<String> parts,
    required String presetSide,
    required bool nsfw,
  }) {
    final out = outputOf(expandFolds(activeText, foldBodies));
    final main = widget.sectionId == null && !mainOn ? '' : out;
    return totalPromptTokens(
      tok,
      main: main,
      parts: [...parts, if (nsfw && !hasNsfwTag(out)) kNsfwTag],
      preset: presetSide,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final (activePositive, activeText, foldBodies) = ref.watch(
      editorProvider.select(
        (s) => (s.activePositive, s.activeText, s.foldBodies),
      ),
    );

    // 主提示词(含分区)会话按 web totalTokenCount 口径计:正文 + 启用分区 +
    // 启用角色串 + 激活预设(都实际参与生成),与生成页卡头读数一致;
    // 角色会话只计本角色正文。
    final tok = ref.watch(naiTokenizerProvider).value;
    final preset = widget.character
        ? null
        : ref.watch(activePromptPresetProvider);
    final presetSide = preset == null
        ? ''
        : (activePositive ? preset.positive : preset.negative);
    final gen = widget.character
        ? null
        : ref.watch(
            generateProvider.select(
              (s) => (
                prompt: s.prompt,
                negative: s.negativePrompt,
                sections: s.sections,
                nsfw: s.nsfw,
              ),
            ),
          );
    final countedChars = gen == null
        ? null
        : ref.watch(countedCharactersProvider);
    // 主体的正向停用了就不算(负面那侧一直算,同出图)
    final mainOn = gen == null || !activePositive || mainEnabled(gen.sections);
    final parts = gen == null
        ? const <String>[]
        : [
            // 分区会话:编辑器里是这一格,主体换成存着的那份
            if (widget.sectionId != null && mainOn)
              activePositive ? gen.prompt : gen.negative,
            ...sectionTexts(
              gen.sections,
              positive: activePositive,
              except: widget.sectionId,
            ),
            // 与生成页同一口径:模块不可见(anima 等)时角色整组不计
            for (final c in countedChars!)
              activePositive ? c.positive : c.negative,
          ];
    final nsfw =
        gen != null &&
        activePositive &&
        gen.nsfw &&
        !hasNsfwTag(preset?.positive ?? '');
    // 上限按当前模型取(NAI 5 抬到 703/1471,其余 512),与生成页卡头同源。
    final limit = tokenLimitOf(
      ref.watch(generateProvider.select((s) => s.params.model)),
    );

    // 结构变了(换正负、预设、分区、角色、模型词表)当场重算;只是正文在打字
    // 就防抖 250ms 再算,长提示词逐字分词不卡输入。
    final structKey = (
      activePositive,
      tok,
      presetSide,
      gen,
      countedChars,
      nsfw,
      widget.character,
      widget.sectionId,
    );
    final foldsSnapshot = foldBodies.isEmpty
        ? const <String, String>{}
        : Map<String, String>.of(foldBodies);
    final textChanged =
        activeText != _lastText || !mapEquals(foldsSnapshot, _lastFolds);
    final structChanged = _tokens == null || structKey != _lastStructKey;

    if (structChanged) {
      _timer?.cancel();
      _lastStructKey = structKey;
      _lastText = activeText;
      _lastFolds = foldsSnapshot;
      _tokens = _computeTokens(
        tok: tok,
        mainOn: mainOn,
        activeText: activeText,
        foldBodies: foldsSnapshot,
        parts: parts,
        presetSide: presetSide,
        nsfw: nsfw,
      );
    } else if (textChanged) {
      _lastText = activeText;
      _lastFolds = foldsSnapshot;
      _timer?.cancel();
      _timer = Timer(_debounceDelay, () {
        if (!mounted) return;
        final next = _computeTokens(
          tok: tok,
          mainOn: mainOn,
          activeText: activeText,
          foldBodies: foldsSnapshot,
          parts: parts,
          presetSide: presetSide,
          nsfw: nsfw,
        );
        if (next != _tokens) setState(() => _tokens = next);
      });
    }

    final tokens = _tokens!;
    final over = tokens > limit;
    final ratio = (tokens / limit).clamp(0.0, 1.0);
    final barColor = over ? scheme.error : scheme.primary;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
          child: Row(
            children: [
              IconButton(
                onPressed: widget.onBack,
                icon: const Icon(Icons.arrow_back),
                tooltip: context.l10n.saveAndBack,
              ),
              // 标题位兼作弹性占位:主提示词会话为空,视觉与从前的 Spacer 一致
              Expanded(
                child: widget.charName == null
                    ? const SizedBox.shrink()
                    : Text(
                        widget.charName!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.titleSmall!.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
              ),
              Text(
                '$tokens',
                style: mono(
                  context,
                  size: 15,
                  weight: FontWeight.w700,
                ).copyWith(color: over ? scheme.error : scheme.onSurface),
              ),
              Text(
                ' / $limit',
                style: mono(
                  context,
                  size: 12,
                  weight: FontWeight.w500,
                ).copyWith(color: scheme.outline),
              ),
              const SizedBox(width: 2),
              IconButton(
                onPressed: widget.onReplaceUnderscores,
                icon: const Icon(Icons.space_bar_outlined, size: 22),
                tooltip: '下划线替换为空格',
              ),
              IconButton(
                onPressed: widget.onSettings,
                icon: const Icon(Icons.settings_outlined, size: 22),
                tooltip: context.l10n.editorSettings,
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: TweenAnimationBuilder<double>(
              tween: Tween(begin: ratio, end: ratio),
              duration: Motion.medium,
              curve: Motion.standard,
              builder: (_, v, _) => LinearProgressIndicator(
                value: v,
                minHeight: 4,
                backgroundColor: scheme.surfaceContainerHighest,
                color: barColor,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
