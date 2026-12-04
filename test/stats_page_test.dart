import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/auth/auth_mode.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/features/stats/gallery_stats_page.dart';
import 'package:plana_app/features/stats/key_ledger.dart';
import 'package:plana_app/features/stats/stats_breakdown.dart';
import 'package:plana_app/features/stats/stats_charts.dart';
import 'package:plana_app/features/stats/stats_page.dart';

class _KeyMode extends AuthModeNotifier {
  @override
  Future<AuthMode?> build() async => AuthMode.token;
}

/// 统计主页 / 图库分析的冒烟测试:手机与平板宽度、切范围、切口径、点柱子,
/// 全程不该有布局异常(溢出、无界约束)。数字口径另见 stats_breakdown_test。
void main() {
  AppStores seeded() {
    final s = AppStores.ephemeral();
    final now = DateTime.now();
    for (var d = 40; d >= 0; d--) {
      for (var i = 0; i < d % 5; i++) {
        final at = DateTime(now.year, now.month, now.day - d, 9 + i);
        s.ledger.recordGen(
          pts: i.isEven ? 0 : 20,
          at: at.isAfter(now) ? now : at,
          width: i.isEven ? 832 : 1216,
          height: i.isEven ? 1216 : 832,
          steps: 28,
          model: i == 3 ? 'NAI 5.0 Full' : 'NAI 4.5 Full',
          v5: i == 3,
        );
      }
    }
    s.ledger.recordOp('vibe', 2, at: now);
    return s;
  }

  Future<void> pumpPage(WidgetTester tester, Widget page, Size size) async {
    tester.view.physicalSize = size * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appStoresProvider.overrideWithValue(seeded()),
          authModeProvider.overrideWith(_KeyMode.new),
        ],
        child: MaterialApp(theme: AppTheme.light(), home: page),
      ),
    );
    await tester.pump(const Duration(seconds: 2));
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  for (final (name, size) in [
    ('phone', const Size(390, 2600)),
    ('tablet', const Size(1180, 1800)),
  ]) {
    testWidgets('统计主页($name):Key 数据切范围、切口径、点柱子', (tester) async {
      await pumpPage(tester, const StatsPage(), size);
      // 首次进来按当前接入方式;测试里 auth 是异步的,手动切到 Key
      await tester.tap(find.text('Bot'));
      await settle(tester);
      await tester.tap(find.text('直连 Key').last);
      await settle(tester);

      for (final r in ['日', '月', '年', '周']) {
        await tester.tap(find.text(r).first);
        await settle(tester);
        expect(tester.takeException(), isNull);
      }
      expect(find.byType(BarTrend), findsWidgets);
      expect(find.byType(ActivityCalendar), findsOneWidget);

      // 往前翻两周:冒出「回到本周」,往后的箭头还能点;点回来又收起
      await tester.tap(find.byIcon(Icons.chevron_left));
      await settle(tester);
      await tester.tap(find.byIcon(Icons.chevron_left));
      await settle(tester);
      expect(find.text('回到本周'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('回到本周'));
      await settle(tester);
      expect(find.text('回到本周'), findsNothing);

      // 上个月整月
      await tester.tap(find.text('月').first);
      await settle(tester);
      await tester.tap(find.byIcon(Icons.chevron_left));
      await settle(tester);
      expect(find.text('上月'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 年档点一根月柱 →「看这个月」翻到那个月
      await tester.tap(find.text('年').first);
      await settle(tester);
      expect(find.text('回到今年'), findsNothing);
      final yearChart = find.byType(BarTrend).first;
      final box = tester.getRect(yearChart);
      final month = DateTime.now().month;
      await tester.tapAt(
        Offset(box.left + box.width * (month - .5) / 12, box.center.dy),
      );
      await settle(tester);
      expect(find.text('看这个月'), findsOneWidget);
      await tester.tap(find.text('看这个月'));
      await settle(tester);
      expect(find.text('本月'), findsWidgets);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('周').first);
      await settle(tester);

      // 趋势图切到点数,再点一根柱子展开当日明细入口
      await tester.tap(find.text('点数').first);
      await settle(tester);
      final chart = find.byType(BarTrend).first;
      await tester.tapAt(tester.getCenter(chart));
      await settle(tester);
      expect(find.text('生成详情'), findsOneWidget);
      // 再点同一根取消
      await tester.tapAt(tester.getCenter(chart));
      await settle(tester);
      expect(find.text('生成详情'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('图库分析($name)', (tester) async {
      tester.view.physicalSize = size * 2;
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      final now = DateTime.now();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appStoresProvider.overrideWithValue(AppStores.ephemeral()),
            galleryAnalyticsProvider.overrideWith(
              (ref) async => GalleryAnalytics(
                totalImages: 30,
                totalBytes: 30 << 20,
                withMetadata: 28,
                generated: 25,
                imported: 5,
                saved: 3,
                favorites: 2,
                models: const [NamedCount('NAI 4.5 Full', 25, 0)],
                samplers: const [NamedCount('Euler Ancestral', 25, 0)],
                sizes: const [NamedCount('832×1216', 30, 0)],
                orientation: const {Orientation3.portrait: 30},
                hours: [for (var h = 0; h < 24; h++) h % 3],
                days: {
                  for (var i = 0; i < 20; i += 2)
                    KeyLedgerStore.dayKey(
                      DateTime(now.year, now.month, now.day - i),
                    ): i + 1,
                },
                tags: const [NamedCount('1girl', 20, 0)],
                stepsSum: 28 * 25,
                stepsN: 25,
                cfgSum: 125,
                cfgN: 25,
                withChars: 4,
                withVibes: 1,
                upscaled: 2,
                inpainted: 1,
                censored: 0,
              ),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: const GalleryStatsPage(),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(RingChart), findsOneWidget);
      expect(find.text('1girl'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
