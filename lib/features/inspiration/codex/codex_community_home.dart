import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/net/remote_image.dart';
import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/ui/fade_in_once.dart';
import '../../../core/ui/press_scale.dart';
import '../../../core/util/haptics.dart';
import '../../../l10n/l10n.dart';
import '../../generate/widgets/common.dart' show hintSnack;
import 'codex_community.dart';
import 'codex_community_view.dart' show communityCardBadges, communitySortLabel;
import 'codex_masonry.dart';
import 'codex_models.dart';

/// 社区绘集的版式:顶上一整条分段切排序;瀑布流开头是「今日共创精选」大图,
/// 宽屏时右边并排「活跃创作者」,卡片从创作者底下接着排,排到和大图底边齐平
/// 再铺满整行;卡片的标题、署名、喜欢数放在图下,太瘦长的竖图裁成 3:4。
///
/// 卡片和创作者块的高要在排版前算好(瀑布流按下标直接取几何),所以这里的字
/// 都钉死了行高(forceStrutHeight),字号放大也封顶在 [_maxTextScale]。

/// 卡片图的宽高比下限:更瘦长的竖图按 3:4 裁,偏上保留。
const communityMinAspect = .75;

const _maxTextScale = 1.2;

/// 窄于这个宽的卡片只留一行标题(捏到五六列时)。
const _compactW = 120.0;

/// 版式要用的字号倍率(已封顶)。
double communityTextScale(BuildContext context) =>
    MediaQuery.textScalerOf(context)
        .clamp(maxScaleFactor: _maxTextScale)
        .scale(1);

StrutStyle _strut(double size, double height) =>
    StrutStyle(fontSize: size, height: height, forceStrutHeight: true);

// ---- 几何(瀑布流排版用,和下面各件的长相一一对应) ----

/// 卡片图下文字区的高:标题一行 + 署名一行;窄卡只有标题。
double communityFooterHeight(double colW, double s) =>
    colW < _compactW ? 10 + 15 * s : 14 + 30.55 * s;

/// 精选大图的高。独占一整行时(手机)压扁些,并排时(宽屏)按原图比例,
/// 都不超过 [maxHeight](一屏里总得露出点卡片)。
double communityHeroHeight(
  double width,
  CodexEntry e, {
  required bool full,
  required double maxHeight,
}) {
  final a = e.aspect <= 0 ? 1.0 : e.aspect;
  final h = width / (full ? a.clamp(1.25, 1.8) : a.clamp(.78, 1.6));
  return math.min(h, maxHeight);
}

const _tileGap = 8.0;
const _tileMinW = 88.0;
const _stripTileW = 96.0;

double _headerH(double s) => 22 * s + 10;
double _tileH(double s) => 78 + 31.2 * s;
int _tileCols(double w) =>
    ((w + _tileGap) / (_tileMinW + _tileGap)).floor().clamp(2, 4);

/// 创作者块排成格子(最多两行)时的高。
double communityCreatorsGridHeight(double width, int n, double s) {
  final cols = _tileCols(width);
  final rows = math.max(1, (math.min(n, cols * 2) / cols).ceil());
  return _headerH(s) + rows * _tileH(s) + (rows - 1) * _tileGap;
}

/// 创作者块收成横滑一条时的高。
double communityCreatorsStripHeight(double s) => _headerH(s) + _tileH(s);

/// 瀑布流顶上两块按列数怎么摆:三列起精选占左边大半,创作者并在右边;
/// 两列以下各占一整行,创作者收成横滑一条。
List<MasonryLead> communityLeads(
  int cols, {
  CodexEntry? hero,
  int creators = 0,
  required double textScale,
  required double maxHeroHeight,
}) {
  final side = cols >= 3;
  final heroSpan = side ? (cols + 1) ~/ 2 : cols;
  return [
    if (hero != null)
      MasonryLead(
        span: heroSpan,
        height: (w) =>
            communityHeroHeight(w, hero, full: !side, maxHeight: maxHeroHeight),
      ),
    if (creators > 0)
      hero != null && side
          ? MasonryLead(
              span: cols - heroSpan,
              height: (w) =>
                  communityCreatorsGridHeight(w, creators, textScale),
            )
          : MasonryLead(
              span: cols,
              height: (_) => communityCreatorsStripHeight(textScale),
            ),
  ];
}

// ---- 排序分段 ----

