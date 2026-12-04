import 'package:flutter/foundation.dart' show immutable;

import '../../core/net/backend_client.dart' show CallRecord;
import '../generate/models.dart' show modelName;
import 'day_detail_page.dart' show modelLabel;
import 'key_ledger.dart';

/// 统计页「明细分析」那几张卡的数据层:把 Bot 逐笔(`/api/user/stats/calls`)和
/// Key 本机逐笔([KeyGen])统一成 [UsageRecord],再聚合成 [UsageBreakdown]。
/// 纯计算、不碰 UI,方便单测钉住口径。

/// 一张图的用量记录。
class UsageRecord {
  const UsageRecord({
    required this.time,
    this.width = 0,
    this.height = 0,
    this.steps = 0,
    this.model = '',
    this.pts = 0,
    this.img2img = false,
    this.charRefs = 0,
  });

  /// Bot 逐笔。模型是服务端 id(`nai-diffusion-4-5-full`),转成展示名再归类。
  factory UsageRecord.fromCall(CallRecord c) => UsageRecord(
    time: c.time?.toLocal(),
    width: c.width,
    height: c.height,
    steps: c.steps,
    model: c.model.isEmpty ? '' : modelName(modelLabel(c.model)),
    pts: c.anlas,
    img2img: c.img2img,
    charRefs: c.charRefs,
  );

  /// Key 本机逐笔。模型已是展示名(`NAI 4.5 Full`)。
  factory UsageRecord.fromKeyGen(KeyGen g) => UsageRecord(
    time: DateTime.fromMillisecondsSinceEpoch(g.ts),
    width: g.width,
    height: g.height,
    steps: g.steps,
    model: g.model.isEmpty ? '' : modelName(g.model),
    pts: g.pts,
    img2img: g.inpaint,
  );

  final DateTime? time;
  final int width;
  final int height;
  final int steps;
  final String model;

  /// 该张扣的点数;0 = 免费档。
  final int pts;

  /// 图生图 / 重绘(Bot 的 i2i,Key 的 inpaint)。
  final bool img2img;
  final int charRefs;
}

/// 分布里的一项:名字 + 张数 + 点数。
class NamedCount {
  const NamedCount(this.name, this.count, this.pts);

  final String name;
  final int count;
  final int pts;
}

/// 画幅朝向。阈值 5%:832×1216 是竖图,1024×1024 是方图,1024×1000 也算方。
enum Orientation3 { portrait, landscape, square }

Orientation3? orientationOf(int w, int h) {
  if (w <= 0 || h <= 0) return null;
  final r = w / h;
  if (r > 1.05) return Orientation3.landscape;
  if (r < 1 / 1.05) return Orientation3.portrait;
  return Orientation3.square;
}

class UsageBreakdown {
  const UsageBreakdown({
    required this.total,
    required this.free,
    required this.pts,
    required this.models,
    required this.sizes,
    required this.orientation,
    required this.hours,
    required this.stepsSum,
    required this.stepsN,
    required this.img2img,
    required this.withCharRefs,
  });

  static const empty = UsageBreakdown(
    total: 0,
    free: 0,
    pts: 0,
    models: [],
    sizes: [],
    orientation: {},
    hours: [
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
    ],
    stepsSum: 0,
    stepsN: 0,
    img2img: 0,
    withCharRefs: 0,
  );

  /// 记录张数(不是范围合计 —— 逐笔有保留上限,见 [UsageSample.truncated])。
  final int total;
  final int free;
  final int pts;

  /// 按张数降序;同张数按点数、再按名字,保证每次排出来一样。
  final List<NamedCount> models;

  /// 分辨率,按张数降序(全量,展示时自己截)。
  final List<NamedCount> sizes;
  final Map<Orientation3, int> orientation;

  /// 0–23 时每小时张数(本地时区)。
  final List<int> hours;
  final int stepsSum;
  final int stepsN;
  final int img2img;
  final int withCharRefs;

  int get paid => total - free;

  double? get avgSteps => stepsN == 0 ? null : stepsSum / stepsN;

  /// 付费那几张平均每张扣多少点。
  double? get avgPtsPerPaid => paid <= 0 ? null : pts / paid;

