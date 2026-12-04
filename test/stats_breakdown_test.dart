import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/net/backend_client.dart' show CallRecord;
import 'package:plana_app/features/stats/gallery_stats_page.dart'
    show promptTags;
import 'package:plana_app/features/stats/key_ledger.dart';
import 'package:plana_app/features/stats/stats_breakdown.dart';

/// 统计页明细分析的口径:时间窗 / 上期同期、逐笔聚合、连续天数、提示词拆词,
/// 以及账本的任意窗口合计。固定「现在」= 2026-01-15(周四)12:00。
void main() {
  final now = DateTime(2026, 1, 15, 12);

  StatsPeriod cur(StatsSpan span) => StatsPeriod.of(span, now);

  group('时间段', () {
    test('本期整段:今天 / 本周一到周日 / 本月 / 今年', () {
      expect(
        (cur(StatsSpan.day).start, cur(StatsSpan.day).end),
        (DateTime(2026, 1, 15), DateTime(2026, 1, 16)),
      );
      expect(
        (cur(StatsSpan.week).start, cur(StatsSpan.week).end),
        (DateTime(2026, 1, 12), DateTime(2026, 1, 19)),
      );
      expect(
        (cur(StatsSpan.month).start, cur(StatsSpan.month).end),
        (DateTime(2026, 1, 1), DateTime(2026, 2, 1)),
      );
      expect(
        (cur(StatsSpan.year).start, cur(StatsSpan.year).end),
        (DateTime(2026), DateTime(2027)),
      );
    });

    test('拉数据的窗截到明天 0 点;过去的段整段拉', () {
      expect(cur(StatsSpan.day).window(now), (
        start: DateTime(2026, 1, 15),
        end: DateTime(2026, 1, 16),
      ));
      expect(cur(StatsSpan.week).window(now), (
        start: DateTime(2026, 1, 12),
        end: DateTime(2026, 1, 16),
      ));
      expect(cur(StatsSpan.month).window(now), (
        start: DateTime(2026, 1, 1),
        end: DateTime(2026, 1, 16),
      ));
      expect(cur(StatsSpan.year).window(now), (
        start: DateTime(2026, 1, 1),
        end: DateTime(2026, 1, 16),
      ));
      expect(cur(StatsSpan.month).shift(-1).window(now), (
        start: DateTime(2025, 12, 1),
        end: DateTime(2026, 1, 1),
      ));
    });

    test('往前往后翻:跨年、月底、周', () {
      final m = cur(StatsSpan.month);
      expect(m.shift(-1).start, DateTime(2025, 12, 1));
      expect(m.shift(-13).start, DateTime(2024, 12, 1));
      expect(m.shift(-1).shift(1), m);
      expect(m.shift(-11).end, DateTime(2025, 3, 1));
      expect(cur(StatsSpan.week).shift(-2).start, DateTime(2025, 12, 29));
      expect(cur(StatsSpan.year).shift(-1).start, DateTime(2025));
      expect(cur(StatsSpan.day).shift(-15).start, DateTime(2025, 12, 31));
      // 自选段按自己的天数平移
      final c = StatsPeriod.custom(DateTime(2026, 1, 3), DateTime(2026, 1, 12));
      expect(c.days, 10);
      expect(c.shift(-1).start, DateTime(2025, 12, 24));
      expect(c.shift(-1).lastDay, DateTime(2026, 1, 2));
      // 给反了自动对调
      expect(
        StatsPeriod.custom(DateTime(2026, 1, 12), DateTime(2026, 1, 3)),
        c,
      );
    });

    test('本期 / 未来', () {
      expect(cur(StatsSpan.week).isCurrent(now), isTrue);
      expect(cur(StatsSpan.week).shift(-1).isCurrent(now), isFalse);
      expect(cur(StatsSpan.week).shift(1).isFuture(now), isTrue);
      expect(cur(StatsSpan.week).isFuture(now), isFalse);
      // 往后翻一个月就是二月,还没到
      expect(cur(StatsSpan.month).shift(1).isFuture(now), isTrue);
    });

    test('本期比上期同期:昨天整天 / 上周头 N 天 / 上月头 N 天 / 去年到今天', () {
      expect(cur(StatsSpan.day).prevWindow(now), (
        start: DateTime(2026, 1, 14),
        end: DateTime(2026, 1, 15),
      ));
      // 周四 → 上周一到上周四(4 天)
      expect(cur(StatsSpan.week).prevWindow(now), (
        start: DateTime(2026, 1, 5),
        end: DateTime(2026, 1, 9),
      ));
      // 1 月 15 日 → 跨年到去年 12 月 1–15 日
      expect(cur(StatsSpan.month).prevWindow(now), (
        start: DateTime(2025, 12, 1),
        end: DateTime(2025, 12, 16),
      ));
      expect(cur(StatsSpan.year).prevWindow(now), (
        start: DateTime(2025, 1, 1),
        end: DateTime(2025, 1, 16),
      ));
    });

    test('上月天数不够时截到月底;闰日对去年 2 月 28 日', () {
      final t = DateTime(2026, 3, 31, 9);
      final w = StatsPeriod.of(StatsSpan.month, t).prevWindow(t);
      expect(w.start, DateTime(2026, 2, 1));
      expect(w.end, DateTime(2026, 3, 1));
      final leap = DateTime(2028, 2, 29, 9);
      expect(StatsPeriod.of(StatsSpan.year, leap).prevWindow(leap), (
        start: DateTime(2027, 1, 1),
        end: DateTime(2027, 3, 1),
      ));
    });

    test('过完的段比紧挨着的上一整段', () {
      expect(cur(StatsSpan.month).shift(-1).prevWindow(now), (
        start: DateTime(2025, 11, 1),
        end: DateTime(2025, 12, 1),
      ));
      expect(cur(StatsSpan.week).shift(-1).prevWindow(now), (
        start: DateTime(2025, 12, 29),
        end: DateTime(2026, 1, 5),
      ));
      // 自选段含今天也比整段
      final c = StatsPeriod.custom(DateTime(2026, 1, 6), DateTime(2026, 1, 15));
      expect(c.comparesToDate(now), isFalse);
      expect(c.prevWindow(now), (
        start: DateTime(2025, 12, 27),
        end: DateTime(2026, 1, 6),
      ));
    });
  });

  group('趋势柱', () {
    final byDay = {
      '2025-12-31': (2, 10),
      '2026-01-01': (3, 0),
      '2026-01-15': (1, 5),
      '2026-02-01': (9, 9), // 窗外
    };

    test('日档 24 小时', () {
      final b = bucketsOf(
        cur(StatsSpan.day),
        now,
        byDay: byDay,
        byHour: [
          for (var h = 0; h < 24; h++) (h == 9 ? 4 : 0, h == 9 ? 20 : 0),
        ],
      );
      expect(b.length, 24);
      expect(b[9], (at: DateTime(2026, 1, 15, 9), images: 4, pts: 20));
    });

    test('本周整周七根,本月只到今天,过去的月整月', () {
      expect(bucketsOf(cur(StatsSpan.week), now, byDay: byDay).length, 7);
      final m = bucketsOf(cur(StatsSpan.month), now, byDay: byDay);
      expect(m.length, 15);
      expect(m.first.images, 3);
      expect(m.last.images, 1);
      final dec = bucketsOf(cur(StatsSpan.month).shift(-1), now, byDay: byDay);
      expect(dec.length, 31);
      expect(dec.last, (at: DateTime(2025, 12, 31), images: 2, pts: 10));
    });

    test('年档按月;长的自选段按月且两头截短', () {
      final y = bucketsOf(cur(StatsSpan.year), now, byDay: byDay);
      expect(y.length, 12);
      expect(y.first, (at: DateTime(2026, 1, 1), images: 4, pts: 5));
      expect(y[1].images, 9);
      final c = StatsPeriod.custom(
        DateTime(2025, 10, 20),
        DateTime(2026, 1, 31),
      );
      expect(barUnitOf(c), BarUnit.month);
      final cb = bucketsOf(c, now, byDay: byDay);
      expect(cb.map((e) => e.at), [
        DateTime(2025, 10, 20),
        DateTime(2025, 11, 1),
        DateTime(2025, 12, 1),
        DateTime(2026, 1, 1),
      ]);
      expect(cb[2].images, 2);
      expect(cb[3].images, 4);
      expect(
        barUnitOf(StatsPeriod.custom(DateTime(2026), DateTime(2026, 3, 1))),
        BarUnit.day,
      );
    });

    test('已经到了的日子:本周到今天四天', () {
      final d = elapsedDaysOf(cur(StatsSpan.week), now, byDay);
      expect(d.length, 4);
      expect(d.last.images, 1);
      expect(elapsedDaysOf(cur(StatsSpan.year), now, byDay).length, 15);
    });
  });

  group('逐笔拉全', () {
    CallRecord at(DateTime t, {int anlas = 0, String model = ''}) => CallRecord(
      time: t,
      anlas: anlas,
      model: model,
      width: 832,
      height: 1216,
    );

    test('拿满就对半拆,拆到每片都没满;一天还满就标不全', () async {
      // 1 月 1–8 日每天 3 条;上限 10:8 天 24 条 → 拆 4+4 天(12 条仍满)
      // → 2+2+2+2 天(6 条)
      final all = [
        for (var d = 1; d <= 8; d++)
          for (var i = 0; i < 3; i++) at(DateTime(2026, 1, d, 9 + i)),
      ];
      final asked = <(DateTime, DateTime)>[];
      Future<List<CallRecord>> fetch(DateTime a, DateTime b) async {
        asked.add((a, b));
        final got = [
          for (final c in all)
            if (!c.time!.isBefore(a) && c.time!.isBefore(b)) c,
        ];
        return got.take(10).toList();
      }

      final r = await fetchAllCalls(fetch, (
        start: DateTime(2026, 1, 1),
        end: DateTime(2026, 1, 9),
      ), cap: 10);
      expect(r.calls.length, 24);
      expect(r.truncated, isFalse);
      expect(asked.length, 7);

      final one = await fetchAllCalls(fetch, (
        start: DateTime(2026, 1, 1),
        end: DateTime(2026, 1, 2),
      ), cap: 3);
      expect(one.truncated, isTrue);
    });

    test('超过两个月先按自然月切', () async {
      final asked = <(DateTime, DateTime)>[];
      await fetchAllCalls((a, b) async {
        asked.add((a, b));
        return const [];
      }, (start: DateTime(2025, 1, 1), end: DateTime(2025, 4, 10)));
      asked.sort((x, y) => x.$1.compareTo(y.$1));
      expect(asked, [
        (DateTime(2025, 1, 1), DateTime(2025, 2, 1)),
        (DateTime(2025, 2, 1), DateTime(2025, 3, 1)),
        (DateTime(2025, 3, 1), DateTime(2025, 4, 1)),
        (DateTime(2025, 4, 1), DateTime(2025, 4, 10)),
      ]);
    });

    test('逐笔汇总:合计、免费、V5、逐日、逐小时', () {
      final u = WindowUsage.fromCalls([
        at(
          DateTime(2026, 1, 14, 9),
          anlas: 20,
          model: 'nai-diffusion-4-5-full',
        ),
        at(DateTime(2026, 1, 14, 9), model: 'nai-diffusion-5-full'),
        at(DateTime(2026, 1, 15, 22), anlas: 30, model: 'nai-diffusion-5-full'),
      ]);
      expect((u.images, u.pts, u.free, u.v5, u.v5Pts), (3, 50, 1, 2, 30));
      expect(u.byDay, {'2026-01-14': (2, 20), '2026-01-15': (1, 30)});
      expect(u.byHour[9], (2, 20));
      expect(u.byHour[22], (1, 30));
      expect(u.sample.breakdown.total, 3);
      expect(u.sample.truncated, isFalse);
    });
  });

  group('逐笔聚合', () {
    test('张数 / 免费 / 点数 / 模型排名 / 画幅 / 时段 / 步数', () {
      final b = UsageBreakdown.of([
        UsageRecord(
          time: DateTime(2026, 1, 15, 9),
          width: 832,
          height: 1216,
          steps: 28,
          model: 'NAI 4.5 Full',
          pts: 0,
        ),
        UsageRecord(
          time: DateTime(2026, 1, 15, 9, 30),
          width: 832,
          height: 1216,
          steps: 28,
          model: 'NAI 4.5 Full',
          pts: 20,
        ),
        UsageRecord(
          time: DateTime(2026, 1, 15, 22),
          width: 1216,
          height: 832,
          steps: 0, // 没记步数的不进平均
          model: 'NAI 5 Full',
          pts: 30,
          img2img: true,
        ),
        UsageRecord(
          time: DateTime(2026, 1, 15, 22),
          width: 1024,
          height: 1024,
          steps: 22,
          pts: 10,
        ),
      ]);
      expect(b.total, 4);
      expect(b.free, 1);
      expect(b.paid, 3);
      expect(b.pts, 60);
      expect(b.avgPtsPerPaid, 20);
      expect(b.avgSteps, 26);
      expect(b.img2img, 1);
      expect(
        [for (final m in b.models) (m.name, m.count, m.pts)],
        [('NAI 4.5 Full', 2, 20), ('NAI 5 Full', 1, 30)],
      );
      expect(b.orientation, {
        Orientation3.portrait: 2,
        Orientation3.landscape: 1,
        Orientation3.square: 1,
      });
      expect(b.sizes.first.name, '832×1216');
      expect(b.hours[9], 2);
      expect(b.hours[22], 2);
      // 平手取先出现的那个小时
      expect(b.peakHour, 9);
    });

    test('空样本', () {
      final b = UsageBreakdown.of(const []);
      expect(b.total, 0);
      expect(b.avgSteps, isNull);
      expect(b.avgPtsPerPaid, isNull);
      expect(b.peakHour, isNull);
    });

    test('Bot 逐笔的模型 id 转成展示名', () {
      final r = UsageRecord.fromCall(
        CallRecord(
          time: DateTime(2026, 1, 15, 9),
          model: 'nai-diffusion-4-5-full',
          anlas: 20,
          charRefs: 2,
        ),
      );
      expect(r.model, 'NAI 4.5 Full');
      expect(r.pts, 20);
      expect(r.charRefs, 2);
    });

    test('画幅阈值 5%', () {
      expect(orientationOf(1024, 1000), Orientation3.square);
      expect(orientationOf(832, 1216), Orientation3.portrait);
      expect(orientationOf(1216, 832), Orientation3.landscape);
      expect(orientationOf(0, 100), isNull);
    });
  });

  group('连续天数', () {
    test('今天没出图从昨天往回数;最长一段单独算', () {
      final days = {
        '2026-01-01': 3,
        '2026-01-02': 1,
        '2026-01-03': 2,
        '2026-01-04': 0, // 0 张不算活跃
        '2026-01-13': 1,
        '2026-01-14': 5,
      };
      expect(streaksOf(days, now), (current: 2, longest: 3));
    });

    test('今天出过图就从今天数', () {
      final days = {'2026-01-14': 1, '2026-01-15': 1};
      expect(streaksOf(days, now), (current: 2, longest: 2));
    });

    test('跨月连续', () {
      final days = {'2025-12-31': 1, '2026-01-01': 1};
      expect(streaksOf(days, now).longest, 2);
    });

    test('断档', () {
      expect(streaksOf({'2026-01-10': 1}, now), (current: 0, longest: 1));
      expect(streaksOf(const {}, now), (current: 0, longest: 0));
    });
  });

  test('提示词拆词:去权重、去括号、小写、一张图内去重', () {
    expect(
      promptTags(
        '1girl, {{solo}}, [blush], 1.2::smile::, (Looking At Viewer:1.3),\n'
        'smile | 1girl, 2.5, , ${'x' * 41}',
      ),
      {'1girl', 'solo', 'blush', 'smile', 'looking at viewer'},
    );
  });

  group('账本任意窗口', () {
    late Directory root;
    late KeyLedgerStore s;

    setUp(() {
      root = Directory.systemTemp.createTempSync('plana_ledger_win');
      s = KeyLedgerStore(root);
      // 时间正序录入(单笔操作依赖「新在前」的插入序)
      s.recordGen(
        pts: 9,
        at: DateTime(2026, 1, 5, 10),
        width: 832,
        height: 1216,
      );
      s.recordOp('vibe', 2, at: DateTime(2026, 1, 6, 10));
      s.recordGen(
        pts: 0,
        at: DateTime(2026, 1, 8, 23),
        width: 832,
        height: 1216,
      );
      s.recordGen(
        pts: 20,
        at: DateTime(2026, 1, 9, 0),
        width: 832,
        height: 1216,
      );
      s.recordOp('upscale', 7, at: DateTime(2026, 1, 13, 9));
      s.recordGen(
        pts: 12,
        at: DateTime(2026, 1, 15, 11),
        width: 832,
        height: 1216,
      );
    });

    tearDown(() async {
      await s.flush();
      await s.idle;
      try {
        root.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('上周同期:张数按天、点数含单笔操作,右端不含', () {
      final w = cur(StatsSpan.week).prevWindow(now); // 1-5 … 1-8
      expect(s.sumWindow(w.start, w.end), (images: 2, pts: 11));
    });

    test('窗口内逐笔', () {
      final w = cur(StatsSpan.week).window(now); // 1-12 … 1-15
      final gens = s.gensInWindow(w.start, w.end);
      expect(gens.map((g) => g.pts), [12]);
      expect(
        s.gensInWindow(DateTime(2026, 1, 8), DateTime(2026, 1, 10)).length,
        2,
      );
    });

    test('本机账本按段汇总:合计、点数去向、逐日含单笔操作', () {
      final u = WindowUsage.fromLedger(
        s,
        cur(StatsSpan.month).window(now),
        now,
      );
      expect((u.images, u.free, u.pts), (4, 1, 9 + 2 + 20 + 7 + 12));
      expect(u.spend, (gen: 41, vibe: 2, ups: 7));
      expect(u.byDay['2026-01-06'], (0, 2));
      expect(u.byDay['2026-01-13'], (0, 7));
      expect(u.byDay['2026-01-09'], (1, 20));
      expect(u.sample.truncated, isFalse);

      // 过去的某天:逐小时从逐笔明细凑
      final day = StatsPeriod.of(StatsSpan.day, DateTime(2026, 1, 8));
      final d = WindowUsage.fromLedger(s, day.window(now), now);
      expect(d.images, 1);
      expect(d.byHour[23], (1, 0));
      // 今天:用当天的小时桶
      final t = WindowUsage.fromLedger(s, cur(StatsSpan.day).window(now), now);
      expect(t.byHour[11], (1, 12));
    });
  });
}
