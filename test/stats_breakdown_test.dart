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

  group('时间窗', () {
    test('本期:今天 / 本周一起 / 本月 1 号起,都到明天 0 点', () {
      expect(rangeWindow('today', now), (
        start: DateTime(2026, 1, 15),
        end: DateTime(2026, 1, 16),
      ));
      expect(rangeWindow('week', now), (
        start: DateTime(2026, 1, 12),
        end: DateTime(2026, 1, 16),
      ));
      expect(rangeWindow('month', now), (
        start: DateTime(2026, 1, 1),
        end: DateTime(2026, 1, 16),
      ));
    });

    test('上期同期:昨天整天 / 上周头 N 天 / 上月头 N 天', () {
      expect(prevWindow('today', now), (
        start: DateTime(2026, 1, 14),
        end: DateTime(2026, 1, 15),
      ));
      // 周四 → 上周一到上周四(4 天)
      expect(prevWindow('week', now), (
        start: DateTime(2026, 1, 5),
        end: DateTime(2026, 1, 9),
      ));
      // 1 月 15 日 → 跨年到去年 12 月 1–15 日
      expect(prevWindow('month', now), (
        start: DateTime(2025, 12, 1),
        end: DateTime(2025, 12, 16),
      ));
    });

    test('上月天数不够时截到月底', () {
      final w = prevWindow('month', DateTime(2026, 3, 31, 9));
      expect(w.start, DateTime(2026, 2, 1));
      expect(w.end, DateTime(2026, 3, 1));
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
      final w = prevWindow('week', now); // 1-5 … 1-8
      expect(s.sumWindow(w.start, w.end), (images: 2, pts: 11));
    });

    test('窗口内逐笔', () {
      final w = rangeWindow('week', now); // 1-12 … 1-15
      final gens = s.gensInWindow(w.start, w.end);
      expect(gens.map((g) => g.pts), [12]);
      expect(
        s.gensInWindow(DateTime(2026, 1, 8), DateTime(2026, 1, 10)).length,
        2,
      );
    });
  });
}