  /// 出图最多的那个小时;一张都没有时 null。
  int? get peakHour {
    var best = -1, at = -1;
    for (var h = 0; h < 24; h++) {
      if (hours[h] > best) {
        best = hours[h];
        at = h;
      }
    }
    return best <= 0 ? null : at;
  }

  static UsageBreakdown of(Iterable<UsageRecord> records) {
    var total = 0, free = 0, pts = 0, stepsSum = 0, stepsN = 0;
    var i2i = 0, refs = 0;
    final models = <String, (int, int)>{};
    final sizes = <String, (int, int)>{};
    final orient = <Orientation3, int>{};
    final hours = List.filled(24, 0);
    for (final r in records) {
      total++;
      if (r.pts <= 0) {
        free++;
      } else {
        pts += r.pts;
      }
      if (r.steps > 0) {
        stepsSum += r.steps;
        stepsN++;
      }
      if (r.img2img) i2i++;
      if (r.charRefs > 0) refs++;
      final m = r.model.trim();
      if (m.isNotEmpty) {
        final (c, p) = models[m] ?? (0, 0);
        models[m] = (c + 1, p + (r.pts > 0 ? r.pts : 0));
      }
      if (r.width > 0 && r.height > 0) {
        final k = '${r.width}×${r.height}';
        final (c, p) = sizes[k] ?? (0, 0);
        sizes[k] = (c + 1, p + (r.pts > 0 ? r.pts : 0));
      }
      final o = orientationOf(r.width, r.height);
      if (o != null) orient[o] = (orient[o] ?? 0) + 1;
      if (r.time case final t?) hours[t.hour]++;
    }
    return UsageBreakdown(
      total: total,
      free: free,
      pts: pts,
      models: _ranked(models),
      sizes: _ranked(sizes),
      orientation: orient,
      hours: hours,
      stepsSum: stepsSum,
      stepsN: stepsN,
      img2img: i2i,
      withCharRefs: refs,
    );
  }

  static List<NamedCount> _ranked(Map<String, (int, int)> m) =>
      [for (final e in m.entries) NamedCount(e.key, e.value.$1, e.value.$2)]
        ..sort((a, b) {
          final c = b.count.compareTo(a.count);
          if (c != 0) return c;
          final p = b.pts.compareTo(a.pts);
          return p != 0 ? p : a.name.compareTo(b.name);
        });
}

/// 一份逐笔样本 + 它是否不全。
///
/// Bot 的逐笔端点一次最多给 [kBotCallsCap] 条;Key 本机只留最近
/// [KeyLedgerStore.maxGens] 条明细。不全时卡片上要注明「只统计了其中 N 张」,
/// 不能装作是整段的分布。
class UsageSample {
  const UsageSample(this.breakdown, {this.truncated = false});

  final UsageBreakdown breakdown;
  final bool truncated;
}

/// 服务端 `/api/user/stats/calls` 单次上限。
const kBotCallsCap = 1000;

/// 时间窗(左闭右开,本地时区)。
typedef StatsWindow = ({DateTime start, DateTime end});

DateTime _day(DateTime d) => DateTime(d.year, d.month, d.day);

/// 按日历加减天(不按 24 小时算,跨夏令时也落在零点)。
DateTime addDays(DateTime d, int n) => DateTime(d.year, d.month, d.day + n);

/// [a] 到 [b] 隔了几个自然日(都取日期部分)。
int daysBetween(DateTime a, DateTime b) => DateTime.utc(
  b.year,
  b.month,
  b.day,
).difference(DateTime.utc(a.year, a.month, a.day)).inDays;

/// 统计页的时间粒度。[custom] = 自选起止日期。
enum StatsSpan { day, week, month, year, custom }

/// 一段统计时间:[start] 起(含)到 [end] 止(不含),都是本地零点。
///
/// 日 / 周 / 月 / 年由「哪一天落在里面」定出整段(周从周一起),往前往后翻就是
/// 整段平移;自选段按它自己的天数平移。段本身总是完整的 —— 还没过完的本期,
/// 拉数据时由 [window] 截到今天。
@immutable
class StatsPeriod {
  const StatsPeriod._(this.span, this.start, this.end);