/// 流式排序:整条胶囊轨道,选中那段的底色滑过去。随机刷图再点一下换一批。
class CommunitySortTabs extends StatelessWidget {
  const CommunitySortTabs({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final CommunitySort value;
  final ValueChanged<CommunitySort> onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    const values = CommunitySort.values;
    final i = values.indexOf(value);
    return Container(
      height: 40,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: context.pageControlFill,
        borderRadius: BorderRadius.circular(99),
      ),
      child: Stack(
        children: [
          AnimatedAlign(
            alignment: Alignment(-1 + 2 * i / (values.length - 1), 0),
            duration: Motion.reduced(context) ? Duration.zero : Motion.medium,
            curve: Motion.emphasized,
            child: FractionallySizedBox(
              widthFactor: 1 / values.length,
              heightFactor: 1,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: scheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(99),
                  boxShadow: [
                    BoxShadow(
                      color: scheme.shadow.withValues(alpha: .12),
                      blurRadius: 6,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Row(
            children: [
              for (final s in values)
                Expanded(
                  child: Semantics(
                    button: true,
                    selected: s == value,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: s == value && s != CommunitySort.random
                          ? null
                          : () {
                              Haptics.selection();
                              onChanged(s);
                            },
                      child: Center(
                        child: AnimatedDefaultTextStyle(
                          duration: Motion.fast,
                          curve: Motion.standard,
                          style: context.texts.labelLarge!.copyWith(
                            fontWeight: s == value
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: s == value
                                ? scheme.onSecondaryContainer
                                : scheme.onSurfaceVariant,
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: Text(
                              communitySortLabel(context, s),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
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
    );
  }
}

// ---- 今日共创精选 ----

/// 精选大图:整张铺满,底部压暗放标题、署名和两个按钮。一天轮换一张(同原站)。
class CommunityHero extends StatelessWidget {
  const CommunityHero({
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
    final features = [
      if (c != null && c.models.isNotEmpty) c.models.first,
      if (c?.verified ?? false) l10n.communityHasParams,
    ];
    final copy = FilledButton(
      onPressed: () async {
        await Clipboard.setData(ClipboardData(text: entry.fullText));
        if (context.mounted) {
          hintSnack(context, l10n.promptCopied, icon: Icons.copy);
        }
      },
      style: _pill.copyWith(
        backgroundColor: WidgetStatePropertyAll(
          Colors.white.withValues(alpha: .18),
        ),
        foregroundColor: const WidgetStatePropertyAll(Colors.white),
      ),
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
    return LayoutBuilder(
      builder: (context, box) {
        final narrow = box.maxWidth < 440;
        final author = _byline(context, c);
        return PressScale(
          child: Material(
            color: scheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(22),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onOpen,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (url != null)
                    FadeInOnce(
                      source: url,
                      builder: (_, frame) => RemoteImage(
                        url,
                        fit: BoxFit.cover,
                        alignment: const Alignment(0, -.4),
                        decodeWidth: box.maxWidth,
                        gaplessPlayback: true,
                        frameBuilder: frame,
                        errorBuilder: (_, _, _) => const SizedBox.shrink(),
                      ),
                    ),
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        stops: [.4, 1],
                        colors: [Colors.transparent, Color(0xD9000000)],
                      ),
                    ),
                  ),
                  Positioned(
                    left: 12,
                    top: 12,
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(8, 5, 10, 5),
                      decoration: BoxDecoration(
                        color: scheme.primary,
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.auto_awesome,
                            size: 14,
                            color: scheme.onPrimary,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            l10n.communityTodayPick,
                            style: context.texts.labelMedium!.copyWith(
                              color: scheme.onPrimary,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  Positioned(
                    left: 16,
                    right: 16,
                    bottom: 14,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (features.isNotEmpty)
                          Text(
                            features.join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: context.texts.labelSmall!.copyWith(
                              color: Colors.white.withValues(alpha: .78),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        const SizedBox(height: 2),
                        Text(
                          entry.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style:
                              (narrow
                                      ? context.texts.titleLarge
                                      : context.texts.headlineSmall)!
                                  .copyWith(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w800,
                                    height: 1.2,
                                  ),
                        ),
                        const SizedBox(height: 10),
                        if (narrow) ...[
                          author,
                          const SizedBox(height: 10),
                          Row(
                            children: [
                              Expanded(child: copy),
                              const SizedBox(width: 8),
                              Expanded(child: open),
                            ],
                          ),
                        ] else
                          Row(
                            children: [
                              Expanded(child: author),
                              const SizedBox(width: 12),
                              copy,
                              const SizedBox(width: 8),
                              open,
                            ],
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _byline(BuildContext context, CommunityInfo? c) {
    final who = (c?.author.isNotEmpty ?? false)
        ? c!.author
        : context.l10n.communityAnonymous;
    return Row(
      children: [
        CommunityAvatar(
          name: c?.author ?? '',
          url: c?.avatar ?? '',
          preset: c?.avatarPreset ?? '',
          size: 24,
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            who,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: context.texts.labelLarge!.copyWith(
              color: Colors.white,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        if ((c?.likes ?? 0) > 0) ...[
          const SizedBox(width: 10),
          Text(
            // U+FE0E:按文字字形画,别让 iOS 换成红色的 emoji 心
            '♥︎ ${c!.likes}',
            style: context.texts.labelMedium!.copyWith(
              color: Colors.white.withValues(alpha: .78),
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ],
    );
  }

  static const _pill = ButtonStyle(
    minimumSize: WidgetStatePropertyAll(Size(0, 38)),
    padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 14)),
    shape: WidgetStatePropertyAll(StadiumBorder()),
    visualDensity: VisualDensity.compact,
  );
}

// ---- 活跃创作者 ----

typedef CommunityCreator = ({
  String key,
  String name,
  String avatar,
  String preset,
  int count,
});

/// 投稿最多的几位:宽屏排成格子(最多两行),手机收成横滑一条。
/// 点一位 = 按这位筛;「查看全部」打开筛选面板。
class CommunityCreators extends StatelessWidget {
  const CommunityCreators({
    super.key,
    required this.creators,
    required this.onPick,
    required this.onSeeAll,
  });

  final List<CommunityCreator> creators;
  final void Function(CommunityCreator c) onPick;
  final VoidCallback onSeeAll;

  @override
  Widget build(BuildContext context) => MediaQuery.withClampedTextScaling(
    maxScaleFactor: _maxTextScale,
    child: LayoutBuilder(
      builder: (context, box) {
        final scheme = context.scheme;
        final s = communityTextScale(context);
        final w = box.maxWidth;
        // 给的高放得下格子就排格子,否则是一整行的横滑条
        final grid =
            box.maxHeight >=
            communityCreatorsGridHeight(w, creators.length, s) - .5;
        final Widget body;
        if (grid) {
          final cols = _tileCols(w);
          final tileW = (w - (cols - 1) * _tileGap) / cols;
          body = Wrap(
            spacing: _tileGap,
            runSpacing: _tileGap,
            children: [
              for (final c in creators.take(cols * 2))
                SizedBox(
                  width: tileW,
                  height: _tileH(s),
                  child: _tile(context, c),
                ),
            ],
          );
        } else {
          body = SizedBox(
            height: _tileH(s),
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: creators.length,
              separatorBuilder: (_, _) => const SizedBox(width: _tileGap),
              itemBuilder: (context, i) => SizedBox(
                width: _stripTileW,
                child: _tile(context, creators[i]),
              ),
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 22 * s,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      context.l10n.communityCreators,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      strutStyle: _strut(15, 22 / 15),
                      style: context.texts.titleSmall!.copyWith(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  InkWell(
                    onTap: onSeeAll,
                    borderRadius: BorderRadius.circular(8),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          context.l10n.communitySeeAll,
                          strutStyle: _strut(13, 22 / 13),
                          style: context.texts.labelLarge!.copyWith(
                            fontSize: 13,
                            color: scheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Icon(
                          Icons.chevron_right,
                          size: 18,
                          color: scheme.primary,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            body,
          ],
        );
      },
    ),
  );

  Widget _tile(BuildContext context, CommunityCreator c) {
    final scheme = context.scheme;
    return Material(
      color: scheme.surfaceContainer,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () {
          Haptics.selection();
          onPick(c);
        },
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 12, 8, 12),
          child: Column(
            children: [
              CommunityAvatar(
                name: c.name,
                url: c.avatar,
                preset: c.preset,
                size: 44,
              ),
              const SizedBox(height: 8),
              Text(
                c.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                strutStyle: _strut(13, 1.3),
                style: TextStyle(
                  fontSize: 13,
                  height: 1.3,
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                context.l10n.communityWorksN(c.count),
                maxLines: 1,
                strutStyle: _strut(11, 1.3),
                style: TextStyle(
                  fontSize: 11,
                  height: 1.3,
                  fontWeight: FontWeight.w500,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 创作者头像:有图用图(加载前和加载失败都垫着首字),没图是配色圆 + 首字。
class CommunityAvatar extends StatelessWidget {
  const CommunityAvatar({
    super.key,
    required this.name,
    this.url = '',
    this.preset = '',
    this.size = 40,
  });

  final String name;
  final String url;
  final String preset;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final pairs = [
      (scheme.primaryContainer, scheme.onPrimaryContainer),
      (scheme.tertiaryContainer, scheme.onTertiaryContainer),
      (scheme.secondaryContainer, scheme.onSecondaryContainer),
    ];
    final seed = preset == 'accent'
        ? 0
        : (preset.isNotEmpty ? preset : name).codeUnits.fold(
            0,
            (a, b) => a + b,
          );
    final (bg, fg) = pairs[seed % pairs.length];
    final trimmed = name.trim();
    final initial = trimmed.isEmpty
        ? ''
        : String.fromCharCode(trimmed.runes.first).toUpperCase();
    final base = Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(color: bg, shape: BoxShape.circle),
      child: initial.isEmpty
          ? Icon(Icons.person, size: size * .56, color: fg)
          : Text(
              initial,
              textScaler: TextScaler.noScaling,
              style: TextStyle(
                fontSize: size * .42,
                height: 1,
                fontWeight: FontWeight.w800,
                color: fg,
              ),
            ),
    );
    if (url.isEmpty) return base;
    return SizedBox.square(
      dimension: size,
      child: ClipOval(
        child: Stack(
          fit: StackFit.expand,
          children: [
            base,
            FadeInOnce(
              source: url,
              builder: (_, frame) => RemoteImage(
                url,
                fit: BoxFit.cover,
                decodeWidth: size,
                frameBuilder: frame,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---- 卡片 ----

/// 社区卡:圆角图(左上角模型 / 参数角标)+ 图下标题、喜欢数、署名。
/// 高由瀑布流给定(图高 + [communityFooterHeight]),这里按给的宽高铺。
class CommunityCard extends StatelessWidget {
  const CommunityCard({
    super.key,
    required this.codex,
    required this.entry,
    required this.media,
    required this.onTap,
    this.decodeWidth,
  });

  final CodexMeta codex;
  final CodexEntry entry;
  final CodexMedia media;
  final VoidCallback onTap;
  final double? decodeWidth;

  @override
  Widget build(BuildContext context) => MediaQuery.withClampedTextScaling(
    maxScaleFactor: _maxTextScale,
    child: LayoutBuilder(
      builder: (context, box) {
        final scheme = context.scheme;
        final c = entry.community;
        final url = codexImageUrl(codex, entry, media);
        final s = communityTextScale(context);
        final compact = box.maxWidth < _compactW;
        final badges = c == null || compact
            ? const <Widget>[]
            : communityCardBadges(context, c);
        return PressScale(
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(14),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          ColoredBox(color: scheme.surfaceContainerHighest),
                          if (url == null)
                            _placeholder(context)
                          else
                            FadeInOnce(
                              source: url,
                              builder: (_, frame) => RemoteImage(
                                url,
                                fit: BoxFit.cover,
                                alignment: const Alignment(0, -.5),
                                decodeWidth: decodeWidth,
                                gaplessPlayback: true,
                                frameBuilder: frame,
                                errorBuilder: (_, _, _) =>
                                    _placeholder(context),
                              ),
                            ),
                          if (badges.isNotEmpty)
                            Positioned(
                              left: 7,
                              top: 7,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                spacing: 4,
                                children: badges,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  SizedBox(
                    height: communityFooterHeight(box.maxWidth, s),
                    child: _footer(context, c, compact),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );

  Widget _footer(BuildContext context, CommunityInfo? c, bool compact) {
    final scheme = context.scheme;
    final size = compact ? 12.0 : 13.0;
    final title = Text(
      entry.title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      strutStyle: _strut(size, 1.25),
      style: TextStyle(
        fontSize: size,
        height: 1.25,
        fontWeight: FontWeight.w700,
        color: scheme.onSurface,
      ),
    );
    if (compact) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(2, 6, 2, 0),
        child: Align(alignment: Alignment.topLeft, child: title),
      );
    }
    final who = (c?.author.isNotEmpty ?? false)
        ? c!.author
        : context.l10n.communityAnonymous;
    final likes = c?.likes ?? 0;
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 7, 2, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: title),
              if (likes > 0) ...[
                const SizedBox(width: 6),
                Text(
                  '♥︎ $likes',
                  strutStyle: _strut(11, 16.25 / 11),
                  style: TextStyle(
                    fontSize: 11,
                    height: 16.25 / 11,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 2),
          Text(
            who,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            strutStyle: _strut(11, 1.3),
            style: TextStyle(
              fontSize: 11,
              height: 1.3,
              fontWeight: FontWeight.w500,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _placeholder(BuildContext context) {
    final scheme = context.scheme;
    return ColoredBox(
      color: scheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Center(
          child: Text(
            entry.title,
            maxLines: 4,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: context.texts.bodySmall!.copyWith(
              color: scheme.onSecondaryContainer,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ),
    );
  }
}
