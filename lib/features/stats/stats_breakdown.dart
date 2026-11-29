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

/// 当前范围:今天 / 本周一起 / 本月 1 号起,到明天 0 点为止。
StatsWindow rangeWindow(String range, DateTime now) {
  final today = _day(now);
  final end = DateTime(today.year, today.month, today.day + 1);
  return switch (range) {
    'today' => (start: today, end: end),
    'week' => (
      start: DateTime(today.year, today.month, today.day - (now.weekday - 1)),
      end: end,
    ),
    _ => (start: DateTime(today.year, today.month, 1), end: end),
  };
}

/// 上一期的**同期**:今天对昨天整天;本周到今天共 N 天,就对上周的头 N 天;
/// 本月到今天共 N 天,就对上月 1 号起的 N 天(上月没那么多天就到月底)。
/// 拿整段上周去比还没过完的本周,周一看永远是「大跌」,没意义。
StatsWindow prevWindow(String range, DateTime now) {
  final today = _day(now);
  switch (range) {
    case 'today':
      return (
        start: DateTime(today.year, today.month, today.day - 1),
        end: today,
      );
    case 'week':
      final mon = DateTime(
        today.year,
        today.month,
        today.day - (now.weekday - 1),
      );
      final start = DateTime(mon.year, mon.month, mon.day - 7);
      return (
        start: start,
        end: DateTime(start.year, start.month, start.day + now.weekday),
      );
    default:
      final start = DateTime(today.year, today.month - 1, 1);
      final lastDay = DateTime(today.year, today.month, 0).day;
      final n = now.day < lastDay ? now.day : lastDay;
      return (
        start: start,
        end: DateTime(start.year, start.month, start.day + n),
      );
  }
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