  /// [t] 所在的那一日 / 周 / 月 / 年。[StatsSpan.custom] 当作那一天。
  factory StatsPeriod.of(StatsSpan span, DateTime t) {
    final d = _day(t);
    switch (span) {
      case StatsSpan.week:
        final mon = addDays(d, -(d.weekday - 1));
        return StatsPeriod._(span, mon, addDays(mon, 7));
      case StatsSpan.month:
        return StatsPeriod._(
          span,
          DateTime(d.year, d.month),
          DateTime(d.year, d.month + 1),
        );
      case StatsSpan.year:
        return StatsPeriod._(span, DateTime(d.year), DateTime(d.year + 1));
      case StatsSpan.day:
      case StatsSpan.custom:
        return StatsPeriod._(span, d, addDays(d, 1));
    }
  }

  /// 自选段:[first] 到 [last] 两头都含;给反了自动对调。
  factory StatsPeriod.custom(DateTime first, DateTime last) {
    var a = _day(first), b = _day(last);
    if (b.isBefore(a)) (a, b) = (b, a);
    return StatsPeriod._(StatsSpan.custom, a, addDays(b, 1));
  }

  final StatsSpan span;
  final DateTime start;
  final DateTime end;

  /// 一共几天。
  int get days => daysBetween(start, end);

  /// 最后一天(含)。
  DateTime get lastDay => addDays(end, -1);

  /// 往后(正)/ 往前(负)翻 [n] 段。
  StatsPeriod shift(int n) => switch (span) {
    StatsSpan.day => StatsPeriod._(span, addDays(start, n), addDays(end, n)),
    StatsSpan.week => StatsPeriod._(
      span,
      addDays(start, 7 * n),
      addDays(end, 7 * n),
    ),
    StatsSpan.month => StatsPeriod._(
      span,
      DateTime(start.year, start.month + n),
      DateTime(start.year, start.month + n + 1),
    ),
    StatsSpan.year => StatsPeriod._(
      span,
      DateTime(start.year + n),
      DateTime(start.year + n + 1),
    ),
    StatsSpan.custom => StatsPeriod._(
      span,
      addDays(start, days * n),
      addDays(end, days * n),
    ),
  };

  bool contains(DateTime t) => !t.isBefore(start) && t.isBefore(end);

  /// 今天落在这段里。
  bool isCurrent(DateTime now) => contains(now);

  /// 整段都还没到。
  bool isFuture(DateTime now) => !start.isBefore(addDays(_day(now), 1));

  /// 拉数据的窗:截到明天零点,还没到的日子不拉。
  StatsWindow window(DateTime now) {
    final tomorrow = addDays(_day(now), 1);
    return (start: start, end: end.isAfter(tomorrow) ? tomorrow : end);
  }

  /// 本期还没过完、要跟上一期的**同期**比(自选段不算,它比的是整段)。
  bool comparesToDate(DateTime now) =>
      span != StatsSpan.custom && isCurrent(now);

  /// 拿来比的上一期。
  ///
  /// 本期还没过完时比**同期**:今天对昨天整天;本周到今天共 N 天,就对上周的
  /// 头 N 天;本月到今天共 N 天,就对上月 1 号起的 N 天(上月没那么多天就到
  /// 月底);今年对去年 1 月 1 日到去年的今天。拿整段上周去比还没过完的本周,
  /// 周一看永远是「大跌」,没意义。
  ///
  /// 已经过完的段(往前翻的、自选的)比紧挨着的上一整段。
  StatsWindow prevWindow(DateTime now) {
    final prev = shift(-1);
    if (!comparesToDate(now)) return (start: prev.start, end: prev.end);
    final today = _day(now);
    switch (span) {
      case StatsSpan.day:
        return (start: prev.start, end: prev.end);
      case StatsSpan.week:
        return (
          start: prev.start,
          end: addDays(prev.start, daysBetween(start, today) + 1),
        );
      case StatsSpan.month:
        final n = today.day < prev.days ? today.day : prev.days;
        return (start: prev.start, end: addDays(prev.start, n));
      case StatsSpan.year:
        // 2 月 29 日对去年的 2 月 28 日
        final last = DateTime(prev.start.year, today.month + 1, 0).day;
        final d = today.day < last ? today.day : last;
        return (
          start: prev.start,
          end: DateTime(prev.start.year, today.month, d + 1),
        );
      case StatsSpan.custom:
        return (start: prev.start, end: prev.end);
    }
  }

  @override
  bool operator ==(Object other) =>
      other is StatsPeriod &&
      other.span == span &&
      other.start == start &&
      other.end == end;

