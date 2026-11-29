import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/store/app_stores.dart';
import '../../core/theme/app_theme.dart';
import '../gallery/gallery_state.dart';
import '../gallery/models.dart' show ResultBadge;
import '../generate/models.dart'
    show GenParams, GenProvider, modelName, providerOfModel;
import '../local_gallery/local_gallery_state.dart';
import '../../l10n/l10n.dart';
import 'key_ledger.dart';
import 'stats_breakdown.dart';
import 'stats_charts.dart';
import 'stats_providers.dart' show fmtInt, sharePercents;
import 'stats_widgets.dart' show SkeletonBox, StatsCard;

/// 图库分析:按本机图库(生成历史 + 外部导入)统计。与「统计」主页不同,这里
/// 看的是**留在手里的作品**,不分 Bot / Key,删掉的图不算。
class GalleryAnalytics {
  const GalleryAnalytics({
    required this.totalImages,
    required this.totalBytes,
    required this.withMetadata,
    required this.generated,
    required this.imported,
    required this.saved,
    required this.favorites,
    required this.models,
    required this.samplers,
    required this.sizes,
    required this.orientation,
    required this.hours,
    required this.days,
    required this.tags,
    required this.stepsSum,
    required this.stepsN,
    required this.cfgSum,
    required this.cfgN,
    required this.withChars,
    required this.withVibes,
    required this.upscaled,
    required this.inpainted,
    required this.censored,
  });

  final int totalImages;
  final int totalBytes;
  final int withMetadata;
  final int generated;
  final int imported;

  /// 存进过系统相册的生成图。
  final int saved;

  /// 本地图库里标了收藏的。
  final int favorites;
  final List<NamedCount> models;
  final List<NamedCount> samplers;
  final List<NamedCount> sizes;
  final Map<Orientation3, int> orientation;
  final List<int> hours;

  /// `yyyy-MM-dd` → 张数(创作日历)。
  final Map<String, int> days;
  final List<NamedCount> tags;
  final int stepsSum;
  final int stepsN;
  final double cfgSum;
  final int cfgN;
  final int withChars;
  final int withVibes;
  final int upscaled;
  final int inpainted;
  final int censored;
}

/// 各渠道实际生效的采样器 / CFG(Anima、Krea 用各自那套,NAI 用 Medium 档固定值)。
String _samplerOf(GenParams p) => switch (providerOfModel(p.model)) {
  GenProvider.anima => p.animaSampler,
  GenProvider.krea => p.kreaSampler,
  GenProvider.nai => p.naiSampler,
};

double _cfgOf(GenParams p) => switch (providerOfModel(p.model)) {
  GenProvider.anima => p.animaCfg,
  GenProvider.krea => p.kreaCfg,
  GenProvider.nai => p.cfg,
};

final _weightPrefix = RegExp(r'^-?\d+(\.\d+)?::');
final _brackets = RegExp(r'[{}\[\]()]');
final _sdWeight = RegExp(r':-?\d+(\.\d+)?$');
final _digits = RegExp(r'^[\d.\s]+$');

/// 提示词拆成标签:按逗号 / 换行 / `|` 切,去掉 NAI 的 `{}` `[]`、数值权重
/// `1.2::词::`、SD 的 `(词:1.2)`,统一小写。一张图里同一个词只算一次。
Set<String> promptTags(String prompt) {
  final out = <String>{};
  for (var t in prompt.split(RegExp(r'[,\n|]'))) {
    t = t.trim().replaceFirst(_weightPrefix, '').replaceAll('::', '');
    t = t.replaceAll(_brackets, '').trim().replaceFirst(_sdWeight, '').trim();
    if (t.isEmpty || t.length > 40 || _digits.hasMatch(t)) continue;
    out.add(t.toLowerCase());
  }
  return out;
}

