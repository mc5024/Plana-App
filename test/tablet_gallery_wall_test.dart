// 横屏平板的图库页:默认整页瀑布流,点一张进大图,大图左上角回瀑布流;
// 别处「带着要看的东西跳图库」(AI 助手点图等)直接落在大图上。
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/auth/auth_mode.dart';
import 'package:plana_app/core/net/anlas_provider.dart';
import 'package:plana_app/core/net/nai_client.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/store/gen_settings.dart';
import 'package:plana_app/features/gallery/gallery_state.dart';
import 'package:plana_app/features/gallery/widgets/result_thumb.dart';
import 'package:plana_app/features/shell/shell_state.dart';
import 'package:plana_app/main.dart';

/// 1×1 透明 PNG。
final _png = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, //
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, //
  0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x62, 0x00, 0x01, 0x00, 0x00, //
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, //
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

class _TokenMode extends AuthModeNotifier {
  @override
  Future<AuthMode?> build() async => AuthMode.token;
}

class _PrimedSettings extends GenSettingsNotifier {
  @override
  Future<GenSettings> build() async => const GenSettings(notifyPrimed: true);
}

class _NoAnlas extends AnlasNotifier {
  @override
  Future<NaiSubscription?> build() async => null;
}

final _wallAlbum = find.byKey(const ValueKey('gallery-wall-album'));
final _showWall = find.byKey(const ValueKey('gallery-show-wall'));

void main() {
  testWidgets('横屏平板图库页:默认瀑布流 → 点图进大图 → 回瀑布流;别处跳过来直接进大图', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1366, 1024);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.platformDispatcher.localesTestValue = [const Locale('zh')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appStoresProvider.overrideWithValue(AppStores.ephemeral()),
          authModeProvider.overrideWith(_TokenMode.new),
          genSettingsProvider.overrideWith(_PrimedSettings.new),
          anlasProvider.overrideWith(_NoAnlas.new),
        ],
        child: const PlanaApp(),
      ),
    );
    await tester.pumpAndSettle();

    final container = ProviderScope.containerOf(
      tester.element(find.byType(PlanaApp)),
    );
    final gallery = container.read(galleryProvider.notifier);
    final ids = [
      for (var i = 0; i < 6; i++)
        gallery
            .addResult(
              bytes: _png,
              width: i.isEven ? 832 : 1216,
              height: i.isEven ? 1216 : 832,
              seed: i,
            )
            .id,
    ];

    // 从导航点进图库:默认是整页瀑布流,大图那层不在台上
    container.read(shellIndexProvider.notifier).select(kTabGallery);
    await tester.pumpAndSettle();
    expect(_wallAlbum, findsOneWidget);
    expect(_showWall, findsNothing);

    // 点一张 → 大图,瀑布流收起
    await tester.tap(find.byType(ResultThumb).at(2));
    await tester.pumpAndSettle();
    expect(_showWall, findsOneWidget);
    expect(_wallAlbum, findsNothing);

    // 左上角回瀑布流
    await tester.tap(_showWall);
    await tester.pumpAndSettle();
    expect(_wallAlbum, findsOneWidget);
    expect(_showWall, findsNothing);

    // 别处选好一张再跳过来(AI 助手点图同款):直接落在大图上
    container.read(shellIndexProvider.notifier).select(kTabCreate);
    await tester.pumpAndSettle();
    gallery.select(ids.last);
    container.read(shellIndexProvider.notifier).revealGallery();
    await tester.pumpAndSettle();
    expect(container.read(shellIndexProvider), kTabGallery);
    expect(_showWall, findsOneWidget);
    expect(_wallAlbum, findsNothing);

    // 放行图库索引 / 工作台持久化的防抖 Timer,避免拆树时报 pending timer
    await tester.pump(const Duration(seconds: 2));
  });
}