  @override
  int get hashCode => Object.hash(span, start, end);

  @override
  String toString() => 'StatsPeriod($span, $start – $end)';
}

/// 趋势柱一格多长。
enum BarUnit { hour, day, month }

/// 日看逐小时、年看逐月;自选段超过三个月也按月,不然柱子细得点不中。
BarUnit barUnitOf(StatsPeriod p) => switch (p.span) {
  StatsSpan.day => BarUnit.hour,
  StatsSpan.year => BarUnit.month,
  StatsSpan.custom when p.days > 92 => BarUnit.month,
  _ => BarUnit.day,
};

/// 趋势柱的一格:[at] 是这一格的起点(小时格是那天零点再加几小时)。
typedef StatsBucket = ({DateTime at, int images, int pts});

/// 按 [barUnitOf] 把逐日 / 逐小时的数归成趋势柱。
///
/// [byDay]:`yyyy-MM-dd` → (张, 点);[byHour]:24 格 (张, 点),只有小时格用。
/// 本周、今天、今年把还没到的格也给出来(值 0,页面画成淡柱,刻度才对得齐);
/// 本月只给到今天,和原来一样。按月的格在段两头会被截短(自选段),
/// [StatsBucket.at] 记的是截过的起点。
List<StatsBucket> bucketsOf(
  StatsPeriod p,
  DateTime now, {
  required Map<String, (int, int)> byDay,
  List<(int, int)>? byHour,
}) {
  switch (barUnitOf(p)) {
    case BarUnit.hour:
      return [
        for (var h = 0; h < 24; h++)
          (
            at: DateTime(p.start.year, p.start.month, p.start.day, h),
            images: byHour?.elementAtOrNull(h)?.$1 ?? 0,
            pts: byHour?.elementAtOrNull(h)?.$2 ?? 0,
          ),
      ];
    case BarUnit.day:
      final until = p.span == StatsSpan.month && p.isCurrent(now)
          ? p.window(now).end
          : p.end;
      return [
        for (var i = 0; i < daysBetween(p.start, until); i++)
          () {
            final d = addDays(p.start, i);
            final v = byDay[KeyLedgerStore.dayKey(d)];
            return (at: d, images: v?.$1 ?? 0, pts: v?.$2 ?? 0);
          }(),
      ];
    case BarUnit.month:
      final out = <StatsBucket>[];
      var m = DateTime(p.start.year, p.start.month);
      while (m.isBefore(p.end)) {
        final next = DateTime(m.year, m.month + 1);
        final from = m.isBefore(p.start) ? p.start : m;
        final to = next.isAfter(p.end) ? p.end : next;
        var images = 0, pts = 0;
        for (var d = from; d.isBefore(to); d = addDays(d, 1)) {
          final v = byDay[KeyLedgerStore.dayKey(d)];
          if (v == null) continue;
          images += v.$1;
          pts += v.$2;
        }
        out.add((at: from, images: images, pts: pts));
        m = next;
      }
      return out;
  }
}

/// 段里已经到了的每一天(到今天为止),给「活跃天数 / 最高单日 / 日均」用。
List<StatsBucket> elapsedDaysOf(
  StatsPeriod p,
  DateTime now,
  Map<String, (int, int)> byDay,
) {
  final w = p.window(now);
  return [
    for (var i = 0; i < daysBetween(w.start, w.end); i++)
      () {
        final d = addDays(w.start, i);
        final v = byDay[KeyLedgerStore.dayKey(d)];
        return (at: d, images: v?.$1 ?? 0, pts: v?.$2 ?? 0);
      }(),
  ];
}

// ── 一段时间的用量 ────────────────

/// 一段时间的用量:合计、逐日、逐小时、分布样本。Bot 由逐笔汇总,Key 由本机
/// 账本汇总;统计页各卡只认这一份。
class WindowUsage {
  const WindowUsage({
    required this.images,
    required this.pts,
    required this.free,
    required this.v5,
    required this.v5Pts,
    required this.byDay,
    required this.byHour,
    required this.sample,
    this.spend,
  });

  final int images;
  final int pts;
  final int free;
  final int v5;
  final int v5Pts;

  /// `yyyy-MM-dd` → (张, 点)。
  final Map<String, (int, int)> byDay;