final galleryAnalyticsProvider = FutureProvider.autoDispose<GalleryAnalytics>((
  ref,
) async {
  final local = ref.watch(localGalleryProvider).items;
  final generated = ref.watch(galleryProvider).results;
  final store = ref.read(appStoresProvider).gallery;

  final models = <String, int>{};
  final samplers = <String, int>{};
  final sizes = <String, int>{};
  final orient = <Orientation3, int>{};
  final hours = List.filled(24, 0);
  final days = <String, int>{};
  final tags = <String, int>{};
  var totalImages = 0, totalBytes = 0, withMetadata = 0;
  var nGen = 0, nImported = 0, saved = 0, favorites = 0;
  var stepsSum = 0, stepsN = 0, cfgN = 0, withChars = 0, withVibes = 0;
  var cfgSum = 0.0;
  var upscaled = 0, inpainted = 0, censored = 0;

  void bump<K>(Map<K, int> m, K k) => m[k] = (m[k] ?? 0) + 1;

  void add({
    required int width,
    required int height,
    required int bytes,
    required int createdAt,
    String model = '',
    String sampler = '',
    String prompt = '',
    int steps = 0,
    double? cfg,
    bool metadata = false,
  }) {
    totalImages++;
    totalBytes += bytes;
    if (metadata) withMetadata++;
    if (width > 0 && height > 0) bump(sizes, '$width×$height');
    if (orientationOf(width, height) case final o?) bump(orient, o);
    if (model.trim().isNotEmpty) bump(models, modelName(model.trim()));
    if (sampler.trim().isNotEmpty) bump(samplers, sampler.trim());
    if (steps > 0) {
      stepsSum += steps;
      stepsN++;
    }
    if (cfg != null && cfg > 0) {
      cfgSum += cfg;
      cfgN++;
    }
    for (final t in promptTags(prompt)) {
      bump(tags, t);
    }
    // 时刻未知(0)的老记录不进日历和时段,免得全堆在「今天」
    if (createdAt > 0) {
      final at = DateTime.fromMillisecondsSinceEpoch(createdAt);
      hours[at.hour]++;
      bump(days, KeyLedgerStore.dayKey(at));
    }
  }

  for (final item in local) {
    // History entries are references to the generated gallery, not another
    // image. Count them in the generated pass below so statistics stay
    // one-row/one-file even though the local catalog exposes them too.
    if (item.favorite) favorites++;
    if (item.isHistoryReference) continue;
    nImported++;
    if (item.characters.any((c) => c.prompt.trim().isNotEmpty)) withChars++;
    add(
      width: item.width,
      height: item.height,
      bytes: item.sizeBytes,
      createdAt: item.createdAt,
      model: item.model,
      sampler: item.sampler,
      prompt: item.prompt,
      steps: item.steps,
      metadata: item.hasMetadata,
    );
  }
  for (final result in generated) {
    nGen++;
    if (result.saved) saved++;
    switch (result.badge) {
      case ResultBadge.upscaled:
        upscaled++;
      case ResultBadge.inpaint:
        inpainted++;
      case ResultBadge.censored:
        censored++;
      case ResultBadge.none:
        break;
    }
    final input =
        result.input ??
        (result.hasInput ? await store.readInput(result.id) : null);
    if (input != null) {
      if (input.characters.any((c) => c.positive.trim().isNotEmpty)) {
        withChars++;
      }
      if (input.vibes.isNotEmpty) withVibes++;
    }
    final p = input?.params;
    add(
      width: result.width,
      height: result.height,
      bytes: result.bytes?.length ?? await store.imageLength(result.id) ?? 0,
      createdAt: result.createdAt,
      model: p?.model ?? '',
      sampler: p == null ? '' : _samplerOf(p),
      prompt: input?.prompt ?? '',
      steps: p?.activeSteps ?? 0,
      cfg: p == null ? null : _cfgOf(p),
      metadata: input != null,
    );
  }

  List<NamedCount> ranked(Map<String, int> m, [int? limit]) {
    final l = [for (final e in m.entries) NamedCount(e.key, e.value, 0)]
      ..sort((a, b) {
        final c = b.count.compareTo(a.count);
        return c != 0 ? c : a.name.compareTo(b.name);
      });
    return limit == null ? l : l.take(limit).toList();
  }

  return GalleryAnalytics(
    totalImages: totalImages,
    totalBytes: totalBytes,
    withMetadata: withMetadata,
    generated: nGen,
    imported: nImported,
    saved: saved,
    favorites: favorites,
    models: ranked(models),
    samplers: ranked(samplers, 6),
    sizes: ranked(sizes),
    orientation: orient,
    hours: hours,
    days: days,
    tags: ranked(tags, 24),
    stepsSum: stepsSum,
    stepsN: stepsN,
    cfgSum: cfgSum,
    cfgN: cfgN,
    withChars: withChars,
    withVibes: withVibes,
    upscaled: upscaled,
    inpainted: inpainted,
    censored: censored,
  );
});

