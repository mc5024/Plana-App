import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/util/haptics.dart';
import '../../../core/net/remote_image.dart';
import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/ui/app_modals.dart';
import '../../../core/ui/expressive/button_group.dart';
import '../../../core/ui/fade_in_once.dart';
import '../../../core/ui/press_scale.dart';
import '../../../l10n/l10n.dart';
import '../../generate/widgets/common.dart' show hintSnack;
import 'codex_community.dart';
import 'codex_models.dart';

/// 社区绘集在法典浏览器里多出来的几件:流式排序条、筛选弹层、今日共创精选。
/// 数据与算法在 codex_community.dart,这里只管长相。

String communitySortLabel(BuildContext context, CommunitySort s) => switch (s) {
  CommunitySort.latest => context.l10n.communitySortLatest,
  CommunitySort.likes => context.l10n.communitySortLikes,
  CommunitySort.featured => context.l10n.communitySortFeatured,
  CommunitySort.random => context.l10n.communitySortRandom,
};

/// 流式排序:最新公开 / 最多喜欢 / 本周精选 / 随机刷图,整行等分。
class CommunitySortBar extends StatelessWidget {
  const CommunitySortBar({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final CommunitySort value;
  final ValueChanged<CommunitySort> onChanged;

  @override
  Widget build(BuildContext context) => ButtonGroup<CommunitySort>(
    expandedInsets: EdgeInsets.zero,
    segments: [
      for (final s in CommunitySort.values)
        ButtonSegment(
          value: s,
          label: Text(
            communitySortLabel(context, s),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
    ],
    selected: {value},
    onSelectionChanged: (v) => onChanged(v.first),
  );
}

// ---- 筛选弹层 ----

/// 参数与模型 / 常见画师 / 活跃创作者。**即点即生效**:弹层半屏,后面的瀑布流
/// 跟着变,不用再点一次「应用」;每组单选,再点一下取消。
Future<void> showCommunityFilterSheet(
  BuildContext context, {
  required List<CodexEntry> entries,
  required CommunityFilter value,
  required ValueChanged<CommunityFilter> onChanged,
}) => showAppSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (_) =>
      _FilterSheet(entries: entries, initial: value, onChanged: onChanged),
);

class _FilterSheet extends StatefulWidget {
  const _FilterSheet({
    required this.entries,
    required this.initial,
    required this.onChanged,
  });

  final List<CodexEntry> entries;
  final CommunityFilter initial;
  final ValueChanged<CommunityFilter> onChanged;

  @override
  State<_FilterSheet> createState() => _FilterSheetState();
}

class _FilterSheetState extends State<_FilterSheet> {
  late CommunityFilter _f = widget.initial;

  // 候选只算一次:整批投稿在弹层开着时不会变
  late final _models = communityFacet(widget.entries, (c) => c.models);
  late final _artists = communityFacet(
    widget.entries,
    (c) => c.artists,
    limit: 12,
  );
  late final _creators = communityFacet(
    widget.entries,
    (c) => [c.authorKey],
    labelOf: (c, _) => c.author,
  );

  void _set(CommunityFilter f) {
    Haptics.selection();
    setState(() => _f = f);
    widget.onChanged(f);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l10n = context.l10n;
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .8,
      ),
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(18, 4, 18, 24),
        children: [
          Row(
            children: [
              Icon(Icons.tune, size: 20, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.communityFilter,
                  style: context.texts.titleMedium!.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              AnimatedOpacity(
                opacity: _f.active ? 1 : 0,
                duration: Motion.fast,
                child: TextButton(
                  onPressed: _f.active
                      ? () => _set(const CommunityFilter())
                      : null,
                  child: Text(l10n.communityClearFilters),
                ),
              ),
            ],
          ),
          Text(
            l10n.communityFilterHint,
            style: context.texts.bodySmall!.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          _section(context, l10n.communityParamsAndModel, [
            FilterChip(
              label: Text(l10n.communityParamsOnly),
              avatar: Icon(
                _f.paramsOnly ? Icons.check : Icons.data_object,
                size: 16,
              ),
              showCheckmark: false,
              selected: _f.paramsOnly,
              onSelected: (on) => _set(_f.copyWith(paramsOnly: on)),
            ),
            for (final m in _models)
              _choice(
                context,
                m.label,
                m.count,
                _f.model == m.value,
                () => _set(
                  _f.copyWith(model: _f.model == m.value ? '' : m.value),
                ),
              ),
          ]),
          if (_artists.isNotEmpty)
            _section(context, l10n.communityArtists, [
              for (final a in _artists)
                _choice(
                  context,
                  a.label,
                  a.count,
                  _f.artist == a.value,
                  () => _set(
                    _f.copyWith(artist: _f.artist == a.value ? '' : a.value),
                  ),
                ),
            ]),
          if (_creators.isNotEmpty)
            _section(context, l10n.communityCreators, [
              for (final c in _creators)
                _choice(
                  context,
                  c.label,
                  c.count,
                  _f.author == c.value,
                  () => _set(
                    _f.author == c.value
                        ? _f.copyWith(author: '', authorName: '')
                        : _f.copyWith(author: c.value, authorName: c.label),
                  ),
                ),
            ]),
        ],
      ),
    );
  }

  Widget _section(BuildContext context, String title, List<Widget> chips) =>
      Padding(
        padding: const EdgeInsets.only(top: 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: context.texts.labelLarge!.copyWith(
                color: context.scheme.onSurfaceVariant,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 8, children: chips),
          ],
        ),
      );

  Widget _choice(
    BuildContext context,
    String label,
    int count,
    bool on,
    VoidCallback onTap,
  ) {
    final scheme = context.scheme;
    return ChoiceChip(
      selected: on,
      showCheckmark: false,
      onSelected: (_) => onTap(),
      label: Text.rich(
        TextSpan(
          children: [
            TextSpan(text: label),
            TextSpan(
              text: '  $count',
              style: mono(
                context,
                size: 11,
                color: on ? scheme.onSecondaryContainer : scheme.outline,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---- 今日共创精选 ----

/// 瀑布流顶上的精选横幅:封面 + 标题 + 提示词摘要 + 复制 / 拆解。
/// 只在「最新公开、没筛选没搜索」时出现(同原站),一天轮换一张。
class CommunitySpotlightCard extends StatelessWidget {
  const CommunitySpotlightCard({
    super.key,
    required this.codex,
    required this.entry,
    required this.media,
    required this.onOpen,
  });

  final CodexMeta codex;
  final CodexEntry entry;
  final CodexMedia media;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final l10n = context.l10n;
    final c = entry.community;
    final url = codexImageUrl(codex, entry, media);
    final wide = MediaQuery.sizeOf(context).width >= 600;
    final thumbW = wide ? 150.0 : 104.0;
    final features = [
      if (c != null && c.models.isNotEmpty) c.models.first,
      if (c?.verified ?? false) l10n.communityHasParams,
    ];
    final copy = FilledButton.tonal(
      onPressed: () async {
        await Clipboard.setData(ClipboardData(text: entry.fullText));
        if (context.mounted) {
          hintSnack(context, l10n.promptCopied, icon: Icons.copy);
        }
      },
      style: _pill,
      child: Text(l10n.copyPrompt, maxLines: 1),
    );
    final open = FilledButton(
      onPressed: onOpen,
      style: _pill,
      child: Text(
        (c?.verified ?? false)
            ? l10n.communityBreakdown
            : l10n.communityDetails,
        maxLines: 1,
      ),
    );
    return PressScale(
      child: Material(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(18),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onOpen,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: scheme.primary.withValues(alpha: .35),
                width: 1.2,
              ),
            ),
            padding: const EdgeInsets.all(12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: SizedBox(
                    width: thumbW,
                    child: AspectRatio(
                      aspectRatio: entry.aspect.clamp(.6, 1.2),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          ColoredBox(color: scheme.surfaceContainerHighest),
                          if (url != null)
                            FadeInOnce(
                              source: url,
                              builder: (_, frame) => RemoteImage(
                                url,
                                fit: BoxFit.cover,
                                decodeWidth: thumbW,
                                frameBuilder: frame,
                                errorBuilder: (_, _, _) =>
                                    const SizedBox.shrink(),
                              ),
                            ),
                          Positioned(
                            left: 6,
                            top: 6,
                            child: _pillTag(
                              context,
                              '★',
                              scheme.primary,
                              scheme.onPrimary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: l10n.communityTodayPick,
                              style: TextStyle(
                                color: scheme.primary,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            for (final f in features) TextSpan(text: ' · $f'),
                          ],
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.labelSmall!.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        entry.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.titleLarge!.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.fromLTRB(9, 7, 9, 7),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest.withValues(
                            alpha: .6,
                          ),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          entry.tags.trim().isEmpty
                              ? entry.fullText
                              : entry.tags.trim(),
                          maxLines: wide ? 3 : 2,
                          overflow: TextOverflow.ellipsis,
                          style: mono(
                            context,
                            size: 11,
                            weight: FontWeight.w500,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              (c?.author.isNotEmpty ?? false)
                                  ? c!.author
                                  : l10n.communityAnonymous,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.texts.labelMedium!.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (wide) ...[copy, const SizedBox(width: 8), open],
                        ],
                      ),
                      if (!wide) ...[
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(child: copy),
                            const SizedBox(width: 8),
                            Expanded(child: open),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static const _pill = ButtonStyle(
    minimumSize: WidgetStatePropertyAll(Size(0, 36)),
    padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
    shape: WidgetStatePropertyAll(StadiumBorder()),
    visualDensity: VisualDensity.compact,
  );
}

Widget _pillTag(BuildContext context, String text, Color bg, Color fg) =>
    Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: context.texts.labelSmall!.copyWith(
          color: fg,
          fontWeight: FontWeight.w800,
          fontSize: 10,
        ),
      ),
    );

/// 筛选胶囊(法典筛选行里,分类旁边):开着筛选时主色实底 + 条件数。
class CommunityFilterButton extends StatelessWidget {
  const CommunityFilterButton({
    super.key,
    required this.count,
    required this.onTap,
  });

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final on = count > 0;
    final fg = on ? scheme.onPrimary : scheme.onSurfaceVariant;
    return AnimatedContainer(
      duration: Motion.fast,
      curve: Motion.standard,
      decoration: BoxDecoration(
        color: on ? scheme.primary : context.pageControlFill,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.tune, size: 15, color: fg),
                const SizedBox(width: 6),
                Text(
                  context.l10n.communityFilter,
                  style: context.texts.labelMedium!.copyWith(
                    fontWeight: FontWeight.w600,
                    color: fg,
                  ),
                ),
                if (on) ...[
                  const SizedBox(width: 5),
                  Text('$count', style: mono(context, size: 11, color: fg)),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 卡片上的社区角标(左上):模型短名、原图含参数。
List<Widget> communityCardBadges(BuildContext context, CommunityInfo c) {
  final scheme = context.scheme;
  return [
    if (c.modelBadge.isNotEmpty)
      _pillTag(
        context,
        c.modelBadge,
        Colors.black.withValues(alpha: .55),
        Colors.white,
      ),
    if (c.verified)
      _pillTag(
        context,
        context.l10n.communityParamsBadge,
        scheme.tertiary,
        scheme.onTertiary,
      ),
  ];
}

/// 卡片标题下那一行:署名 + 喜欢数。
String communityCardByline(BuildContext context, CommunityInfo c) {
  final who = c.author.isNotEmpty ? c.author : context.l10n.communityAnonymous;
  // U+FE0E:按文字字形画,别让 iOS 换成红色的 emoji 心
  return c.likes > 0 ? '$who  \u2665\uFE0E ${c.likes}' : who;
}