  /// 0–23 时 (张, 点),整段叠在一起。
  final List<(int, int)> byHour;
  final UsageSample sample;

  /// 点数去向(仅 Key:生成 / Vibe 编码 / 超分)。
  final ({int gen, int vibe, int ups})? spend;

  /// Bot 逐笔。V5 按模型 id 认(`nai-diffusion-5-*`),与 [modelLabel] 同一判法。
  factory WindowUsage.fromCalls(
    List<CallRecord> calls, {
    bool truncated = false,
  }) {
    var pts = 0, free = 0, v5 = 0, v5Pts = 0;
    final byDay = <String, (int, int)>{};
    final byHour = List<(int, int)>.filled(24, (0, 0));
    for (final c in calls) {
      final p = c.anlas > 0 ? c.anlas : 0;
      pts += p;
      if (p == 0) free++;
      if (c.model.toLowerCase().startsWith('nai-diffusion-5')) {
        v5++;
        v5Pts += p;
      }
      final t = c.time?.toLocal();
      if (t == null) continue;
      final k = KeyLedgerStore.dayKey(t);
      final (di, dp) = byDay[k] ?? (0, 0);
      byDay[k] = (di + 1, dp + p);
      final (hi, hp) = byHour[t.hour];
      byHour[t.hour] = (hi + 1, hp + p);
    }
    return WindowUsage(
      images: calls.length,
      pts: pts,
      free: free,
      v5: v5,
      v5Pts: v5Pts,
      byDay: byDay,
      byHour: byHour,
      sample: UsageSample(
        UsageBreakdown.of(calls.map(UsageRecord.fromCall)),
        truncated: truncated,
      ),
    );
  }

  /// Key 本机账本。合计与逐日按天聚合算(覆盖全部留存的日子);逐小时只有
  /// 今天有现成的桶,别的日子拿逐笔明细凑(明细只留最近
  /// [KeyLedgerStore.maxGens] 条,不全时 [sample] 标 truncated)。点数含
  /// Vibe 编码 / 超分这些单笔操作,与趋势图、账单同一口径。
  factory WindowUsage.fromLedger(
    KeyLedgerStore l,
    StatsWindow w,
    DateTime now,
  ) {
    final fromKey = KeyLedgerStore.dayKey(w.start);
    final toKey = KeyLedgerStore.dayKey(w.end);
    final fromMs = w.start.millisecondsSinceEpoch;
    final toMs = w.end.millisecondsSinceEpoch;
    var images = 0, free = 0, genPts = 0, v5 = 0, v5Pts = 0;
    var vibe = 0, ups = 0;
    final byDay = <String, (int, int)>{};
    for (final e in l.days.entries) {
      if (e.key.compareTo(fromKey) < 0 || e.key.compareTo(toKey) >= 0) {
        continue;
      }
      final a = e.value;
      images += a.images;
      free += a.free;
      genPts += a.pts;
      v5 += a.v5;
      v5Pts += a.v5Pts;
      byDay[e.key] = (a.images, a.pts);
    }
    final opsByHour = List.filled(24, 0);
    for (final o in l.ops) {
      if (o.ts < fromMs) break; // 新在前,过界即止
      if (o.ts >= toMs) continue;
      if (o.type == 'upscale') {
        ups += o.pts;
      } else {
        vibe += o.pts;
      }
      final t = DateTime.fromMillisecondsSinceEpoch(o.ts);
      final k = KeyLedgerStore.dayKey(t);
      final (di, dp) = byDay[k] ?? (0, 0);
      byDay[k] = (di, dp + o.pts);
      opsByHour[t.hour] += o.pts;
    }

    final gens = l.gensInWindow(w.start, w.end);
    final List<(int, int)> byHour;
    final today = KeyLedgerStore.dayKey(now);
    if (daysBetween(w.start, w.end) == 1 && fromKey == today) {
      // 今天:按天的小时桶是全的,比逐笔明细准
      final live = l.hourDay == today;
      byHour = [
        for (var h = 0; h < 24; h++)
          (
            live ? l.hourImages[h] : 0,
            (live ? l.hourPts[h] : 0) + opsByHour[h],
          ),
      ];
    } else {
      final hi = List.filled(24, 0), hp = List.filled(24, 0);
      for (final g in gens) {
        final h = DateTime.fromMillisecondsSinceEpoch(g.ts).hour;
        hi[h]++;
        if (g.pts > 0) hp[h] += g.pts;
      }
      byHour = [for (var h = 0; h < 24; h++) (hi[h], hp[h] + opsByHour[h])];
    }

    return WindowUsage(
      images: images,
      pts: genPts + vibe + ups,
      free: free,
      v5: v5,
      v5Pts: v5Pts,
      byDay: byDay,
      byHour: byHour,
      sample: UsageSample(
        UsageBreakdown.of(gens.map(UsageRecord.fromKeyGen)),
        truncated: gens.length < images,
      ),
      spend: (gen: genPts, vibe: vibe, ups: ups),
    );
  }
}

