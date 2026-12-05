import 'package:flutter/material.dart';

import '../../../core/util/haptics.dart';
import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/ui/app_modals.dart';
import '../../../l10n/l10n.dart';
import 'codex_community.dart';
import 'codex_models.dart';

/// 社区绘集在法典浏览器里多出来的几件:排序文案、筛选弹层、筛选胶囊、角标。
/// 数据与算法在 codex_community.dart;首页版式(精选大图、创作者、卡片)在
/// codex_community_home.dart。

String communitySortLabel(BuildContext context, CommunitySort s) => switch (s) {
  CommunitySort.latest => context.l10n.communitySortLatest,
  CommunitySort.likes => context.l10n.communitySortLikes,
  CommunitySort.featured => context.l10n.communitySortFeatured,
  CommunitySort.random => context.l10n.communitySortRandom,
};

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