/// 图库分析页。
class GalleryStatsPage extends ConsumerWidget {
  const GalleryStatsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(galleryAnalyticsProvider);
    final l10n = context.l10n;
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.stGalleryTitle),
        actions: [
          IconButton(
            tooltip: l10n.stRefresh,
            icon: const Icon(Icons.refresh),
            onPressed: () => ref.invalidate(galleryAnalyticsProvider),
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, box) {
          final wide = box.maxWidth >= 720;
          final pad = wide ? 24.0 : 14.0;
          // 刷新时先留着旧数据,算完再换,不闪回骨架
          final data = async.value;
          final Widget body = data != null
              ? _Dashboard(data: data, wide: wide)
              : async.hasError
              ? StatsCard(child: Text('${l10n.stLoadFailed}:${async.error}'))
              : const _Loading();
          return ListView(
            padding: EdgeInsets.fromLTRB(pad, 8, pad, 28),
            children: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1180),
                  child: AnimatedSwitcher(
                    duration: Motion.medium,
                    switchInCurve: Motion.standard,
                    switchOutCurve: Motion.standard,
                    layoutBuilder: (cur, prev) => Stack(
                      alignment: Alignment.topCenter,
                      children: [...prev, ?cur],
                    ),
                    child: KeyedSubtree(
                      key: ValueKey(data != null),
                      child: body,
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      CardGrid(
        children: [
          for (var i = 0; i < 4; i++)
            const SkeletonBox(width: double.infinity, height: 92, radius: 16),
        ],
      ),
      const SizedBox(height: 12),
      const SkeletonBox(width: double.infinity, height: 190, radius: 16),
      const SizedBox(height: 12),
      const SkeletonBox(width: double.infinity, height: 160, radius: 16),
    ],
  );
}

class _Dashboard extends StatefulWidget {
  const _Dashboard({required this.data, required this.wide});

  final GalleryAnalytics data;
  final bool wide;

  @override
  State<_Dashboard> createState() => _DashboardState();
}

class _DashboardState extends State<_Dashboard> {
  int? _hourPicked;

  @override
  Widget build(BuildContext context) {
    final d = widget.data;
    final l10n = context.l10n;
    if (d.totalImages == 0) {
      return StatsCard(
        child: Row(
          children: [
            const IconChip(Icons.photo_library_outlined),
            const SizedBox(width: 10),
            Text(
              l10n.stNoGallery,
              style: context.texts.bodySmall!.copyWith(
                color: context.scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }

    var order = 0;
    Widget s(Widget w) => StaggerIn(index: order++, child: w);
    int pct(int part) =>
        d.totalImages <= 0 ? 0 : (part * 100 / d.totalImages).round();

    final cards = <Widget>[
      if (d.models.isNotEmpty) _modelCard(context, d),
      _canvasCard(context, d),
      if (d.hours.any((h) => h > 0)) _hoursCard(context, d),
      if (d.samplers.isNotEmpty) _samplerCard(context, d),
      if (d.upscaled + d.inpainted + d.censored > 0) _postCard(context, d),
      if (d.tags.isNotEmpty) _tagsCard(context, d),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        s(
          CardGrid(
            children: [
              MetricCard(
                icon: Icons.photo_library_outlined,
                label: l10n.stWorks,
                value: d.totalImages,
                caption:
                    '${l10n.stGenerated} ${fmtInt(d.generated)} · '
                    '${l10n.stImported} ${fmtInt(d.imported)}',
              ),
              MetricCard(
                icon: Icons.storage_outlined,
                label: l10n.stStorage,
                value: d.totalBytes,
                format: (v) => _bytes(v.round()),
                caption: d.totalImages == 0
                    ? null
                    : '≈ ${_bytes(d.totalBytes ~/ d.totalImages)} / ${l10n.unitImages}',
              ),
              MetricCard(
                icon: Icons.description_outlined,
                label: l10n.stWithParams,
                value: d.withMetadata,
                caption: l10n.stShareOf('${pct(d.withMetadata)}'),
              ),
              MetricCard(
                icon: Icons.download_done_outlined,
                label: l10n.stSavedToPhotos,
                value: d.saved,
                caption: d.favorites > 0
                    ? '${l10n.stFavorites} ${fmtInt(d.favorites)}'
                    : l10n.stShareOf('${pct(d.saved)}'),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (d.days.isNotEmpty) ...[
          s(_calendarCard(context, d)),
          const SizedBox(height: 12),
        ],
        TwoColumn(wide: widget.wide, children: [for (final c in cards) s(c)]),
      ],
    );
  }

  Widget _calendarCard(BuildContext context, GalleryAnalytics d) {
    final l10n = context.l10n;
    final now = DateTime.now();
    final streak = streaksOf(d.days, now);
    return SectionCard(
      icon: Icons.calendar_month_outlined,
      title: l10n.stCreationCalendar,
      trailing: streak.current < 2
          ? null
          : Text(
              l10n.stStreak(streak.current),
              style: context.texts.labelSmall!.copyWith(
                color: context.scheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
      child: ActivityCalendar(
        days: d.days,
        now: now,
        summary: (weeks) {
          final today = DateTime(now.year, now.month, now.day);
          final from = KeyLedgerStore.dayKey(
            DateTime(
              today.year,
              today.month,
              today.day - (now.weekday - 1) - 7 * (weeks - 1),
            ),
          );
          final active = d.days.entries
              .where((e) => e.value > 0 && e.key.compareTo(from) >= 0)
              .length;
          return l10n.stCalendarSummary(weeks, active, streak.longest);
        },
      ),
    );
  }

  Widget _modelCard(BuildContext context, GalleryAnalytics d) {
    final l10n = context.l10n;
    final head = d.models.take(kSeriesSlots).toList();
    final tail = d.models.skip(kSeriesSlots);
    final rows = <(String, int, Color)>[
      for (final (i, m) in head.indexed)
        (m.name, m.count, context.seriesColor(i)),
      if (tail.isNotEmpty)
        (l10n.stOther, tail.fold(0, (a, m) => a + m.count), context.otherColor),
    ];
    final total = rows.fold(0, (a, r) => a + r.$2);
    final pcts = sharePercents([for (final r in rows) r.$2]);
    return SectionCard(
      icon: Icons.donut_large_outlined,
      title: l10n.stModels,
      child: Row(
        children: [
          RingChart(
            size: 118,
            thickness: 13,
            shares: [
              for (final r in rows) (value: r.$2.toDouble(), color: r.$3),
            ],
            center: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedCount(
                  total,
                  style: mono(context, size: 17, weight: FontWeight.w700),
                ),
                Text(
                  l10n.unitImages,
                  style: context.texts.labelSmall!.copyWith(
                    color: context.scheme.outline,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              children: [
                for (final (i, r) in rows.indexed)
                  LegendRow(
                    color: r.$3,
                    name: r.$1,
                    value: fmtInt(r.$2),
                    percent: pcts[i],
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _canvasCard(BuildContext context, GalleryAnalytics d) {
    final l10n = context.l10n;
    final scheme = context.scheme;
    final o = d.orientation;
    final oPct = sharePercents([
      o[Orientation3.portrait] ?? 0,
      o[Orientation3.landscape] ?? 0,
      o[Orientation3.square] ?? 0,
    ]);
    final sizes = d.sizes.take(4).toList();
    final maxSize = sizes.isEmpty ? 0 : sizes.first.count;
    final sizeTotal = d.sizes.fold(0, (a, n) => a + n.count);
    int pct(int n) =>
        d.totalImages <= 0 ? 0 : (n * 100 / d.totalImages).round();
    final facts = <(IconData, String)>[
      if (d.stepsN > 0)
        (Icons.stairs_outlined, l10n.stAvgSteps(fmtInt(d.stepsSum / d.stepsN))),
      if (d.cfgN > 0)
        (Icons.tune, l10n.stAvgCfg((d.cfgSum / d.cfgN).toStringAsFixed(1))),
      if (d.withChars > 0)
        (Icons.groups_outlined, '${l10n.stWithChars} ${pct(d.withChars)}%'),
      if (d.withVibes > 0)
        (Icons.palette_outlined, '${l10n.stWithVibes} ${pct(d.withVibes)}%'),
    ];

    return SectionCard(
      icon: Icons.aspect_ratio,
      title: l10n.stCanvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (o.isNotEmpty)
            Row(
              children: [
                for (final (i, (kind, label)) in [
                  (Orientation3.portrait, l10n.stPortrait),
                  (Orientation3.landscape, l10n.stLandscape),
                  (Orientation3.square, l10n.stSquare),
                ].indexed) ...[
                  if (i > 0) const SizedBox(width: 8),
                  Expanded(
                    child: OrientationCell(
                      kind: kind,
                      label: label,
                      percent: oPct[i],
                      count: o[kind] ?? 0,
                    ),
                  ),
                ],
              ],
            ),
          if (sizes.isNotEmpty) ...[
            const SizedBox(height: 14),
            Text(
              l10n.stTopSizes,
              style: context.texts.labelSmall!.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 2),
            for (final z in sizes)
              RankRow(
                name: z.name,
                value: fmtInt(z.count),
                fraction: maxSize == 0 ? 0 : z.count / maxSize,
                trailing: sizeTotal == 0
                    ? null
                    : '${(z.count * 100 / sizeTotal).round()}%',
              ),
          ],
          if (facts.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (icon, text) in facts)
                  FactChip(icon: icon, text: text),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _hoursCard(BuildContext context, GalleryAnalytics d) {
    final l10n = context.l10n;
    var peak = 0;
    for (var h = 1; h < 24; h++) {
      if (d.hours[h] > d.hours[peak]) peak = h;
    }
    String hh(int h) => '${h.toString().padLeft(2, '0')}:00';
    return SectionCard(
      icon: Icons.schedule_outlined,
      title: l10n.stHours,
      trailing: Text(
        l10n.stPeakHour('$peak'),
        style: context.texts.labelSmall!.copyWith(
          color: context.scheme.primary,
          fontWeight: FontWeight.w600,
        ),
      ),
      child: BarTrend(
        height: 72,
        showAverage: false,
        bars: [
          for (var h = 0; h < 24; h++)
            BarDatum(
              value: d.hours[h].toDouble(),
              label: h % 6 == 0 ? '$h' : '',
              emphasize: h == peak,
            ),
        ],
        selected: _hourPicked,
        onSelect: (i) => setState(() => _hourPicked = i),
        tooltip: (h) =>
            l10n.stHourTip(hh(h), hh((h + 1) % 24), fmtInt(d.hours[h])),
      ),
    );
  }

  Widget _samplerCard(BuildContext context, GalleryAnalytics d) {
    final total = d.samplers.fold(0, (a, n) => a + n.count);
    final max = d.samplers.first.count;
    return SectionCard(
      icon: Icons.tune,
      title: context.l10n.stSamplers,
      child: Column(
        children: [
          for (final s in d.samplers)
            RankRow(
              name: s.name,
              value: fmtInt(s.count),
              fraction: max == 0 ? 0 : s.count / max,
              trailing: total == 0
                  ? null
                  : '${(s.count * 100 / total).round()}%',
            ),
        ],
      ),
    );
  }

  Widget _postCard(BuildContext context, GalleryAnalytics d) {
    final l10n = context.l10n;
    final cells = [
      (Icons.zoom_in, l10n.stUpscaled, d.upscaled),
      (Icons.brush_outlined, l10n.stInpainted, d.inpainted),
      (Icons.blur_on, l10n.stCensored, d.censored),
    ];
    return SectionCard(
      icon: Icons.auto_fix_high_outlined,
      title: l10n.stProcessing,
      child: Row(
        children: [
          for (final (i, (icon, label, n)) in cells.indexed) ...[
            if (i > 0) const SizedBox(width: 8),
            Expanded(
              child: _CountCell(icon: icon, label: label, count: n),
            ),
          ],
        ],
      ),
    );
  }

  Widget _tagsCard(BuildContext context, GalleryAnalytics d) {
    final scheme = context.scheme;
    final max = d.tags.first.count;
    return SectionCard(
      icon: Icons.sell_outlined,
      title: context.l10n.stTopTags,
      note: context.l10n.stTopTagsNote,
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final (i, t) in d.tags.indexed)
            _TagChip(
              text: t.name,
              count: t.count,
              // 越常用底色越深,前三名再加粗
              weight: max <= 0 ? 0 : t.count / max,
              strong: i < 3,
              scheme: scheme,
            ),
        ],
      ),
    );
  }
}

class _CountCell extends StatelessWidget {
  const _CountCell({
    required this.icon,
    required this.label,
    required this.count,
  });

  final IconData icon;
  final String label;
  final int count;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh.withValues(alpha: .6),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 15, color: scheme.primary),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.texts.labelSmall!.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          AnimatedCount(
            count,
            style: mono(
              context,
              size: 17,
              weight: FontWeight.w700,
              color: count > 0 ? scheme.onSurface : scheme.outline,
            ),
          ),
        ],
      ),
    );
  }
}

class _TagChip extends StatelessWidget {
  const _TagChip({
    required this.text,
    required this.count,
    required this.weight,
    required this.strong,
    required this.scheme,
  });

  final String text;
  final int count;
  final double weight;
  final bool strong;
  final ColorScheme scheme;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 5, 8, 5),
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: .06 + .16 * weight),
        borderRadius: BorderRadius.circular(99),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 220),
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.texts.labelMedium!.copyWith(
                color: scheme.onSurface,
                fontWeight: strong ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ),
          const SizedBox(width: 5),
          Text(
            fmtInt(count),
            style: mono(
              context,
              size: 10.5,
              weight: FontWeight.w600,
              color: scheme.primary,
            ),
          ),
        ],
      ),
    );
  }
}

String _bytes(int value) {
  if (value >= 1 << 30) {
    return '${(value / (1 << 30)).toStringAsFixed(1)} GB';
  }
  if (value >= 1 << 20) {
    return '${(value / (1 << 20)).toStringAsFixed(1)} MB';
  }
  if (value >= 1 << 10) {
    return '${(value / (1 << 10)).toStringAsFixed(0)} KB';
  }
  return '$value B';
}