/// 按时间窗拉一批逐笔。
typedef CallsFetch = Future<List<CallRecord>> Function(
  DateTime from,
  DateTime to,
);

/// 把一段时间的逐笔拉全。
///
/// 服务端一次最多回 [cap] 条:拿满了就把这段对半拆开重拉,直到每片都没拿满;
/// 拆到只剩一天还满,就照收并标 truncated(一天一千张,不大可能)。超过两个月
/// 的段先按自然月切好再拉,免得先白拉一千条;各片最多 [parallel] 个同时拉。
Future<({List<CallRecord> calls, bool truncated})> fetchAllCalls(
  CallsFetch fetch,
  StatsWindow w, {
  int cap = kBotCallsCap,
  int parallel = 3,
}) async {
  final pieces = <StatsWindow>[];
  if (daysBetween(w.start, w.end) > 62) {
    var m = w.start;
    while (m.isBefore(w.end)) {
      final next = DateTime(m.year, m.month + 1);
      final to = next.isAfter(w.end) ? w.end : next;
      pieces.add((start: m, end: to));
      m = to;
    }
  } else {
    pieces.add(w);
  }

  var truncated = false;
  Future<List<CallRecord>> one(StatsWindow p) async {
    final got = await fetch(p.start, p.end);
    if (got.length < cap) return got;
    final n = daysBetween(p.start, p.end);
    if (n <= 1) {
      truncated = true;
      return got;
    }
    final mid = addDays(p.start, n ~/ 2);
    final a = await one((start: p.start, end: mid));
    final b = await one((start: mid, end: p.end));
    return [...a, ...b];
  }

  final results = List<List<CallRecord>>.filled(pieces.length, const []);
  var next = 0;
  Future<void> worker() async {
    while (next < pieces.length) {
      final i = next++;
      results[i] = await one(pieces[i]);
    }
  }

  await Future.wait([
    for (var k = 0; k < parallel && k < pieces.length; k++) worker(),
  ]);
  return (calls: [for (final r in results) ...r], truncated: truncated);
}

/// 本期 vs 上期同期。[prev] 为 null = 拿不到可比的数(不画变化)。
class PeriodCompare {
  const PeriodCompare({required this.prev});

  final int? prev;

  /// 变化比例(0.12 = +12%)。上期为 0 时无从算比例,返回 null。
  double? ratio(int current) {
    final p = prev;
    if (p == null || p <= 0) return null;
    return (current - p) / p;
  }
}

/// 连续活跃天数:[current] 是截至今天(今天还没出图就从昨天往回数)的连续天数,
/// [longest] 是 [days] 里最长的一段。[days] 是 `yyyy-MM-dd` → 张数。
({int current, int longest}) streaksOf(Map<String, int> days, DateTime now) {
  final active = {
    for (final e in days.entries)
      if (e.value > 0) e.key,
  };
  if (active.isEmpty) return (current: 0, longest: 0);

  var d = _day(now);
  if (!active.contains(KeyLedgerStore.dayKey(d))) {
    d = DateTime(d.year, d.month, d.day - 1);
  }
  var current = 0;
  while (active.contains(KeyLedgerStore.dayKey(d))) {
    current++;
    d = DateTime(d.year, d.month, d.day - 1);
  }

  final sorted = active.toList()..sort();
  var longest = 0, run = 0;
  DateTime? last;
  for (final k in sorted) {
    final t = DateTime.parse(k);
    run = last != null && DateTime(last.year, last.month, last.day + 1) == t
        ? run + 1
        : 1;
    if (run > longest) longest = run;
    last = t;
  }
  return (current: current, longest: longest);
}
