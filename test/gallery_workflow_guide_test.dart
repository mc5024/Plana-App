import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/features/gallery/gallery_page.dart';
import 'package:plana_app/features/gallery/widgets/gallery_workflow_guide.dart';
import 'package:plana_app/features/shell/shell_state.dart';
import 'package:plana_app/l10n/app_localizations.dart';

void main() {
  testWidgets('首次切到图库页自动弹出 2 页动画引导，自动演示各阶段且只弹一次', (tester) async {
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
          home: const Scaffold(body: GalleryPage()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('gallery-workflow-guide')), findsNothing);
    expect(needsGalleryWorkflowGuide(stores.prefs), isTrue);

    container.read(shellIndexProvider.notifier).select(kTabGallery);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 350));
    expect(
      find.byKey(const ValueKey('gallery-workflow-guide')),
      findsOneWidget,
    );
    expect(needsGalleryWorkflowGuide(stores.prefs), isFalse);
    expect(find.text('1 / 2'), findsOneWidget);

    // 第 1 页动画:抽象演示生成图飞入「暂存相册」收纳盒，并同步出现在下方最左暂存区
    expect(find.text('图库使用指南'), findsOneWidget);
    expect(find.text('新图统一暂存，浏览相册随心切'), findsOneWidget);
    expect(find.byKey(const ValueKey('guide-step1-gen-node')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('guide-step1-staging-box')),
      findsOneWidget,
    );
    expect(find.text('1'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1800));
    expect(find.text('2'), findsOneWidget);
    expect(find.text('浏览：日常'), findsOneWidget);
    expect(find.byKey(const ValueKey('guide-step1-divider')), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1800));
    expect(find.text('3'), findsOneWidget);

    // 第 2 页动画:顶部「浏览：日常」带「存入跟随此相册」联动标注，自动上滑至「松手存入「日常」」并收入相册
    await tester.tap(find.byKey(const ValueKey('gallery-guide-primary')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.text('2 / 2'), findsOneWidget);
    expect(find.text('上滑新图，存入当前浏览相册'), findsOneWidget);
    expect(find.text('浏览：日常'), findsOneWidget);
    expect(find.text('存入跟随此相册'), findsOneWidget);
    expect(find.byIcon(Icons.west_rounded), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 2500));
    expect(find.text('松手存入「日常」'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1000));
    expect(find.text('已存入「日常」'), findsOneWidget);

    // 点「开始使用」关闭，再次进入图库页不再重复弹出
    await tester.tap(find.byKey(const ValueKey('gallery-guide-primary')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('gallery-workflow-guide')), findsNothing);

    container.read(shellIndexProvider.notifier).select(kTabCreate);
    await tester.pumpAndSettle();
    container.read(shellIndexProvider.notifier).select(kTabGallery);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byKey(const ValueKey('gallery-workflow-guide')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('360 宽英文深色主题下 2 页动画引导无溢出且跳过生效', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final stores = AppStores.ephemeral();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appStoresProvider.overrideWithValue(stores)],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: AppTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () =>
                    showGalleryWorkflowGuide(context, stores.prefs),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Gallery Guide'), findsOneWidget);
    expect(find.text('Staging first, browse any album'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 2000));

    await tester.tap(find.byKey(const ValueKey('gallery-guide-primary')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.text('Swipe up to store in current album'), findsOneWidget);
    expect(find.text('Store target'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 2500));

    await tester.tap(find.byKey(const ValueKey('gallery-guide-primary')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('gallery-workflow-guide')), findsNothing);
    expect(needsGalleryWorkflowGuide(stores.prefs), isFalse);
    expect(tester.takeException(), isNull);
  });
}
