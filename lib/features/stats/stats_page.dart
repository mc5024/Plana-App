import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/store/ui_prefs.dart';

import '../../core/auth/auth_mode.dart';
import '../../core/auth/bot_session_store.dart';
import '../../core/net/backend_client.dart';
import '../../core/store/app_stores.dart';
import '../../core/theme/app_skin.dart';
import '../../core/theme/app_theme.dart';
import '../generate/widgets/common.dart' show sharedAxisRoute;
import 'day_detail_page.dart';
import 'gallery_stats_page.dart';
import 'key_ledger.dart';
import 'platform_page.dart';
import 'stats_breakdown.dart';
import 'stats_charts.dart';
import 'stats_period_bar.dart';
import 'stats_providers.dart';
import 'stats_widgets.dart';
import 'wallet_page.dart';
import '../../l10n/l10n.dart';

/// 统计主页:右上角下拉切数据源(Bot 服务端 / 直连 Key 本机)。
///
/// 自上而下:粒度(日 / 周 / 月 / 年 / 自选)+ 翻页条(往前翻、点段名跳转)
/// → 概览(张数 + 点数 + 较上期 + 可点可拖的趋势柱)→ 八格指标 → 明细分析
/// (模型 / 画幅与参数 / 出图时段 / 点数去向 / 活跃日历 / 累计)→ 钱包、
/// 全平台、图库分析入口。宽屏(iPad)明细卡排成两栏。
///
/// 数据:Bot 的本日 / 本周 / 本月合计与逐日走服务端汇总端点;别的段(今年、
/// 往前翻的、自选的)服务端没有汇总口径,由逐笔 `/api/user/stats/calls` 自己
/// 汇总(一次最多 1000 条,拿满就拆段重拉,见 [fetchAllCalls])。Key 全从本机
/// 账本算:按天聚合覆盖全部留存的日子,逐笔明细只留最近
/// [KeyLedgerStore.maxGens] 条 —— 分布样本不全时卡上注明,不把部分当整体。
class StatsPage extends ConsumerStatefulWidget {
  const StatsPage({super.key});

  @override
  ConsumerState<StatsPage> createState() => _StatsPageState();
}

/// 一屏要用的数,Bot / Key 两套数据源各自填进来,下面的卡只认这一份。
class _StatsData {
  _StatsData({
    required this.byDay,
    required this.byHour,
    required this.seriesLoading,
    required this.images,
    required this.pts,
    required this.totalsLoading,
    required this.prevImages,
    required this.prevPts,
    required this.sample,
    required this.sampleLoading,
    required this.free,
    required this.avgPrice,
    required this.v5,
    required this.v5Pts,
    required this.allImages,
    required this.allPts,
    required this.allV5,
    required this.allFree,
    required this.allLoading,
    this.spend,
    this.days,
  });

  /// 逐日 `yyyy-MM-dd` → (张, 点);拉不到 / 还在拉为 null。
  final Map<String, (int, int)>? byDay;

  /// 逐小时 (张, 点),日档趋势用。
  final List<(int, int)>? byHour;
  final bool seriesLoading;
  final int? images;
  final int? pts;
  final bool totalsLoading;

  /// 上期(本期比同期,过完的段比整段)张数;null = 拿不到可比的数。
  final int? prevImages;
  final int? prevPts;
  final UsageSample? sample;
  final bool sampleLoading;
  final int? free;
  final double? avgPrice;
  final int? v5;
  final int? v5Pts;
  final int? allImages;
  final int? allPts;
  final int? allV5;
  final int? allFree;
  final bool allLoading;

  /// 点数去向(仅 Key:生成 / Vibe 编码 / 超分)。
  final ({int gen, int vibe, int ups})? spend;

  /// 逐日张数(仅 Key,活跃日历用)。
  final Map<String, int>? days;
}

class _StatsPageState extends ConsumerState<StatsPage> {
  late bool _bot;

  /// 粒度。**与平台页共用一份记忆**(今年 / 自选平台页没有,它按本月看)——
  /// 两页问的是同一件事:我习惯看多长时间。自选段不记,下次进来回到上次的粒度。
  late StatsSpan _span = switch (ref.read(uiPrefsProvider).statsRange) {
    'today' => StatsSpan.day,
    'month' => StatsSpan.month,
    'year' => StatsSpan.year,
    _ => StatsSpan.week,
  };

  /// 正在看的那一段。每次进来都是本期。
  late StatsPeriod _period = StatsPeriod.of(_span, DateTime.now());

  /// 翻页条上一次往哪翻(段名滑动的方向)。
  int _dir = 0;

  /// 趋势图选中柱;换范围/换数据源都清空。
  int? _picked;

  /// 出图时段图选中的小时。
  int? _hourPicked;

  /// 趋势图看点数(否则看张数)。
  bool _trendPts = false;

  /// 模型分布按点数算(否则按张数)。
  bool _modelPts = false;

  @override
  void initState() {
    super.initState();
    // 默认跟当前接入方式;下拉可随时切看另一套
    _bot = ref.read(authModeProvider).value != AuthMode.token;
  }

  void _push(Widget page) => Navigator.of(context).push(sharedAxisRoute(page));

  void _show(StatsPeriod p, {int? dir}) {
    if (p == _period) return;
    setState(() {
      _dir = dir ?? p.start.compareTo(_period.start).sign;
      _span = p.span;
      _period = p;
      _picked = null;
      _hourPicked = null;
    });
  }

  /// 换粒度。看着本期就换到新粒度的本期;往前翻过就留在那附近(拿原来那段的
  /// 最后一天落到新粒度里),不把人拽回今天。选「自选」先弹起止日期,取消不换。
  Future<void> _setSpan(StatsSpan v) async {
    final now = DateTime.now();
    if (v == StatsSpan.custom) {
      final p = await pickStatsPeriod(
        context,
        span: v,
        current: _period,
        floor: _floor(now),
        now: now,
      );
      if (p != null && mounted) _show(p, dir: 0);
      return;
    }
    final pref = switch (v) {
      StatsSpan.day => 'today',
      StatsSpan.week => 'week',
      StatsSpan.year => 'year',
      _ => 'month',
    };
    ref
        .read(uiPrefsProvider.notifier)
        .patch((p) => p.copyWith(statsRange: pref));
    final anchor = _period.isCurrent(now) ? now : _period.lastDay;
    _show(StatsPeriod.of(v, anchor), dir: 0);
  }

