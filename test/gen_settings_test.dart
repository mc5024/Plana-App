import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/store/gen_settings.dart';
import 'package:plana_app/core/store/ui_prefs.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/features/profile/gen_settings_page.dart';
import 'package:plana_app/l10n/app_localizations.dart';

void main() {
  test('生成设置 json 回环', () {
    const s = GenSettings(
      retryOn429: false,
      retryDelaySecs: 0,
      retryCount: 2,
      streamGen: false,
    );
    expect(GenSettings.fromJson(s.toJson()), s);
  });

  test('流式生成默认开;老存档没这个字段也按开算', () {
    expect(const GenSettings().streamGen, isTrue);
    expect(GenSettings.fromJson({'retryCount': 5}).streamGen, isTrue);
    expect(GenSettings.fromJson({'streamGen': 'off'}).streamGen, isTrue);
    expect(GenSettings.fromJson({'streamGen': false}).streamGen, isFalse);
  });

  test('脏数据/缺字段回退默认(重试开 · 1 秒 · 3 次)', () {
    expect(GenSettings.fromJson({}), const GenSettings());
    expect(GenSettings.fromJson({'retryOn429': 'yes'}).retryOn429, isTrue);
    expect(GenSettings.fromJson({}).retryDelaySecs, 1);
    expect(GenSettings.fromJson({}).retryCount, 3);
  });

  test('数值夹取:间隔 0~600、次数 1~99', () {
    expect(GenSettings.fromJson({'retryDelaySecs': -3}).retryDelaySecs, 0);
    expect(GenSettings.fromJson({'retryDelaySecs': 9999}).retryDelaySecs, 600);
    expect(GenSettings.fromJson({'retryCount': 0}).retryCount, 1);
    expect(GenSettings.fromJson({'retryCount': 500}).retryCount, 99);
  });

  testWidgets('生成设置页移除直通 Alpha，数值项统一使用无范围提示的加减弹窗且三按钮同行排列', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final stores = AppStores.ephemeral();
    final container = ProviderContainer(
      overrides: [appStoresProvider.overrideWithValue(stores)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: AppTheme.light(),
          home: const GenSettingsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 已移除「透明图直通 Alpha」开关
    expect(find.textContaining('Alpha'), findsNothing);
    expect(find.textContaining('直通'), findsNothing);

    // 顶部「重试间隔」使用加减弹窗、不显示范围与步长，三按钮同行
    await tester.tap(find.text('重试间隔'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.remove), findsOneWidget);
    expect(find.byIcon(Icons.add), findsOneWidget);
    expect(find.textContaining('范围'), findsNothing);
    expect(find.textContaining('步长'), findsNothing);
    expect(
      tester.getCenter(find.text('立即')).dy,
      closeTo(tester.getCenter(find.text('确定')).dy, 2),
    );
    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(container.read(genSettingsProvider).value?.retryDelaySecs, 2);
    expect(find.text('2 秒'), findsOneWidget);

    final list = find.byType(Scrollable).first;
    final stageRow = find.byKey(const ValueKey('staging-retention-row'));
    final trashRow = find.byKey(const ValueKey('trash-retention-row'));
    await tester.scrollUntilVisible(trashRow, 200, scrollable: list);
    await tester.pumpAndSettle();

    expect(find.text('暂存时间'), findsOneWidget);
    expect(find.text('14 天'), findsOneWidget);
    expect(find.text('回收站时间'), findsOneWidget);
    expect(find.text('30 天'), findsOneWidget);

    // 暂存时间:加减按钮有效、无范围/步长文案、底部三按钮同行不换行
    await tester.tap(stageRow);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.remove), findsOneWidget);
    expect(find.byIcon(Icons.add), findsOneWidget);
    expect(find.textContaining('范围'), findsNothing);
    expect(find.textContaining('步长'), findsNothing);
    final zeroCenter = tester.getCenter(find.text('不自动清理'));
    final cancelCenter = tester.getCenter(find.text('取消'));
    final okCenter = tester.getCenter(find.text('确定'));
    expect(zeroCenter.dy, closeTo(cancelCenter.dy, 2));
    expect(cancelCenter.dy, closeTo(okCenter.dy, 2));
    expect(zeroCenter.dx, lessThan(cancelCenter.dx));
    expect(cancelCenter.dx, lessThan(okCenter.dx));

    await tester.tap(find.byIcon(Icons.remove));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '5');
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(container.read(uiPrefsProvider).galleryStageExpireDays, 5);
    expect(find.text('5 天'), findsOneWidget);

    // 将回收站时间设为不自动清理
    await tester.tap(trashRow);
    await tester.pumpAndSettle();
    await tester.tap(find.text('不自动清理'));
    await tester.pumpAndSettle();
    expect(container.read(uiPrefsProvider).galleryTrashKeepDays, 0);
    expect(find.text('不自动清理'), findsOneWidget);

    // 验证序列化写入 PrefsStore 的内容与默认值
    final saved = UiPrefs.fromJson(
      jsonDecode(stores.prefs.get('ui_prefs')!) as Map<String, dynamic>,
    );
    expect(saved.galleryStageExpireDays, 5);
    expect(saved.galleryTrashKeepDays, 0);
    expect(saved.galleryFoldStacks, isTrue);
    expect(tester.takeException(), isNull);
  });

  test('暂存与回收站保留天数写入 settings.json 后重启保留', () async {
    final root = Directory.systemTemp.createTempSync('plana_retention_persist');
    addTearDown(() async {
      for (var i = 0; i < 10; i++) {
        try {
          root.deleteSync(recursive: true);
          return;
        } catch (_) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    });
    final stores = await AppStores.open(rootOverride: root);
    final c = ProviderContainer(
      overrides: [appStoresProvider.overrideWithValue(stores)],
    );
    addTearDown(c.dispose);
    c
        .read(uiPrefsProvider.notifier)
        .patch(
          (p) => p.copyWith(
            galleryStageExpireDays: 5,
            galleryTrashKeepDays: 0,
          ),
        );
    // 排空 PrefsStore 串行写盘队列
    await stores.prefs.write(
      key: 'ui_prefs',
      value: stores.prefs.get('ui_prefs'),
    );

    final stores2 = await AppStores.open(rootOverride: root);
    final c2 = ProviderContainer(
      overrides: [appStoresProvider.overrideWithValue(stores2)],
    );
    addTearDown(c2.dispose);
    expect(c2.read(uiPrefsProvider).galleryStageExpireDays, 5);
    expect(c2.read(uiPrefsProvider).galleryTrashKeepDays, 0);
    expect(c2.read(uiPrefsProvider).galleryFoldStacks, isTrue);
  });
}
