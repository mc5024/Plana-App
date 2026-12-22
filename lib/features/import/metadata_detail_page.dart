import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_skin.dart';
import '../../core/theme/app_theme.dart';
import '../generate/auto_text.dart' show AutoTextChar, splitAutoText;
import '../generate/display_names.dart' show sectionDisplayName;
import '../generate/models.dart' show PromptSection;
import '../generate/prompt_presets.dart'
    show
        PromptPreset,
        detectPromptPresetDetailed,
        kDefaultPromptPresets,
        presetDisplayName,
        promptPresetsProvider;
import '../generate/section_layout.dart'
    show decodeSectionLayout, sectionLayoutMatches;
import '../generate/widgets/common.dart' show hintSnack, sharedAxisRoute;
import 'image_metadata.dart';
import 'import_panel.dart';
import '../../l10n/l10n.dart';

enum MetadataPromptSegmentKind { section, preset, autoText }

class MetadataPromptSegment {
  const MetadataPromptSegment({
    required this.kind,
    required this.name,
    required this.text,
    this.isMain = false,
    this.preset,
  });

  final MetadataPromptSegmentKind kind;
  final String name;
  final String text;
  final bool isMain;
  final PromptPreset? preset;
}

String _sectionRawName(PromptSection r, int index) {
  final trimmed = r.name.trim();
  if (trimmed.isNotEmpty) return trimmed;
  return r.isMain ? '主体' : '分区 ${index + 1}';
}

/// 识别元数据中的主提示词分区（含被预设 / 自动 `teXt:` 包裹的原图）。
///
/// 只有图里带有 `plana:sections` 且拼回后与对应侧的提示词匹配时才返回分区列表，
/// 否则返回 null，调用方退回整段展示。
({
  List<MetadataPromptSegment>? positive,
  List<MetadataPromptSegment>? negative,
})
resolveMetadataPromptSections(
  ImageMetadata meta, {
  List<PromptPreset> presets = kDefaultPromptPresets,
}) {
  final rows = decodeSectionLayout(meta.sectionLayout);
  if (rows == null || rows.isEmpty) {
    return (positive: null, negative: null);
  }

  final splitPos = meta.prompt.isEmpty
      ? (prompt: '', autoText: null)
      : splitAutoText(
          meta.prompt,
          characters: [
            for (final c in meta.characters)
              AutoTextChar(
                prompt: c.prompt,
                center: c.centerX != null && c.centerY != null
                    ? (x: c.centerX!, y: c.centerY!)
                    : null,
              ),
          ],
          useCoords: meta.useCoords ?? meta.characters.isNotEmpty,
        );

  final hit = meta.isNovelAI
      ? detectPromptPresetDetailed(
          presets,
          splitPos.prompt,
          meta.negativePrompt,
          hintQt: meta.tagHintQt,
          hintUcPreset: meta.tagHintUcPreset,
        )
      : null;

  final posBody = hit?.positive ?? splitPos.prompt;
  final negBody = hit?.negative ?? meta.negativePrompt;

  final posOk =
      meta.prompt.isNotEmpty &&
      sectionLayoutMatches(rows, posBody, positive: true);
  if (meta.prompt.isNotEmpty && !posOk) {
    return (positive: null, negative: null);
  }

  final negOk =
      meta.negativePrompt.isNotEmpty &&
      sectionLayoutMatches(rows, negBody, positive: false);

  List<MetadataPromptSegment>? positive;
  if (posOk) {
    final segs = <MetadataPromptSegment>[
      for (var i = 0; i < rows.length; i++)
        if (rows[i].positive.trim().isNotEmpty)
          MetadataPromptSegment(
            kind: MetadataPromptSegmentKind.section,
            name: _sectionRawName(rows[i], i),
            text: rows[i].positive.trim(),
            isMain: rows[i].isMain,
          ),
    ];
    if (hit != null && hit.positiveRemoved.isNotEmpty) {
      final presetSeg = MetadataPromptSegment(
        kind: MetadataPromptSegmentKind.preset,
        name: hit.preset.name,
        text: hit.positiveRemoved,
        preset: hit.preset,
      );
      if (hit.positiveSuffix) {
        segs.add(presetSeg);
      } else {
        segs.insert(0, presetSeg);
      }
    }
    if (splitPos.autoText != null && splitPos.autoText!.isNotEmpty) {
      segs.add(
        MetadataPromptSegment(
          kind: MetadataPromptSegmentKind.autoText,
          name: 'teXt',
          text: splitPos.autoText!,
        ),
      );
    }
    if (segs.length > 1 || (segs.length == 1 && !segs.single.isMain)) {
      positive = segs;
    }
  }

  List<MetadataPromptSegment>? negative;
  if (negOk) {
    final segs = <MetadataPromptSegment>[
      if (hit != null && hit.negativeRemoved.isNotEmpty)
        MetadataPromptSegment(
          kind: MetadataPromptSegmentKind.preset,
          name: hit.preset.name,
          text: hit.negativeRemoved,
          preset: hit.preset,
        ),
      for (var i = 0; i < rows.length; i++)
        if (rows[i].negative.trim().isNotEmpty)
          MetadataPromptSegment(
            kind: MetadataPromptSegmentKind.section,
            name: _sectionRawName(rows[i], i),
            text: rows[i].negative.trim(),
            isMain: rows[i].isMain,
          ),
    ];
    if (segs.length > 1 || (segs.length == 1 && !segs.single.isMain)) {
      negative = segs;
    }
  }

  return (positive: positive, negative: negative);
}