  /// 最早能翻到哪天:Key 是本机账本最早有记录的那天;Bot 是全平台第一条记录
  /// (拿不到就从 2023 年起 —— 空着的段照常显示「没有出图」)。
  DateTime _floor(DateTime now) {
    final today = DateTime(now.year, now.month, now.day);
    if (_bot) {
      final first = DateTime.tryParse(
        ref.read(platformAllProvider).value?.firstRecord ?? '',
      );
      return first == null
          ? DateTime(2023)
          : DateTime(first.year, first.month, first.day);
    }
    final ledger = ref.read(appStoresProvider).ledger;
    var floor = today;
    for (final k in ledger.days.keys) {
      final d = DateTime.tryParse(k);
      if (d != null && d.isBefore(floor)) floor = d;
    }
    for (final ts in [
      if (ledger.gens.isNotEmpty) ledger.gens.last.ts,
      if (ledger.ops.isNotEmpty) ledger.ops.last.ts,
    ]) {
      final t = DateTime.fromMillisecondsSinceEpoch(ts);
      final d = DateTime(t.year, t.month, t.day);
      if (d.isBefore(floor)) floor = d;
    }
    return floor;
  }

  Future<void> _pick(DateTime now) async {
    final p = await pickStatsPeriod(
      context,
      span: _span,
      current: _period,
      floor: _floor(now),
      now: now,
    );
    if (p != null && mounted) _show(p);
  }

  @override
  Widget build(BuildContext context) {
    final session = ref.watch(botSessionProvider).value;
    final ledger = ref.watch(appStoresProvider).ledger;

    return Scaffold(
      appBar: AppBar(
        title: Text(context.l10n.stats),
        actions: [
          _ModePill(
            bot: _bot,
            onChanged: (v) => setState(() {
              _bot = v;
              _picked = null;
              _hourPicked = null;
            }),
          ),
          const SizedBox(width: 14),
        ],
      ),
      body: ListenableBuilder(
        listenable: ledger.rev,
        builder: (context, _) => LayoutBuilder(
          builder: (context, box) {
            final wide = box.maxWidth >= 720;
            final pad = wide ? 24.0 : 14.0;
            return RefreshIndicator(
              onRefresh: () async {
                ref.invalidate(userStatsProvider);
                ref.invalidate(userStatsAllProvider);
                ref.invalidate(userDailyProvider);
                ref.invalidate(walletSummaryProvider);
                ref.invalidate(platformHourlyProvider);
                ref.invalidate(windowUsageProvider);
              },
              child: ListView(
                padding: EdgeInsets.fromLTRB(pad, 8, pad, 28),
                children: [
                  Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1180),
                      // 换数据源整页重新错落入场;换范围只让数字和图形过渡
                      child: KeyedSubtree(
                        key: ValueKey(_bot),
                        child: _body(context, wide, session != null),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _body(BuildContext context, bool wide, bool hasSession) {
    var order = 0;
    Widget s(Widget w) => StaggerIn(index: order++, child: w);
    final now = DateTime.now();
    final l10n = context.l10n;
    if (_bot) ref.watch(platformAllProvider); // 最早能翻到哪天要用

    final seg = SegmentSwitch<StatsSpan>(
      items: [
        (StatsSpan.day, l10n.stSpanDay),
        (StatsSpan.week, l10n.stSpanWeek),
        (StatsSpan.month, l10n.stSpanMonth),
        (StatsSpan.year, l10n.stSpanYear),
        (StatsSpan.custom, l10n.stSpanCustom),
      ],
      value: _span,
      onChanged: _setSpan,
    );
    final bar = PeriodBar(
      period: _period,
      now: now,
      direction: _dir,
      canBack: _period.shift(-1).end.isAfter(_floor(now)),
      canForward: !_period.shift(1).isFuture(now),
      onShift: (n) => _show(_period.shift(n), dir: n),
      onPick: () => _pick(now),
      onReset: () => _show(StatsPeriod.of(_span, now)),
    );
    // 宽屏一行排开,手机上下两行
    final range = wide
        ? Row(
            children: [
              SizedBox(width: 400, child: seg),
              const SizedBox(width: 12),
              Flexible(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 520),
                  child: bar,
                ),
              ),
            ],
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [seg, const SizedBox(height: 8), bar],
          );

    if (_bot && !hasSession) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          range,
          const SizedBox(height: 14),
          s(StatsCard(child: Text(context.l10n.notAvailableYet))),
          const SizedBox(height: 12),
          s(_entries(context, wide, hasSession)),
        ],
      );
    }

    final d = _bot ? _botData(now) : _keyData(now);
    final series = _series(d, now);
    final cards = <Widget>[
      ..._sampleCards(context, d),
      if (d.spend != null && _spendTotal(d.spend!) > 0) _spendCard(context, d),
      if (d.days != null) _calendarCard(context, d.days!),
      _allTimeCard(context, d),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        range,
        const SizedBox(height: 14),
        s(_heroCard(context, d, series, now, wide)),
        const SizedBox(height: 12),
        s(_metrics(context, d, series, now)),
        const SizedBox(height: 12),
        TwoColumn(wide: wide, children: [for (final c in cards) s(c)]),
        const SizedBox(height: 12),
        s(_entries(context, wide, hasSession)),
      ],
    );
  }

  // ── 数据 ────────────────

  _StatsData _botData(DateTime now) {
    final w = _period.window(now);
    final usageAsync = ref.watch(windowUsageProvider(w));
    final u = usageAsync.value;
    final prev = ref.watch(windowUsageProvider(_period.prevWindow(now))).value;
    final prevOk = prev != null && !prev.sample.truncated;
    final allAsync = ref.watch(userStatsAllProvider);
    final all = allAsync.value;
    final uLoading = usageAsync.isLoading && u == null;

    // 本日 / 本周 / 本月:合计走服务端汇总(权威、便宜);周 / 月的逐日也是。
    // 其余的段全由逐笔汇总
    final server = serverRangeOf(_period, now);
    int? images = u?.images, pts = u?.pts, v5 = u?.v5, v5Pts = u?.v5Pts;
    var totalsLoading = uLoading;
    Map<String, (int, int)>? byDay = u?.byDay;
    var seriesLoading = uLoading;
    if (server != null) {
      final stAsync = ref.watch(userStatsProvider(server));
      final st = stAsync.value;
      images = st?.imageCalls;
      pts = st?.pointsSpent;
      v5 = st?.v5Calls;
      v5Pts = st?.v5Points;
      totalsLoading = stAsync.isLoading;
      if (server != 'today') {
        final dailyAsync = ref.watch(userDailyProvider(server));
        final daily = dailyAsync.value;
        byDay = daily == null
            ? null
            : {for (final d in daily) d.date: (d.imageCalls, d.pointsSpent)};
        seriesLoading = dailyAsync.isLoading && daily == null;
      }
    }

    return _StatsData(
      byDay: byDay,
      byHour: u?.byHour,
      seriesLoading: seriesLoading,
      images: images,
      pts: pts,
      totalsLoading: totalsLoading,
      prevImages: prevOk ? prev.images : null,
      prevPts: prevOk ? prev.pts : null,
      sample: u?.sample,
      sampleLoading: uLoading,
      free: u?.free,
      avgPrice: u?.sample.breakdown.avgPtsPerPaid,
      v5: v5,
      v5Pts: v5Pts,
      allImages: all?.imageCalls,
      allPts: all?.pointsSpent,
      allV5: all?.v5Calls,
      allFree: null,
      allLoading: allAsync.isLoading && all == null,
    );
  }

  _StatsData _keyData(DateTime now) {
    final ledger = ref.read(appStoresProvider).ledger;
    final u = WindowUsage.fromLedger(ledger, _period.window(now), now);
    final pw = _period.prevWindow(now);
    final prevSum = ledger.sumWindow(pw.start, pw.end);
    final paid = u.images - u.free;
    return _StatsData(
      byDay: u.byDay,
      byHour: u.byHour,
      seriesLoading: false,
      images: u.images,
      pts: u.pts,
      totalsLoading: false,
      prevImages: prevSum.images,
      prevPts: prevSum.pts,
      sample: u.sample,
      sampleLoading: false,
      free: u.free,
      avgPrice: paid <= 0 ? null : u.spend!.gen / paid,
      v5: u.v5,
      v5Pts: u.v5Pts,
      allImages: ledger.totalImages,
      allPts: ledger.totalPts,
      allV5: ledger.totalV5,
      allFree: ledger.totalFree,
      allLoading: false,
      spend: u.spend,
      days: {for (final e in ledger.days.entries) e.key: e.value.images},
    );
  }

  int _spendTotal(({int gen, int vibe, int ups}) s) => s.gen + s.vibe + s.ups;

  // ── 概览 + 趋势 ────────────────

  Widget _heroCard(
    BuildContext context,
    _StatsData d,
    List<TrendPoint> series,
    DateTime now,
    bool wide,
  ) {
    final scheme = context.scheme;
    final l10n = context.l10n;
    final unit = barUnitOf(_period);
    final picked = _picked != null && _picked! < series.length
        ? series[_picked!]
        : null;
    final big = mono(context, size: 38, weight: FontWeight.w700);

    return StatsCard(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  l10n.stScopeGens(periodScope(context, _period, now)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.texts.labelLarge!.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              AnimatedSwitcher(
                duration: Motion.fast,
                switchInCurve: Motion.standard,
                switchOutCurve: Motion.standard,
                child: KeyedSubtree(
                  key: ValueKey('$_period-${d.prevImages}-${d.images}'),
                  child: _deltaChip(context, d, now),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          // 各槽位一律按最终文本的行高预留,数字到位时高度不变,页面不跳
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              if (d.totalsLoading && d.images == null)
                SkeletonText(sample: '0,000', style: big, width: 110)
              else if (d.images == null)
                Text('—', style: big)
              else
                AnimatedCount(d.images!, style: big),
              const SizedBox(width: 6),
              Text(
                l10n.unitImages,
                style: context.texts.bodyMedium!.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          if (d.totalsLoading && d.pts == null)
            SkeletonText(
              sample: l10n.costPts('0,000'),
              style: context.texts.labelMedium!,
              width: 84,
            )
          else
            Text(
              l10n.costPts(d.pts == null ? '—' : fmtInt(d.pts!)),
              style: context.texts.labelMedium!.copyWith(color: scheme.outline),
            ),
          const SizedBox(height: 14),
          Row(
            children: [
              Text(
                switch (unit) {
                  BarUnit.hour => l10n.stTrendHourly,
                  BarUnit.day => l10n.stTrendDaily,
                  BarUnit.month => l10n.stTrendMonthly,
                },
                style: context.texts.labelMedium!.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              SizedBox(
                width: 116,
                child: SegmentSwitch<bool>(
                  dense: true,
                  items: [(false, l10n.stByImages), (true, l10n.stByPoints)],
                  value: _trendPts,
                  onChanged: (v) => setState(() => _trendPts = v),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          if (d.seriesLoading && series.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 30, bottom: 18),
              child: SkeletonBox(
                width: double.infinity,
                height: wide ? 190 : 140,
                radius: 10,
              ),
            )
          else if (series.isEmpty)
            SizedBox(
              height: 120,
              child: Center(
                child: Text(
                  l10n.noData,
                  style: context.texts.labelSmall!.copyWith(
                    color: scheme.outline,
                  ),
                ),
              ),
            )
          else
            BarTrend(
              height: wide ? 190 : 140,
              bars: _bars(series, now),
              selected: _picked,
              onSelect: (i) => setState(() => _picked = i),
              tooltip: (i) => l10n.stTip(
                series[i].full,
                fmtInt(series[i].images),
                fmtInt(series[i].pts),
              ),
            ),
          // 选中某柱:下面展开那一格的明细入口;取消就收起
          AnimatedSize(
            duration: Motion.reduced(context) ? Duration.zero : Motion.medium,
            curve: Motion.emphasized,
            alignment: Alignment.topCenter,
            child: picked == null
                ? const SizedBox(width: double.infinity)
                : _pickedRow(context, series, picked),
          ),
        ],
      ),
    );
  }

  /// 较上期。本期还没过完时比同期(今日档不算百分比:拿还没过完的今天比
  /// 整天的昨天没意义,只把昨天的数摆出来当参照);过完的段比整个上一段。
  Widget _deltaChip(BuildContext context, _StatsData d, DateTime now) {
    final l10n = context.l10n;
    final prev = d.prevImages;
    final cur = d.images;
    if (prev == null || cur == null) return const SizedBox.shrink();
    final toDate = _period.comparesToDate(now);
    if (toDate && _span == StatsSpan.day) {
      return _Chip(icon: Icons.history, text: l10n.stYesterdayN(fmtInt(prev)));
    }
    final label = toDate
        ? switch (_span) {
            StatsSpan.week => l10n.stVsLastWeek,
            StatsSpan.year => l10n.stVsLastYear,
            _ => l10n.stVsLastMonth,
          }
        : switch (_span) {
            StatsSpan.day => l10n.stVsPrevDay,
            StatsSpan.week => l10n.stVsPrevWeek,
            StatsSpan.month => l10n.stVsPrevMonth,
            StatsSpan.year => l10n.stVsPrevYear,
            StatsSpan.custom => l10n.stVsPrevDays(_period.days),
          };
    if (prev == 0) {
      if (cur == 0) return const SizedBox.shrink();
      return _Chip(
        icon: Icons.north_east,
        text: '$label · ${l10n.stPrevNone}',
        up: true,
      );
    }
    final pct = ((cur - prev) / prev * 100).round();
    return _Chip(
      icon: pct > 0
          ? Icons.north_east
          : pct < 0
          ? Icons.south_east
          : Icons.remove,
      text: pct == 0
          ? '$label ${l10n.unchanged}'
          : '$label ${pct > 0 ? '+' : ''}$pct%',
      up: pct > 0,
    );
  }

  List<BarDatum> _bars(List<TrendPoint> series, DateTime now) {
    final n = series.length;
    final unit = barUnitOf(_period);
    final nowIdx = _nowIndex(series, now);
    String axis(int i, TrendPoint p) {
      if (n <= 12) return p.label;
      switch (unit) {
        case BarUnit.hour:
          return i % 6 == 0 ? p.label : '';
        case BarUnit.day:
          // 首尾 + 每 5 天(长的自选段每 10 天);离末根太近的省掉,免得挤
          if (i == 0 || i == n - 1) return p.label;
          final step = n > 45 ? 10 : 5;
          return (i + 1) % step == 0 && n - 1 - i >= 3 ? p.label : '';
        case BarUnit.month:
          return i % (n / 8).ceil() == 0 ? p.label : '';
      }
    }

    return [
      for (final (i, p) in series.indexed)
        BarDatum(
          value: (_trendPts ? p.pts : p.images).toDouble(),
          label: axis(i, p),
          future: nowIdx >= 0 && i > nowIdx,
          emphasize: i == nowIdx,
        ),
    ];
  }

  /// 「现在」落在哪根;看的不是本期就没有(-1)。
  int _nowIndex(List<TrendPoint> series, DateTime now) {
    if (!_period.isCurrent(now)) return -1;
    for (var i = series.length - 1; i >= 0; i--) {
      final at = series[i].at;
      if (at != null && !at.isAfter(now)) return i;
    }
    return -1;
  }

  /// 选中某柱时的明细行:较上一格 + 两个当日明细入口(与指标格同版式,不跳版)。
  /// 按月的柱(年档)没有「当日」:换成当月点数 + 「看这个月」,点了就翻到那个月。
  Widget _pickedRow(
    BuildContext context,
    List<TrendPoint> series,
    TrendPoint picked,
  ) {
    final scheme = context.scheme;
    final l10n = context.l10n;
    final unit = barUnitOf(_period);
    final i = series.indexOf(picked);
    final prev = i > 0 ? series[i - 1] : null;
    final delta = prev == null ? null : picked.images - prev.images;
    final months = unit == BarUnit.month;
    final (:n, :loading) = months
        ? (n: null, loading: false)
        : _billedCount(picked);

    return Column(
      children: [
        Divider(
          height: 18,
          thickness: .5,
          color: scheme.outlineVariant.withValues(alpha: .5),
        ),
        Row(
          children: [
            Expanded(
              child: StatTile(
                icon: delta == null || delta == 0
                    ? Icons.remove
                    : (delta > 0 ? Icons.north_east : Icons.south_east),
                label: switch (unit) {
                  BarUnit.hour => l10n.vsPrevSlot,
                  BarUnit.day => l10n.vsPrevDay,
                  BarUnit.month => l10n.vsPrevMonth,
                },
                value: delta == null
                    ? '—'
                    : (delta == 0
                          ? context.l10n.unchanged
                          : '${delta > 0 ? '+' : ''}${fmtInt(delta)}'),
                suffix: delta == null || delta == 0
                    ? null
                    : context.l10n.unitImages,
              ),
            ),
            if (months) ...[
              Expanded(
                child: StatTile(
                  icon: Icons.toll_outlined,
                  label: _bot ? l10n.stPointsSpent : l10n.estimatedSpend,
                  value: fmtInt(picked.pts),
                  suffix: l10n.stUnitPts,
                ),
              ),
              Expanded(
                child: _DetailEntry(
                  icon: Icons.calendar_view_month_outlined,
                  label: l10n.stOpenMonth,
                  value: fmtInt(picked.images),
                  unit: l10n.unitImages,
                  onTap: () => _show(
                    StatsPeriod.of(StatsSpan.month, picked.at!),
                    dir: 0,
                  ),
                ),
              ),
            ] else ...[
              Expanded(
                child: _DetailEntry(
                  icon: _bot
                      ? Icons.account_balance_wallet_outlined
                      : Icons.toll_outlined,
                  label: _bot
                      ? DayDetailMode.points.botTitle
                      : DayDetailMode.points.title,
                  value: n == null ? null : fmtInt(n),
                  unit: l10n.unitTxns,
                  loading: loading,
                  onTap: () => _openDay(picked, DayDetailMode.points),
                ),
              ),
              Expanded(
                child: _DetailEntry(
                  icon: Icons.photo_library_outlined,
                  label: l10n.genDetails,
                  value: fmtInt(picked.images),
                  unit: l10n.unitImages,
                  onTap: () => _openDay(picked, DayDetailMode.gens),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 4),
      ],
    );
  }

  // ── 指标 ────────────────

  /// 八格指标。活跃 / 峰值 / 平均:日档按小时格算,别的按天算(年档的柱是
  /// 按月的,但「最高单日」还是那一天);只算已经到了的格,还没到的不进分母。
  Widget _metrics(
    BuildContext context,
    _StatsData d,
    List<TrendPoint> series,
    DateTime now,
  ) {
    final l10n = context.l10n;
    final today = barUnitOf(_period) == BarUnit.hour;
    final toDate = _period.comparesToDate(now);
    final List<TrendPoint> cells;
    if (today) {
      final nowIdx = _nowIndex(series, now);
      cells = nowIdx < 0 ? series : series.sublist(0, nowIdx + 1);
    } else if (d.byDay == null) {
      cells = const [];
    } else {
      cells = [
        for (final b in elapsedDaysOf(_period, now, d.byDay!))
          TrendPoint(
            label: '',
            full: _md(b.at, now),
            images: b.images,
            pts: b.pts,
            at: b.at,
          ),
      ];
    }
    TrendPoint? peak;
    var active = 0;
    for (final p in cells) {
      if (peak == null || p.images > peak.images) peak = p;
      if (p.images > 0) active++;
    }
    final peakOk = peak != null && peak.images > 0;
    final sl = d.seriesLoading;
    final tl = d.totalsLoading;
    final images = d.images;
    final pts = d.pts;
    int? share(int? part, int? whole) =>
        part == null || whole == null || whole <= 0
        ? null
        : (part * 100 / whole).round();
    String? shareText(int? p) => p == null ? null : l10n.stShareOf('$p');

    return CardGrid(
      children: [
        MetricCard(
          icon: Icons.toll_outlined,
          label: _bot ? l10n.stPointsSpent : l10n.estimatedSpend,
          value: pts,
          suffix: l10n.stUnitPts,
          caption: d.prevPts == null
              ? null
              : (!toDate
                    ? l10n.stPrevPtsFull(fmtInt(d.prevPts!))
                    : today
                    ? l10n.stPrevPtsToday(fmtInt(d.prevPts!))
                    : l10n.stPrevPts(fmtInt(d.prevPts!))),
          loading: tl,
        ),
        MetricCard(
          icon: Icons.calendar_today_outlined,
          label: today ? l10n.activeSlots : l10n.activeDays,
          value: cells.isEmpty ? null : active,
          suffix: cells.isEmpty ? null : '/ ${cells.length}',
          progress: cells.isEmpty ? null : active / cells.length,
          loading: sl,
        ),
        MetricCard(
          icon: Icons.trending_up,
          label: today ? l10n.peakSlot : l10n.peakDay,
          value: peakOk ? peak.images : (sl ? null : 0),
          suffix: l10n.unitImages,
          caption: peakOk ? peak.full : null,
          loading: sl,
        ),
        MetricCard(
          icon: Icons.equalizer,
          label: today ? l10n.avgPerSlot : l10n.avgPerDay,
          value: active == 0
              ? (sl ? null : 0)
              : cells.fold(0, (s, p) => s + p.images) / active,
          suffix: l10n.unitImages,
          caption: today ? l10n.stByActiveSlots : l10n.stByActiveDays,
          loading: sl,
        ),
        MetricCard(
          icon: Icons.redeem_outlined,
          label: l10n.stFreeImages,
          value: d.free,
          suffix: l10n.unitImages,
          caption: shareText(
            share(d.free, _bot ? d.sample?.breakdown.total : images),
          ),
          loading: d.sampleLoading,
        ),
        MetricCard(
          icon: Icons.sell_outlined,
          label: l10n.stAvgPrice,
          value: d.avgPrice,
          format: (v) => v >= 100 ? fmtInt(v) : v.toStringAsFixed(1),
          suffix: l10n.stUnitPts,
          caption: l10n.stPaidOnly,
          loading: d.sampleLoading,
        ),
        MetricCard(
          icon: Icons.auto_awesome_outlined,
          label: l10n.v5Gens,
          value: d.v5,
          suffix: l10n.unitImages,
          caption: shareText(share(d.v5, images)),
          loading: tl,
        ),
        MetricCard(
          icon: Icons.toll,
          label: l10n.v5Anlas,
          value: d.v5Pts,
          suffix: l10n.stUnitPts,
          caption: shareText(share(d.v5Pts, pts)),
          loading: tl,
        ),
      ],
    );
  }

  // ── 明细分析 ────────────────

  String? _sampleNote(BuildContext context, UsageSample s) =>
      s.truncated ? context.l10n.stSampleNote(fmtInt(s.breakdown.total)) : null;

  List<Widget> _sampleCards(BuildContext context, _StatsData d) {
    if (d.sampleLoading) {
      return [
        SectionCard(
          icon: Icons.donut_large_outlined,
          title: context.l10n.stModels,
          child: const SkeletonBox(
            width: double.infinity,
            height: 120,
            radius: 10,
          ),
        ),
        SectionCard(
          icon: Icons.aspect_ratio,
          title: context.l10n.stCanvas,
          child: const SkeletonBox(
            width: double.infinity,
            height: 120,
            radius: 10,
          ),
        ),
      ];
    }
    final s = d.sample;
    if (s == null) return const [];
    if (s.breakdown.total == 0) {
      return [
        StatsCard(
          child: Row(
            children: [
              const IconChip(Icons.insights_outlined),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  context.l10n.stNoGensRange,
                  style: context.texts.bodySmall!.copyWith(
                    color: context.scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ];
    }
    return [
      _modelCard(context, s),
      _canvasCard(context, s),
      if (barUnitOf(_period) != BarUnit.hour) _hoursCard(context, s),
    ];
  }

  Widget _modelCard(BuildContext context, UsageSample s) {
    final l10n = context.l10n;
    final scheme = context.scheme;
    final b = s.breakdown;
    // 颜色跟着模型走(按张数排的名次),切「按点数」不换色
    final ranked = b.models;
    final head = ranked.take(kSeriesSlots).toList();
    final tail = ranked.skip(kSeriesSlots);
    final rows = <({String name, int count, int pts, Color color})>[
      for (final (i, m) in head.indexed)
        (
          name: m.name,
          count: m.count,
          pts: m.pts,
          color: context.seriesColor(i),
        ),
      if (tail.isNotEmpty)
        (
          name: l10n.stOther,
          count: tail.fold(0, (a, m) => a + m.count),
          pts: tail.fold(0, (a, m) => a + m.pts),
          color: context.otherColor,
        ),
    ];
    int v(({String name, int count, int pts, Color color}) r) =>
        _modelPts ? r.pts : r.count;
    final total = rows.fold(0, (a, r) => a + v(r));
    final pcts = sharePercents([for (final r in rows) v(r)]);

    final Widget body;
    if (rows.isEmpty) {
      body = Text(
        l10n.stNoModelInfo,
        style: context.texts.bodySmall!.copyWith(color: scheme.outline),
      );
    } else {
      body = Row(
        children: [
          RingChart(
            size: 118,
            thickness: 13,
            shares: [
              for (final r in rows) (value: v(r).toDouble(), color: r.color),
            ],
            center: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_modelPts && total == 0)
                  Text(
                    l10n.stAllFree,
                    style: context.texts.labelSmall!.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  )
                else ...[
                  AnimatedCount(
                    total,
                    style: mono(context, size: 17, weight: FontWeight.w700),
                  ),
                  Text(
                    _modelPts ? l10n.stUnitPts : l10n.unitImages,
                    style: context.texts.labelSmall!.copyWith(
                      color: scheme.outline,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              children: [
                for (final (i, r) in rows.indexed)
                  LegendRow(
                    color: r.color,
                    name: r.name,
                    value: fmtInt(v(r)),
                    percent: pcts[i],
                  ),
              ],
            ),
          ),
        ],
      );
    }

    return SectionCard(
      icon: Icons.donut_large_outlined,
      title: l10n.stModels,
      note: _sampleNote(context, s),
      trailing: SizedBox(
        width: 108,
        child: SegmentSwitch<bool>(
          dense: true,
          items: [(false, l10n.stByImages), (true, l10n.stByPoints)],
          value: _modelPts,
          onChanged: (v) => setState(() => _modelPts = v),
        ),
      ),
      child: body,
    );
  }

  Widget _canvasCard(BuildContext context, UsageSample s) {
    final l10n = context.l10n;
    final scheme = context.scheme;
    final b = s.breakdown;
    final o = b.orientation;
    final oTotal = o.values.fold(0, (a, n) => a + n);
    final oPct = sharePercents([
      o[Orientation3.portrait] ?? 0,
      o[Orientation3.landscape] ?? 0,
      o[Orientation3.square] ?? 0,
    ]);
    final sizes = b.sizes.take(4).toList();
    final maxSize = sizes.isEmpty ? 0 : sizes.first.count;
    final sizeTotal = b.sizes.fold(0, (a, n) => a + n.count);
    final facts = <(IconData, String)>[
      if (b.avgSteps case final st?)
        (Icons.stairs_outlined, l10n.stAvgSteps(fmtInt(st))),
      if (b.total > 0)
        (
          Icons.brush_outlined,
          l10n.stImg2imgShare('${(b.img2img * 100 / b.total).round()}'),
        ),
      if (_bot && b.total > 0)
        (
          Icons.face_retouching_natural,
          l10n.stCharRefShare('${(b.withCharRefs * 100 / b.total).round()}'),
        ),
    ];

    return SectionCard(
      icon: Icons.aspect_ratio,
      title: l10n.stCanvas,
      note: _sampleNote(context, s),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (oTotal > 0)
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

  Widget _hoursCard(BuildContext context, UsageSample s) {
    final l10n = context.l10n;
    final b = s.breakdown;
    final peak = b.peakHour;
    String hh(int h) => '${h.toString().padLeft(2, '0')}:00';
    return SectionCard(
      icon: Icons.schedule_outlined,
      title: l10n.stHours,
      note: _sampleNote(context, s),
      trailing: peak == null
          ? null
          : Text(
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
              value: b.hours[h].toDouble(),
              label: h % 6 == 0 ? '$h' : '',
              emphasize: h == peak,
            ),
        ],
        selected: _hourPicked,
        onSelect: (i) => setState(() => _hourPicked = i),
        tooltip: (h) =>
            l10n.stHourTip(hh(h), hh((h + 1) % 24), fmtInt(b.hours[h])),
      ),
    );
  }

  Widget _spendCard(BuildContext context, _StatsData d) {
    final l10n = context.l10n;
    final s = d.spend!;
    final rows = [
      (l10n.stSpendGen, s.gen, context.seriesColor(0)),
      (l10n.vibeEncoding, s.vibe, context.seriesColor(1)),
      (l10n.upscale4x, s.ups, context.seriesColor(2)),
    ];
    final pcts = sharePercents([for (final r in rows) r.$2]);
    return SectionCard(
      icon: Icons.pie_chart_outline,
      title: l10n.stSpend,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ShareBar(
            shares: [
              for (final r in rows) (value: r.$2.toDouble(), color: r.$3),
            ],
          ),
          const SizedBox(height: 10),
          for (final (i, r) in rows.indexed)
            LegendRow(
              color: r.$3,
              name: r.$1,
              value: fmtInt(r.$2),
              percent: pcts[i],
            ),
        ],
      ),
    );
  }

  Widget _calendarCard(BuildContext context, Map<String, int> days) {
    final l10n = context.l10n;
    final now = DateTime.now();
    final streak = streaksOf(days, now);
    return SectionCard(
      icon: Icons.calendar_month_outlined,
      title: l10n.stCalendar,
      // 连续一天不算「连续」,两天起才挂出来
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
        days: days,
        now: now,
        summary: (weeks) {
          final today = DateTime(now.year, now.month, now.day);
          final start = DateTime(
            today.year,
            today.month,
            today.day - (now.weekday - 1) - 7 * (weeks - 1),
          );
          final from = KeyLedgerStore.dayKey(start);
          final active = days.entries
              .where((e) => e.value > 0 && e.key.compareTo(from) >= 0)
              .length;
          return l10n.stCalendarSummary(weeks, active, streak.longest);
        },
      ),
    );
  }

  Widget _allTimeCard(BuildContext context, _StatsData d) {
    final l10n = context.l10n;
    final cells = <(String, int?, String)>[
      (l10n.stTotalImages, d.allImages, l10n.unitImages),
      (l10n.stTotalPts, d.allPts, l10n.stUnitPts),
      (l10n.v5Gens, d.allV5, l10n.unitImages),
      if (!_bot) (l10n.stFreeImages, d.allFree, l10n.unitImages),
    ];
    return SectionCard(
      icon: Icons.all_inclusive,
      title: l10n.stAllTime,
      // 窄卡上四个数排两列(一行挤不下),三个数和宽卡一行排开(数字按宽度缩)
      child: LayoutBuilder(
        builder: (context, box) {
          final cols = box.maxWidth >= 420 || cells.length == 3
              ? cells.length
              : 2;
          final w = box.maxWidth / cols;
          return Wrap(
            runSpacing: 12,
            children: [
              for (final (label, v, unit) in cells)
                SizedBox(
                  width: w,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        height: 26,
                        child: d.allLoading && v == null
                            ? const Align(
                                alignment: Alignment.centerLeft,
                                child: SkeletonBox(width: 48, height: 14),
                              )
                            : FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerLeft,
                                child: Row(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.baseline,
                                  textBaseline: TextBaseline.alphabetic,
                                  children: [
                                    if (v == null)
                                      Text('—', style: mono(context, size: 18))
                                    else
                                      AnimatedCount(
                                        v,
                                        style: mono(
                                          context,
                                          size: 18,
                                          weight: FontWeight.w700,
                                        ),
                                      ),
                                    const SizedBox(width: 3),
                                    Text(
                                      unit,
                                      style: context.texts.labelSmall!.copyWith(
                                        color: context.scheme.outline,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.labelSmall!.copyWith(
                          color: context.scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  // ── 入口 ────────────────

  Widget _entries(BuildContext context, bool wide, bool hasSession) {
    final items = <Widget>[
      // 钱包(服务端计费)与全平台大盘都只对 Bot 有意义,Key 模式不列
      if (_bot && hasSession) _walletEntry(context),
      if (_bot) _platformEntry(context),
      _EntryCard(
        icon: Icons.bar_chart_outlined,
        title: context.l10n.stGalleryEntry,
        subWidget: Text(
          context.l10n.stGalleryEntrySub,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: context.texts.labelSmall!.copyWith(
            color: context.scheme.onSurfaceVariant,
          ),
        ),
        onTap: () => _push(const GalleryStatsPage()),
      ),
    ];
    if (wide) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final (i, w) in items.indexed) ...[
            if (i > 0) const SizedBox(width: 12),
            Expanded(child: w),
          ],
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (i, w) in items.indexed) ...[
          if (i > 0) const SizedBox(height: 10),
          w,
        ],
      ],
    );
  }

  /// 该格笔数:Key 数本机(计费生成 + 单笔操作);
  /// Bot 数当天的钱包流水(与详情页同一 provider,进页时命中缓存)。
  /// 拉取中 loading 为真 → 入口数值位显示骨架;拉不到 n 为 null → 「—」。
  ({int? n, bool loading}) _billedCount(TrendPoint p) {
    if (!_bot) {
      final ledger = ref.read(appStoresProvider).ledger;
      final key = KeyLedgerStore.dayKey(_dayOf(p));
      return (
        n:
            ledger.gensForDay(key).where((g) => g.pts > 0).length +
            ledger.opsForDay(key).length,
        loading: false,
      );
    }
    final day = ref.watch(dayDetailsProvider(_dayOf(p)));
    return (n: day.value?.items.length, loading: day.isLoading);
  }

  /// 选中格归属的那一天(小时格就是那天)。
  DateTime _dayOf(TrendPoint p) {
    final at = p.at ?? _period.start;
    return DateTime(at.year, at.month, at.day);
  }

  /// `MM-dd`;不是今年的带上年份。
  String _md(DateTime d, DateTime now) {
    final k = KeyLedgerStore.dayKey(d);
    return d.year == now.year ? k.substring(5) : k;
  }

  /// 打开选中格所属那天的明细。日档选的是时段,归属仍是那一天。
  void _openDay(TrendPoint picked, DayDetailMode mode) {
    final now = DateTime.now();
    final day = _dayOf(picked);
    _push(
      DayDetailPage(
        bot: _bot,
        day: day,
        label: day == DateTime(now.year, now.month, now.day)
            ? context.l10n.today
            : _md(day, now),
        mode: mode,
      ),
    );
  }

  /// 当前这段的趋势柱:日档 24 小时、周 / 月 / 短的自选段逐日、年和长的自选段
  /// 逐月(见 [barUnitOf]、[bucketsOf])。逐日的数本来就只有「有记录的天」
  /// (Bot 服务端 `stats/daily` 也是,源码 `all_days = sorted(set(...))`),
  /// 空档天在这里补 0,柱子才和日期对得上。
  List<TrendPoint> _series(_StatsData d, DateTime now) {
    final unit = barUnitOf(_period);
    if (unit == BarUnit.hour ? d.byHour == null : d.byDay == null) {
      return const [];
    }
    final ml = MaterialLocalizations.of(context);
    final today = DateTime(now.year, now.month, now.day);
    String hh(int h) => '${(h % 24).toString().padLeft(2, '0')}:00';
    const weekLabels = ['一', '二', '三', '四', '五', '六', '日'];
    final buckets = bucketsOf(
      _period,
      now,
      byDay: d.byDay ?? const {},
      byHour: d.byHour,
    );
    return [
      for (final (i, b) in buckets.indexed)
        TrendPoint(
          label: switch (unit) {
            BarUnit.hour => '${b.at.hour}',
            BarUnit.day when _span == StatsSpan.week =>
              weekLabels[b.at.weekday - 1],
            // 自选段跨月:起头和每月 1 号标上月份
            BarUnit.day
                when _span == StatsSpan.custom && (i == 0 || b.at.day == 1) =>
              '${b.at.month}/${b.at.day}',
            BarUnit.day => '${b.at.day}',
            BarUnit.month => '${b.at.month}',
          },
          full: switch (unit) {
            BarUnit.hour =>
              DateTime(b.at.year, b.at.month, b.at.day) == today
                  ? l10nNow.todayRange(hh(b.at.hour), hh(b.at.hour + 1))
                  : '${_md(b.at, now)} ${hh(b.at.hour)}–${hh(b.at.hour + 1)}',
            BarUnit.day => _md(b.at, now),
            BarUnit.month => ml.formatMonthYear(b.at),
          },
          images: b.images,
          pts: b.pts,
          at: b.at,
        ),
    ];
  }

  /// 钱包入口(Bot)。
  ///
  /// 这里原来是两本账 ——「NAI 账单」(按月阶梯分摊)和「算力账单」(租卡 +
  /// 视频按次实付);2026-10-18 起服务端并成了一个钱包,副行直接报余额。
  Widget _walletEntry(BuildContext context) {
    final scheme = context.scheme;
    final async = ref.watch(walletSummaryProvider);
    final w = async.value;
    final style = context.texts.labelSmall!.copyWith(
      color: scheme.onSurfaceVariant,
    );
    final Widget sub;
    if (async.isLoading && w == null) {
      sub = SkeletonText(
        sample: '余额 ¥000.00',
        style: context.texts.labelSmall!,
        width: 84,
      );
    } else if (w == null) {
      sub = Text('余额 · 流水 · 充值', style: style);
    } else {
      sub = Text.rich(
        TextSpan(
          children: [
            const TextSpan(text: '余额 '),
            TextSpan(
              text: fmtFen(w.balanceFen, sign: false),
              // 欠着钱标警示色:不点进去也该看得出来
              style: w.owing
                  ? TextStyle(color: scheme.error, fontWeight: FontWeight.w600)
                  : null,
            ),
            if (w.pendingRentalCount > 0) const TextSpan(text: ' · 租卡进行中'),
          ],
        ),
        style: style,
      );
    }
    return _EntryCard(
      icon: Icons.account_balance_wallet_outlined,
      title: '钱包',
      subWidget: sub,
      onTap: () => _push(const WalletPage()),
    );
  }

  Widget _platformEntry(BuildContext context) {
    final scheme = context.scheme;
    final heatAsync = ref.watch(platformHourlyProvider((HourlyKind.calls, 7)));
    final heat = heatAsync.value;
    // 副行三态(骨架 / 文案 / 热力条)高度不一,统一装进等高槽位
    Widget sub;
    if (heatAsync.isLoading && heat == null) {
      sub = const SkeletonBox(width: 178, height: 8, radius: 3);
    } else if (heat == null || heat.cells.isEmpty) {
      sub = Text(
        '当期指标 · 负载时段 · 平均耗时',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: context.texts.labelSmall!.copyWith(
          color: scheme.onSurfaceVariant,
        ),
      );
    } else {
      final byHour = {for (final c in heat.cells) c.hour: c.avg};
      final max = heat.cells.fold(0.0, (m, c) => c.avg > m ? c.avg : m);
      sub = Row(
        children: [
          for (var h = 0; h < 24; h += 2)
            Flexible(
              child: Padding(
                padding: const EdgeInsets.only(right: 2),
                child: Container(
                  width: 13,
                  height: 8,
                  decoration: BoxDecoration(
                    color: HeatCard.cellColor(
                      scheme,
                      max <= 0 ? 0 : (byHour[h] ?? 0) / max,
                    ),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ),
        ],
      );
    }
    return _EntryCard(
      icon: Icons.public,
      title: '全平台统计',
      subWidget: SizedBox(
        height: 16,
        child: Align(alignment: Alignment.centerLeft, child: sub),
      ),
      onTap: () => _push(const PlatformPage()),
    );
  }
}

/// 概览右上角的「较上期」小胶囊。增长用主色淡底,持平 / 下降用中性底 ——
/// 多花了点不算好事也不算坏事,不借用状态色。
class _Chip extends StatelessWidget {
  const _Chip({required this.icon, required this.text, this.up = false});

  final IconData icon;
  final String text;
  final bool up;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final fg = up ? scheme.primary : scheme.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.fromLTRB(7, 3, 9, 3),
      decoration: BoxDecoration(
        color: up
            ? scheme.primary.withValues(alpha: .12)
            : scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(99),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: fg),
          const SizedBox(width: 3),
          Text(
            text,
            style: context.texts.labelSmall!.copyWith(
              color: fg,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

/// 明细入口:内部结构与 [StatTile] 完全一致(标签行 + 数值行),
/// 只在数值右侧多一个箭头 —— 这样和相邻的指标格严格等高,选中态不跳版。
class _DetailEntry extends StatelessWidget {
  const _DetailEntry({
    required this.icon,
    required this.label,
    required this.value,
    required this.unit,
    required this.onTap,
    this.loading = false,
  });

  final IconData icon;
  final String label;

  /// 数值位(如笔数/张数);null 时显示「—」。
  final String? value;
  final String unit;
  final bool loading;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 14, color: scheme.onSurfaceVariant),
              const SizedBox(width: 5),
              Flexible(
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
          const SizedBox(height: 4),
          if (loading && value == null)
            SkeletonText(
              sample: '0,000',
              style: mono(context, size: 17),
              width: 44,
            )
          else
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(value ?? '—', style: mono(context, size: 17)),
                const SizedBox(width: 4),
                Text(
                  unit,
                  style: context.texts.labelSmall!.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 2),
                Icon(Icons.chevron_right, size: 16, color: scheme.primary),
              ],
            ),
        ],
      ),
    );
  }
}

/// 右上角数据源下拉:当前值 + 展开箭头,菜单里两项带选中勾。
class _ModePill extends StatelessWidget {
  const _ModePill({required this.bot, required this.onChanged});

  final bool bot;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    PopupMenuItem<bool> item(bool isBot, IconData icon, String label) =>
        PopupMenuItem(
          value: isBot,
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(icon),
            title: Text(label),
            trailing: bot == isBot
                ? Icon(Icons.check, size: 18, color: scheme.primary)
                : null,
          ),
        );

    return PopupMenuButton<bool>(
      tooltip: context.l10n.dataSource,
      position: PopupMenuPosition.under,
      onSelected: onChanged,
      itemBuilder: (_) => [
        item(true, Icons.smart_toy_outlined, context.l10n.botAuth),
        item(false, Icons.key, context.l10n.directKey),
      ],
      child: Container(
        padding: const EdgeInsets.fromLTRB(11, 6, 7, 6),
        decoration: ShapeDecoration(
          shape: StadiumBorder(side: BorderSide(color: scheme.outlineVariant)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              bot ? Icons.smart_toy_outlined : Icons.key,
              size: 14,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 5),
            Text(
              bot ? 'Bot' : 'Key',
              style: context.texts.labelMedium!.copyWith(
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(width: 1),
            Icon(
              Icons.arrow_drop_down,
              size: 18,
              color: scheme.onSurfaceVariant,
            ),
          ],
        ),
      ),
    );
  }
}

/// 入口卡(同「我的」页版式:图标块 + 标题/副行 + chevron)。
class _EntryCard extends StatelessWidget {
  const _EntryCard({
    required this.icon,
    required this.title,
    required this.subWidget,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final Widget subWidget;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Lifted(
      radius: BorderRadius.circular(16),
      child: Material(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 13, 11, 13),
            child: Row(
              children: [
                IconChip(icon, size: 32),
                const SizedBox(width: 12),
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
                      const SizedBox(height: 3),
                      subWidget,
                    ],
                  ),
                ),
                Icon(Icons.chevron_right, size: 20, color: scheme.outline),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