/// 3b 完整元数据页:顶卡「完整元数据」入口的落地页,对齐桌面 MetadataDetailPanel。
/// 图片 + 大小/尺寸/格式/来源、正/负向(可复制，识别主提示词分区)、角色提示词、生成参数网格、
/// LoRA、Vibe、原始 JSON(可复制)。
class MetadataDetailPage extends ConsumerWidget {
  const MetadataDetailPage({
    super.key,
    required this.meta,
    required this.bytes,
    required this.fileName,
    this.standalone = false,
  });

  final ImageMetadata meta;
  final Uint8List bytes;
  final String fileName;

  /// true = 从工具页独立打开:无「关闭导入」动作,底部给「去导入面板」。
  final bool standalone;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scheme = context.scheme;
    final presets =
        ref.watch(promptPresetsProvider).value?.presets ??
        kDefaultPromptPresets;
    final sections = resolveMetadataPromptSections(meta, presets: presets);
    return Scaffold(
      appBar: AppBar(
        title: Text(context.l10n.fullMetadata),
        actions: [
          if (!standalone)
            IconButton(
              icon: const Icon(Icons.close),
              tooltip: context.l10n.closeImport,
              onPressed: () {
                final nav = Navigator.of(context);
                nav.pop();
                nav.pop();
              },
            ),
        ],
      ),
      bottomNavigationBar: standalone && meta.isNovelAI
          ? Docked(
              child: ColoredBox(
                color: context.raisedFill(Colors.transparent),
                child: SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
                    child: FilledButton.icon(
                      onPressed: () => Navigator.of(context).push(
                        sharedAxisRoute(
                          ImportImagePanel(
                            bytes: bytes,
                            fileName: fileName,
                            displayName: fileName.replaceAll(
                              RegExp(r'\.[^.]+$'),
                              '',
                            ),
                          ),
                        ),
                      ),
                      icon: const Icon(Icons.download, size: 18),
                      label: Text(context.l10n.goToImportPanel),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(46),
                      ),
                    ),
                  ),
                ),
              ),
            )
          : null,
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
        children: [
          _header(context, scheme),
          const SizedBox(height: 18),
          if (meta.prompt.isNotEmpty)
            sections.positive != null
                ? _promptSectionsBlock(
                    context,
                    scheme,
                    label: context.l10n.positivePrompt,
                    fullText: meta.prompt,
                    segments: sections.positive!,
                  )
                : _textBlock(
                    context,
                    scheme,
                    context.l10n.positivePrompt,
                    meta.prompt,
                  ),
          if (meta.negativePrompt.isNotEmpty) ...[
            const SizedBox(height: 16),
            sections.negative != null
                ? _promptSectionsBlock(
                    context,
                    scheme,
                    label: context.l10n.negativePrompt,
                    fullText: meta.negativePrompt,
                    segments: sections.negative!,
                    danger: true,
                  )
                : _textBlock(
                    context,
                    scheme,
                    context.l10n.negativePrompt,
                    meta.negativePrompt,
                    danger: true,
                  ),
          ],
          if (meta.characters.isNotEmpty) ...[
            const SizedBox(height: 16),
            _charBlock(context, scheme),
          ],
          if (_paramItems(context).isNotEmpty) ...[
            const SizedBox(height: 16),
            _paramsBlock(context, scheme),
          ],
          if (meta.loras.isNotEmpty) ...[
            const SizedBox(height: 16),
            _loraBlock(context, scheme),
          ],
          if (meta.vibes.isNotEmpty) ...[
            const SizedBox(height: 16),
            _vibeBlock(context, scheme),
          ],
          if (meta.raw != null) ...[
            const SizedBox(height: 16),
            _rawBlock(context, scheme),
          ],
        ],
      ),
    );
  }

  Widget _header(BuildContext context, ColorScheme scheme) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.memory(
            bytes,
            width: 88,
            height: 88,
            fit: BoxFit.cover,
            cacheWidth: (88 * MediaQuery.devicePixelRatioOf(context)).round(),
          ),
        ),
        const SizedBox(width: 13),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                fileName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.texts.bodyMedium!.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 7),
              _kv(
                context,
                scheme,
                context.l10n.fileSize,
                _fmtSize(bytes.length),
              ),
              _kv(
                context,
                scheme,
                context.l10n.size,
                '${meta.width}×${meta.height}',
                mono: true,
              ),
              _kv(
                context,
                scheme,
                context.l10n.format,
                _sourceLabel(meta.sourceType),
              ),
              _kv(context, scheme, context.l10n.source, meta.source),
            ],
          ),
        ),
      ],
    );
  }

  Widget _kv(
    BuildContext context,
    ColorScheme scheme,
    String k,
    String v, {
    bool mono = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 34,
            child: Text(
              k,
              style: TextStyle(fontSize: 11, color: scheme.outline),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              v,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: mono
                  ? monoStyle(context, 11)
                  : TextStyle(fontSize: 11, color: scheme.onSurface),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionLabel(
    BuildContext context,
    ColorScheme scheme,
    String text, {
    String? copyText,
    String Function()? copyBuilder,
  }) {
    final canCopy = copyText != null || copyBuilder != null;
    return Row(
      children: [
        Text(
          text.toUpperCase(),
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.8,
            color: scheme.onSurfaceVariant,
          ),
        ),
        const Spacer(),
        if (canCopy)
          _copyAction(
            context,
            scheme,
            () => _copy(context, copyText ?? copyBuilder!()),
          ),
      ],
    );
  }

  Widget _copyAction(
    BuildContext context,
    ColorScheme scheme,
    VoidCallback onTap,
  ) {
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.content_copy,
                size: 13,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 3),
              Text(
                context.l10n.copy,
                style: TextStyle(fontSize: 10, color: scheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _promptSectionsBlock(
    BuildContext context,
    ColorScheme scheme, {
    required String label,
    required String fullText,
    required List<MetadataPromptSegment> segments,
    bool danger = false,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel(context, scheme, label, copyText: fullText),
        const SizedBox(height: 8),
        for (var i = 0; i < segments.length; i++) ...[
          _promptSectionCard(context, scheme, segments[i], danger: danger),
          if (i != segments.length - 1) const SizedBox(height: 8),
        ],
      ],
    );
  }

  Widget _promptSectionCard(
    BuildContext context,
    ColorScheme scheme,
    MetadataPromptSegment seg, {
    bool danger = false,
  }) {
    final title = switch (seg.kind) {
      MetadataPromptSegmentKind.section => sectionDisplayName(
        context.l10n,
        seg.name,
      ),
      MetadataPromptSegmentKind.preset => context.l10n.importedPreset(
        presetDisplayName(context.l10n, seg.preset!),
      ),
      MetadataPromptSegmentKind.autoText => seg.name,
    };
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: context.raisedFill(scheme.surfaceContainerHigh),
        border: context.edgeBorder,
        borderRadius: BorderRadius.circular(11),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: seg.kind == MetadataPromptSegmentKind.section
                        ? FontWeight.w600
                        : FontWeight.w500,
                    color: seg.kind == MetadataPromptSegmentKind.preset
                        ? scheme.outline
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _copyAction(context, scheme, () => _copy(context, seg.text)),
            ],
          ),
          const SizedBox(height: 5),
          SelectableText(
            seg.text,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.55,
              color: danger ? scheme.error : scheme.onSurface,
            ),
          ),
        ],
      ),
    );
  }

  Widget _textBlock(
    BuildContext context,
    ColorScheme scheme,
    String label,
    String text, {
    bool danger = false,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel(context, scheme, label, copyText: text),
        const SizedBox(height: 7),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            color: context.raisedFill(scheme.surfaceContainerHigh),
            border: context.edgeBorder,
            borderRadius: BorderRadius.circular(11),
          ),
          // 可选中:整段复制走右上角按钮,这里是给"只要其中几个 tag"的场景
          child: SelectableText(
            text,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.6,
              color: danger ? scheme.error : scheme.onSurface,
            ),
          ),
        ),
      ],
    );
  }

  Widget _charBlock(BuildContext context, ColorScheme scheme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel(context, scheme, context.l10n.characterPrompts),
        const SizedBox(height: 8),
        for (var i = 0; i < meta.characters.length; i++) ...[
          _charCard(context, scheme, i),
          if (i != meta.characters.length - 1) const SizedBox(height: 8),
        ],
      ],
    );
  }

  Widget _charCard(BuildContext context, ColorScheme scheme, int i) {
    final c = meta.characters[i];
    final coord = (c.centerX != null && c.centerY != null)
        ? ' (${c.centerX!.toStringAsFixed(2)}, ${c.centerY!.toStringAsFixed(2)})'
        : '';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: context.raisedFill(scheme.surfaceContainerHigh),
        border: context.edgeBorder,
        borderRadius: BorderRadius.circular(11),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${context.l10n.characterN(i + 1)}$coord',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w500,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 5),
          SelectableText(
            c.prompt.isEmpty ? context.l10n.emptyParen : c.prompt,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.55,
              color: scheme.onSurface,
            ),
          ),
          if ((c.uc ?? '').isNotEmpty) ...[
            const SizedBox(height: 5),
            SelectableText(
              'UC: ${c.uc}',
              style: TextStyle(
                fontSize: 11,
                height: 1.5,
                color: scheme.error.withValues(alpha: .85),
              ),
            ),
          ],
        ],
      ),
    );
  }

  List<(String, String)> _paramItems(BuildContext context) {
    final m = meta;
    return [
      if (m.seed.isNotEmpty) ('Seed', m.seed),
      if (m.steps != null) ('Steps', m.steps!),
      if (m.scale != null) ('CFG Scale', m.scale!),
      if (m.sampler != null) ('Sampler', m.sampler!),
      if (m.noiseSchedule != null) ('Noise Schedule', m.noiseSchedule!),
      if (m.cfgRescale != null) ('CFG Rescale', m.cfgRescale!),
      // 透明背景(V5)。只报,不参与导入 —— 触发它的 tag 本来就在提示词里。
      if (m.transparentBackground != null)
        (
          context.l10n.transparentBg,
          m.transparentBackground! ? context.l10n.yes : context.l10n.no,
        ),
      if (m.straightAlpha != null)
        (
          'Alpha',
          m.straightAlpha!
              ? context.l10n.alphaStraight
              : context.l10n.alphaPremultiplied,
        ),
    ];
  }

  Widget _paramsBlock(BuildContext context, ColorScheme scheme) {
    final items = _paramItems(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel(context, scheme, context.l10n.genParams),
        const SizedBox(height: 8),
        LayoutBuilder(
          builder: (context, c) {
            const gap = 7.0;
            final w = (c.maxWidth - gap) / 2;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final (k, v) in items)
                  SizedBox(
                    width: w,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: context.raisedFill(scheme.surfaceContainerHigh),
                        border: context.edgeBorder,
                        borderRadius: BorderRadius.circular(9),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            k.toUpperCase(),
                            style: TextStyle(
                              fontSize: 9,
                              color: scheme.outline,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            v,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: monoStyle(context, 11.5),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _loraBlock(BuildContext context, ColorScheme scheme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel(context, scheme, 'LoRA'),
        const SizedBox(height: 8),
        for (final l in meta.loras)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: context.raisedFill(scheme.surfaceContainerHigh),
                border: context.edgeBorder,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      l.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: scheme.onSurface),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Text(l.weight.toString(), style: monoStyle(context, 11.5)),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _vibeBlock(BuildContext context, ColorScheme scheme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel(context, scheme, 'Vibe Transfer (${meta.vibes.length})'),
        const SizedBox(height: 8),
        LayoutBuilder(
          builder: (context, c) {
            const gap = 7.0;
            final w = (c.maxWidth - gap) / 2;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (var i = 0; i < meta.vibes.length; i++)
                  SizedBox(
                    width: w,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: context.raisedFill(scheme.surfaceContainerHigh),
                        border: context.edgeBorder,
                        borderRadius: BorderRadius.circular(9),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Vibe ${i + 1}',
                            style: TextStyle(
                              fontSize: 9,
                              color: scheme.outline,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            context.l10n.vibeStrengthLabel(
                              meta.vibes[i].strength.toStringAsFixed(2),
                            ),
                            style: TextStyle(
                              fontSize: 11.5,
                              color: scheme.onSurface,
                            ),
                          ),
                          Text(
                            context.l10n.vibeExtractedLabel(
                              (meta.vibes[i].informationExtracted ?? 1.0)
                                  .toStringAsFixed(1),
                            ),
                            style: TextStyle(
                              fontSize: 11,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _rawBlock(BuildContext context, ColorScheme scheme) {
    final text = _prettyRaw(sanitize: true);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _sectionLabel(
          context,
          scheme,
          context.l10n.rawData,
          copyBuilder: _prettyRaw,
        ),
        const SizedBox(height: 8),
        Container(
          width: double.infinity,
          constraints: const BoxConstraints(maxHeight: 260),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: context.raisedFill(scheme.surfaceContainerHigh),
            border: context.edgeBorder,
            borderRadius: BorderRadius.circular(11),
          ),
          child: SingleChildScrollView(
            child: SelectableText(
              text,
              style: monoStyle(context, 10, color: scheme.onSurfaceVariant),
            ),
          ),
        ),
      ],
    );
  }

  /// 预览展示时截断超长无空白数据串（如内嵌 Base64 图 / Vibe），复制仍输出完整内容。
  static Object? _sanitizeRawForDisplay(Object? v) {
    if (v is Map) {
      return {
        for (final e in v.entries) e.key: _sanitizeRawForDisplay(e.value),
      };
    }
    if (v is List) {
      return [for (final e in v) _sanitizeRawForDisplay(e)];
    }
    if (v is String && v.length > 512) {
      final isBlob = !v.contains(' ') && !v.contains('\n');
      if (isBlob || v.length > 8192) {
        return '${v.substring(0, 128)}… <${v.length} chars>';
      }
    }
    return v;
  }

  String _prettyRaw({bool sanitize = false}) {
    final data = sanitize ? _sanitizeRawForDisplay(meta.raw) : meta.raw;
    try {
      return const JsonEncoder.withIndent('  ').convert(data);
    } catch (_) {
      return data.toString();
    }
  }

  void _copy(BuildContext context, String text) {
    Clipboard.setData(ClipboardData(text: text));
    hintSnack(context, context.l10n.copied, icon: Icons.check);
  }

  String _sourceLabel(ImageSourceType t) => switch (t) {
    ImageSourceType.novelai => 'novelai',
    ImageSourceType.stableDiffusion => 'stable-diffusion',
    ImageSourceType.comfyui => 'comfyui',
    ImageSourceType.unknown => 'unknown',
  };

  String _fmtSize(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '$bytes B';
  }
}

/// 等宽小字(复用 app_theme 的 mono 语义,但这里是无 context 依赖的薄封装)。
TextStyle monoStyle(BuildContext context, double size, {Color? color}) =>
    mono(context, size: size, color: color);
