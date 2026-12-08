import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/features/gallery/albums/album_models.dart';
import 'package:plana_app/core/store/ui_prefs.dart';
import 'package:plana_app/features/gallery/albums/album_state.dart';
import 'package:plana_app/features/gallery/albums/album_ui.dart';
import 'package:plana_app/features/gallery/gallery_page.dart';
import 'package:plana_app/features/gallery/gallery_state.dart';
import 'package:plana_app/features/gallery/models.dart';
import 'package:plana_app/features/gallery/widgets/album_editorial_widgets.dart';
import 'package:plana_app/features/gallery/widgets/film_strip.dart';
import 'package:plana_app/features/gallery/widgets/gallery_cull_page.dart';
import 'package:plana_app/features/gallery/widgets/gallery_grid_sheet.dart';
import 'package:plana_app/features/gallery/widgets/result_thumb.dart';
import 'package:plana_app/features/gallery/widgets/stack_card.dart';

void main() {
  late AppStores stores;
  late ProviderContainer container;
  late String albumId;

  setUp(() async {
    stores = AppStores.ephemeral();
    final bytes = File('assets/app_icon.png').readAsBytesSync();
    stores.gallery.initialResults = [
      for (var i = 0; i < 3; i++)
        ResultImage(
          id: 'gen$i',
          width: 64,
          height: 64,
          seed: i,
          createdAt: DateTime.now().millisecondsSinceEpoch - i * 1000,
          bytes: bytes,
        ),
    ];
    // 同真实加载:发号器续在最大 id 之后,新图不跟预置的 gen0 撞号。
    stores.gallery.seq = 3;
    for (final key in [
      'hint_grid_longpress',
      'hint_save_longpress',
      'hint_strip_swipe',
    ]) {
      await stores.prefs.write(key: key, value: '1');
    }
    container = ProviderContainer(
      overrides: [appStoresProvider.overrideWithValue(stores)],
    );
    albumId = await container.read(albumsProvider.notifier).create('旅行');
    await container.read(albumsProvider.notifier).organize({'gen1'}, {albumId});
  });
  tearDown(() {
    container.dispose();
  });

  Widget app(Widget body) => UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: AppTheme.light(),
      home: Scaffold(body: body),
    ),
  );

  testWidgets('相册卡片可以设置新图保存相册并切换主页胶片条', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      app(
        Column(
          children: [
            Builder(
              builder: (context) => TextButton(
                onPressed: () => showGalleryGrid(context),
                child: const Text('历史'),
              ),
            ),
            const Expanded(child: GalleryPage()),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    // 默认浏览与保存目标都是暂存相册,无暂存图时显示暂存空态。
    expect(container.read(gallerySaveTargetProvider).albumId, stagingId);
    expect(container.read(galleryBrowseAlbumProvider), stagingId);
    expect(find.text('暂存相册还没有照片'), findsOneWidget);

    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    expect(find.text('旅行'), findsOneWidget);
    await tester.longPress(find.text('旅行'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('设为浏览相册'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), albumId);
    // 保存目标固定死在暂存相册,不受浏览切换影响。
    expect(container.read(gallerySaveTargetProvider).albumId, stagingId);

    // 点相册卡照常进相册。
    await tester.tap(find.text('旅行'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('回到相册'), findsOneWidget);
    expect(find.text('1 张'), findsWidgets);
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results.single.id,
      'gen1',
    );
    expect(find.text('浏览：旅行'), findsOneWidget);
    await tester.tap(find.text('浏览：旅行'));
    await tester.pumpAndSettle();
    expect(find.text('浏览相册'), findsOneWidget);
    // 去掉额外开关选项,置顶「暂存相册」。
    expect(find.byType(Switch), findsNothing);
    expect(
      tester
          .widgetList<GalleryStackCard>(find.byType(GalleryStackCard))
          .first
          .group
          .label,
      '暂存相册',
    );
    await tester.tap(find.byKey(const ValueKey('browse-album-choice-all')));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), isNull);
    expect(container.read(gallerySaveTargetProvider).albumId, stagingId);
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results,
      hasLength(3),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('长按相册卡只弹选项不放大预览，支持设浏览相册、改名和删除', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showGalleryGrid(context),
            child: const Text('历史'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.more_vert), findsNothing);
    expect(find.text('设为保存相册'), findsNothing);
    expect(find.byIcon(Icons.move_to_inbox), findsNothing);
    expect(find.byIcon(Icons.move_to_inbox_outlined), findsNothing);

    Future<void> longPress(String name) async {
      await tester.longPress(find.text(name));
      await tester.pumpAndSettle();
    }

    // 长按相册卡不再放大预览图卡片,只弹操作菜单。
    await longPress('旅行');
    expect(find.byKey(const ValueKey('lift-frame')), findsNothing);
    expect(find.text('设为浏览相册'), findsOneWidget);
    expect(find.text('设为保存相册'), findsNothing);
    expect(find.text('重命名'), findsOneWidget);
    expect(find.text('删除相册'), findsOneWidget);
    await tester.tap(find.text('设为浏览相册'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), albumId);
    expect(container.read(gallerySaveTargetProvider).albumId, stagingId);
    await longPress('旅行');
    expect(find.text('设为浏览相册'), findsNothing);
    await tester.tapAt(const Offset(8, 8)); // 点遮罩收起菜单
    await tester.pumpAndSettle();

    // 全部相册只有设为浏览相册,没有改名和删除。
    await longPress('全部相册');
    expect(find.byKey(const ValueKey('lift-frame')), findsNothing);
    expect(find.text('重命名'), findsNothing);
    expect(find.text('删除相册'), findsNothing);
    await tester.tap(find.text('设为浏览相册'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), isNull);

    // 收藏和暂存相册也可以长按设为浏览相册。
    await longPress('收藏');
    await tester.tap(find.text('设为浏览相册'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), favoritesId);

    await longPress('暂存相册');
    await tester.tap(find.text('设为浏览相册'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), stagingId);

    await longPress('旅行');
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '出游');
    await tester.runAsync(() async {
      await tester.tap(find.text('保存').last);
      await stores.albums.idle;
    });
    await tester.pumpAndSettle();
    expect(container.read(albumsProvider).name(albumId), '出游');

    await longPress('出游');
    await tester.tap(find.text('删除相册'));
    await tester.pumpAndSettle();
    expect(find.text('删除「出游」？'), findsOneWidget);
    await tester.tap(find.text('删除相册').last);
    // 删除在确认框关掉后的回调里发起:真实时间让文件写完,pump 推进回调,
    // 两边交替到删除落盘为止。
    for (
      var i = 0;
      i < 50 && container.read(albumsProvider).exists(albumId);
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(container.read(albumsProvider).exists(albumId), isFalse);
    expect(find.text('出游'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('相册页为全屏页面，首页与相册内返回箭头位置一致', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showGalleryGrid(context),
            child: const Text('历史'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(tester.getSize(find.byType(Scaffold).last), const Size(369, 821));
    final homeArrow = tester.getRect(find.byIcon(Icons.arrow_back));
    await tester.tap(find.text('全部相册'));
    await tester.pumpAndSettle();
    final innerArrow = tester.getRect(find.byIcon(Icons.arrow_back));
    expect(innerArrow.left, moreOrLessEquals(homeArrow.left));
    expect(innerArrow.top, moreOrLessEquals(homeArrow.top));
    // 回到首页再结束:页面会记住关闭时停在哪一页。
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();
    expect(find.text('新建'), findsOneWidget);
  });

  testWidgets('多选移动：选一个相册就移过去，可以撤销', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late String other;
    await tester.runAsync(() async {
      other = await container.read(albumsProvider.notifier).create('表情包');
    });
    // 移动在选完相册之后才写盘:真实时间让文件写完,pump 推进回调。
    Future<void> settle(bool Function() done) async {
      for (var i = 0; i < 50 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showGalleryGrid(context),
            child: const Text('历史'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('旅行'));
    await tester.pumpAndSettle();
    final yBeforeSelect = tester.getTopLeft(find.byType(ResultThumb).first).dy;
    await tester.tap(find.text('多选'));
    await tester.pumpAndSettle();
    // 进入多选时保留氛围头结构,图片位置不向上跳动。
    expect(
      tester.getTopLeft(find.byType(ResultThumb).first).dy,
      moreOrLessEquals(yBeforeSelect),
    );
    await tester.tap(find.byType(ResultThumb).first);
    await tester.pumpAndSettle();
    // 单行四键底栏:保存 / 移动 / 删除 / 更多同在一行,次级项收进「更多」菜单。
    expect(find.text('整理到相册'), findsNothing);
    expect(find.text('自定义相册'), findsNothing);
    expect(find.text('打包 ZIP'), findsNothing);
    expect(
      tester.getCenter(find.byKey(const ValueKey('selection-move-btn'))).dy,
      moreOrLessEquals(
        tester.getCenter(find.byKey(const ValueKey('selection-save-btn'))).dy,
      ),
    );
    expect(
      tester.getCenter(find.byKey(const ValueKey('selection-more-btn'))).dy,
      moreOrLessEquals(
        tester.getCenter(find.byKey(const ValueKey('selection-save-btn'))).dy,
      ),
    );
    // 点「更多」弹出分享 / 自定义相册 / 打包 ZIP,点外部可关掉。
    await tester.tap(find.byKey(const ValueKey('selection-more-btn')));
    await tester.pumpAndSettle();
    expect(find.text('分享'), findsOneWidget);
    expect(find.text('自定义相册'), findsOneWidget);
    expect(find.text('打包 ZIP'), findsOneWidget);
    await tester.tapAt(const Offset(20, 120));
    await tester.pumpAndSettle();
    await tester.tap(find.text('移动'));
    await tester.pumpAndSettle();
    // 在旅行里:可以移回全部相册(即移出旅行),旅行自己不在列表里。
    expect(find.text('移动到'), findsOneWidget);
    // 和相册首页同一种封面卡。
    expect(find.byType(GalleryStackCard), findsNWidgets(3));
    expect(find.byKey(const ValueKey('move-album-choice-all')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('move-album-choice-$favoritesId')),
      findsOneWidget,
    );
    expect(find.byKey(ValueKey('move-album-choice-$albumId')), findsNothing);
    await tester.tap(find.byKey(ValueKey('move-album-choice-$other')));
    await settle(() => container.read(albumsProvider).contains(other, 'gen1'));
    final albums = container.read(albumsProvider);
    expect(albums.contains(other, 'gen1'), isTrue);
    expect(albums.contains(albumId, 'gen1'), isFalse);
    expect(find.text('已移动 1 张到「表情包」'), findsOneWidget);

    await tester.tap(find.text('撤销'));
    await settle(
      () => container.read(albumsProvider).contains(albumId, 'gen1'),
    );
    expect(container.read(albumsProvider).contains(albumId, 'gen1'), isTrue);
    expect(container.read(albumsProvider).contains(other, 'gen1'), isFalse);

    // 回到首页再结束:面板会记住关闭时停在哪一页。
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('空相册页的「选择相册」切换浏览相册，保存目标保持暂存相册', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late String empty;
    await tester.runAsync(() async {
      empty = await container.read(albumsProvider.notifier).create('空相册');
    });
    container.read(albumsProvider.notifier).browse(empty);
    await tester.pumpWidget(app(const GalleryPage()));
    await tester.pumpAndSettle();
    expect(find.text('这个相册还没有照片'), findsOneWidget);
    expect(find.text('浏览相册'), findsOneWidget);
    expect(find.text('从全部作品添加'), findsNothing);
    expect(find.text('将新图保存到这里'), findsNothing);
    expect(find.byType(FilmStrip), findsNothing);

    await tester.tap(find.text('选择相册'));
    await tester.pumpAndSettle();
    // 打开「浏览相册」面板,置顶暂存相册,包含全部相册、收藏与用户相册。
    expect(find.byType(GalleryStackCard), findsNWidgets(5));
    expect(
      find.byKey(const ValueKey('browse-album-choice-$stagingId')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('browse-album-choice-$favoritesId')),
      findsOneWidget,
    );
    expect(find.text('新建'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('browse-album-choice-$albumId')));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), albumId);
    expect(container.read(gallerySaveTargetProvider).albumId, stagingId);
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results.single.id,
      'gen1',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('浏览相册胶囊在画布左下角，字加粗，种子不再显示', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    container.read(albumsProvider.notifier).browse(null);
    await tester.pumpWidget(app(const GalleryPage()));
    await tester.pumpAndSettle();
    final label = find.text('浏览：全部相册');
    expect(tester.widget<Text>(label).style!.fontWeight, FontWeight.w700);
    expect(tester.widget<Text>(label).style!.fontSize, 13);
    final chip = tester.getRect(
      find.ancestor(of: label, matching: find.byType(Material)).first,
    );
    final strip = tester.getRect(find.byType(FilmStrip));
    expect(chip.left, moreOrLessEquals(12));
    expect(chip.bottom, moreOrLessEquals(strip.top - 4));
    expect(find.byIcon(Icons.grain), findsNothing);
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
  });

  testWidgets('相册首页多选：勾整本相册，全部相册不能选，删除只删相册', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late String other;
    await tester.runAsync(() async {
      other = await container.read(albumsProvider.notifier).create('表情包');
    });
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showGalleryGrid(context),
            child: const Text('历史'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('多选'));
    await tester.pumpAndSettle();
    expect(find.text('已选 0 个相册'), findsOneWidget);
    // 首行三颗:保存 / 打包 ZIP / 删除,没有图片多选那两行。
    expect(find.text('打包 ZIP'), findsOneWidget);
    expect(find.text('移动'), findsNothing);

    // 全部相册点不上。
    await tester.tap(find.text('全部相册'));
    await tester.pumpAndSettle();
    expect(find.text('已选 0 个相册'), findsOneWidget);
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 个相册'), findsOneWidget);
    await tester.tap(find.text('全不选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('表情包'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 个相册'), findsOneWidget);

    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.text('删除 1 个相册？'), findsOneWidget);
    await tester.tap(find.text('删除相册'));
    // 删除在确认框关掉后才写盘:真实时间让文件写完,pump 推进回调。
    for (
      var i = 0;
      i < 50 && container.read(albumsProvider).exists(other);
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(container.read(albumsProvider).exists(other), isFalse);
    expect(container.read(albumsProvider).exists(albumId), isTrue);
    // 图片不跟着删,多选也退了。
    expect(container.read(galleryProvider).results, hasLength(3));
    expect(find.text('多选'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('浏览其他相册时仅新生成暂存图与相册图视觉分隔、不含历史旧暂存，默认存入目标按相册生效', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bytes = File('assets/app_icon.png').readAsBytesSync();
    await tester.pumpWidget(app(const GalleryPage()));
    await tester.pumpAndSettle();
    // 切换浏览相册前已有的历史暂存图,切到其他相册后不该被带进胶片条。
    late String oldStaged;
    await tester.runAsync(() async {
      final r = await container
          .read(galleryProvider.notifier)
          .addResultToGallery(bytes: bytes, width: 64, height: 64, seed: 8);
      oldStaged = r.id;
    });
    await tester.pumpAndSettle();
    final albums = container.read(albumsProvider.notifier);
    albums.browse(albumId);
    await tester.runAsync(() => stores.gallery.flushIndex());
    await tester.pumpAndSettle();
    // 仅展示旅行相册自身图片,不含切换前的历史暂存图 oldStaged,也不画分隔条。
    expect(find.byKey(const ValueKey('film-strip-divider')), findsNothing);
    expect(tester.widget<FilmStrip>(find.byType(FilmStrip)).stagedCount, 0);
    expect(
      tester
          .widget<FilmStrip>(find.byType(FilmStrip))
          .results
          .map((e) => e.id)
          .toList(),
      ['gen1'],
    );
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results.map((e) => e.id),
      isNot(contains(oldStaged)),
    );

    late String fresh;
    await tester.runAsync(() async {
      final r = await container
          .read(galleryProvider.notifier)
          .addResultToGallery(bytes: bytes, width: 64, height: 64, seed: 9);
      fresh = r.id;
    });
    await tester.pumpAndSettle();
    final strip = tester.widget<FilmStrip>(find.byType(FilmStrip));
    expect(strip.stagedCount, 1);
    expect(strip.results.map((e) => e.id).toList(), [fresh, 'gen1']);
    expect(container.read(galleryBrowseAlbumProvider), albumId);
    expect(container.read(galleryResultPreviewProvider), isNull);
    expect(container.read(galleryProvider).selectedId, fresh);
    // 胶片条展示分隔条,且仅本次新生成的暂存图在左、相册图在右。
    final divider = find.byKey(const ValueKey('film-strip-divider'));
    expect(divider, findsOneWidget);
    final freshThumb = find.byKey(ValueKey('r:$fresh'));
    final albumThumb = find.byKey(const ValueKey('r:gen1'));
    expect(
      tester.getTopLeft(freshThumb).dx,
      lessThan(tester.getTopLeft(divider).dx),
    );
    expect(
      tester.getTopLeft(divider).dx,
      lessThan(tester.getTopLeft(albumThumb).dx),
    );

    // 画布前缀为「浏览：」且不再显示存入按钮;正式图上滑仍保留收藏,暂存图上滑存入「旅行」。
    expect(find.text('浏览：旅行'), findsOneWidget);
    expect(find.text('存入'), findsNothing);
    expect(find.text('收入'), findsNothing);

    final favDrag = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('r:gen1'))),
    );
    await favDrag.moveBy(const Offset(0, -40));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('拖到这里收藏'), findsOneWidget);
    await favDrag.up();
    await tester.pumpAndSettle();

    final storeDrag = await tester.startGesture(
      tester.getCenter(find.byKey(ValueKey('r:$fresh'))),
    );
    await storeDrag.moveBy(const Offset(0, -40));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('拖到这里存入「旅行」'), findsOneWidget);
    await storeDrag.moveTo(tester.getCenter(find.text('拖到这里存入「旅行」')));
    await tester.pump();
    expect(find.text('松手存入「旅行」'), findsOneWidget);
    await storeDrag.up();
    for (
      var i = 0;
      i < 50 && container.read(galleryViewProvider).stagedCount > 0;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('film-strip-divider')), findsNothing);
    expect(tester.widget<FilmStrip>(find.byType(FilmStrip)).stagedCount, 0);
    expect(
      tester
          .widget<FilmStrip>(find.byType(FilmStrip))
          .results
          .map((e) => e.id)
          .toList(),
      [fresh, 'gen1'],
    );
    expect(container.read(albumsProvider).contains(albumId, fresh), isTrue);
    expect(find.text('已存入「旅行」'), findsOneWidget);
    expect(find.text('换相册'), findsOneWidget);
    // 点提示条「换相册」可改存到「全部相册」(移出「旅行」)。
    await tester.tap(find.text('换相册'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('move-album-choice-$stagingId')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('move-album-choice-all')));
    for (
      var i = 0;
      i < 50 && container.read(albumsProvider).contains(albumId, fresh);
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(container.read(albumsProvider).contains(albumId, fresh), isFalse);

    // 切到「全部相册」时不含历史旧暂存 oldStaged;在全部相册下新生成的图上滑默认存入「全部相册」。
    albums.browse(null);
    await tester.runAsync(() => stores.gallery.flushIndex());
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('film-strip-divider')), findsNothing);
    expect(tester.widget<FilmStrip>(find.byType(FilmStrip)).stagedCount, 0);
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results,
      hasLength(4),
    );
    late String freshAll;
    await tester.runAsync(() async {
      final r = await container
          .read(galleryProvider.notifier)
          .addResultToGallery(bytes: bytes, width: 64, height: 64, seed: 10);
      freshAll = r.id;
    });
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('film-strip-divider')), findsOneWidget);
    expect(tester.widget<FilmStrip>(find.byType(FilmStrip)).stagedCount, 1);
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results.first.id,
      freshAll,
    );
    final allStoreDrag = await tester.startGesture(
      tester.getCenter(find.byKey(ValueKey('r:$freshAll'))),
    );
    await allStoreDrag.moveBy(const Offset(0, -40));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('拖到这里存入「全部相册」'), findsOneWidget);
    await allStoreDrag.moveTo(tester.getCenter(find.text('拖到这里存入「全部相册」')));
    await tester.pump();
    expect(find.text('松手存入「全部相册」'), findsOneWidget);
    await allStoreDrag.up();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('film-strip-divider')), findsNothing);
    expect(
      container
          .read(galleryProvider)
          .results
          .firstWhere((e) => e.id == freshAll)
          .staged,
      isFalse,
    );
    expect(container.read(albumsProvider).ofImage(freshAll), isEmpty);
    expect(find.text('已存入「全部相册」'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('打开相册不切换图库页显示；点非当前浏览相册的图走临时预览不改胶片条', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late String other;
    await tester.runAsync(() async {
      other = await container.read(albumsProvider.notifier).create('表情包');
      await container.read(albumsProvider.notifier).organize({'gen2'}, {other});
    });
    container.read(albumsProvider.notifier).browse(other);
    await tester.pumpWidget(
      app(
        Column(
          children: [
            Builder(
              builder: (context) => TextButton(
                onPressed: () => showGalleryGrid(context),
                child: const Text('历史'),
              ),
            ),
            const Expanded(child: GalleryPage()),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results.single.id,
      'gen2',
    );

    // 打开「旅行」并点里面的 gen1:浏览相册与胶片条仍留在「表情包」,画布以临时预览显示 gen1。
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('旅行'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), other);
    await tester.tap(
      find.descendant(
        of: find.byType(CustomScrollView),
        matching: find.byType(ResultThumb),
      ),
    );
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), other);
    expect(container.read(galleryResultPreviewProvider)?.imageId, 'gen1');
    expect(container.read(galleryResultPreviewProvider)?.fromSave, isFalse);
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results.single.id,
      'gen2',
    );
    // 点关闭预览回到胶片条原图。
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(container.read(galleryResultPreviewProvider), isNull);

    // 回到首页再结束:面板会记住关闭时停在哪一页。
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('收藏可设为浏览相册；在收藏里点图不切换其他浏览相册', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final albums = container.read(albumsProvider.notifier);
    // 旅行里只有 gen1;收藏 gen1、gen2。
    await tester.runAsync(() async {
      await albums.setFavorite('gen1', true);
      await albums.setFavorite('gen2', true);
    });
    // 收藏可以作为浏览相册,保存目标仍固定在暂存相册。
    albums.browse(favoritesId);
    expect(container.read(galleryBrowseAlbumProvider), favoritesId);
    expect(container.read(gallerySaveTargetProvider).albumId, stagingId);
    expect(container.read(galleryViewProvider).results, hasLength(2));

    albums.browse(albumId);
    await tester.pumpWidget(
      app(
        Column(
          children: [
            Builder(
              builder: (context) => TextButton(
                onPressed: () => showGalleryGrid(context),
                child: const Text('历史'),
              ),
            ),
            const Expanded(child: GalleryPage()),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    Finder thumb(String id) => find.descendant(
      of: find.byType(CustomScrollView),
      matching: find.byWidgetPredicate(
        (w) => w is ResultThumb && w.result.id == id,
      ),
    );

    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('收藏'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('回到相册'), findsOneWidget);
    expect(container.read(galleryBrowseAlbumProvider), albumId);

    // gen1 在当前浏览相册(旅行)里:直接选中,不走预览。
    await tester.tap(thumb('gen1'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), albumId);
    expect(container.read(galleryResultPreviewProvider), isNull);
    expect(container.read(galleryViewProvider).selectedId, 'gen1');

    // gen2 不在当前浏览相册(旅行)里:走临时预览,不切换浏览相册。
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(thumb('gen2'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), albumId);
    expect(container.read(galleryResultPreviewProvider)?.imageId, 'gen2');

    // 回到首页再结束:面板会记住关闭时停在哪一页。
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('长按图片设为这本的封面，再长按可以取消', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    // 旅行里有 gen1、gen2,默认封面是较新的 gen1。
    await tester.runAsync(
      () =>
          container.read(albumsProvider.notifier).organize({'gen2'}, {albumId}),
    );
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showGalleryGrid(context),
            child: const Text('历史'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    String coverOf(String album) => tester
        .widget<ResultThumb>(
          find
              .descendant(
                of: album == '全部相册'
                    ? find.byType(AllPhotosHeroCard)
                    : find.ancestor(
                        of: find.text(album),
                        matching: find.byType(EditorialPosterCard),
                      ),
                matching: find.byType(ResultThumb),
              )
              .first,
        )
        .result
        .id;
    expect(coverOf('旅行'), 'gen1');

    Future<void> longPressImage(String id) async {
      await tester.longPress(
        find.byWidgetPredicate((w) => w is MetaData && w.metaData == id),
      );
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
    }

    // 写盘在菜单关掉之后:真实时间让文件写完,pump 推进回调。
    Future<void> settle(bool Function() done) async {
      for (var i = 0; i < 50 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    // 等顶部提示条收起,它会盖住面板顶上的返回键。
    Future<void> backHome() async {
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('回到相册'));
      await tester.pumpAndSettle();
    }

    await tester.tap(find.text('旅行'));
    await tester.pumpAndSettle();
    await longPressImage('gen2');
    expect(find.text('取消封面'), findsNothing);
    await tester.tap(find.text('设为封面'));
    await settle(
      () =>
          container.read(albumsProvider).cover(albumId)?.sourceImageId ==
          'gen2',
    );
    expect(find.text('已设为「旅行」的封面'), findsOneWidget);
    await backHome();
    expect(coverOf('旅行'), 'gen2');
    // 只动这一本:全部相册还是最新那张。
    expect(coverOf('全部相册'), 'gen0');

    await tester.tap(find.text('旅行'));
    await tester.pumpAndSettle();
    await longPressImage('gen2');
    expect(find.text('设为封面'), findsNothing);
    await tester.tap(find.text('取消封面'));
    await settle(() => container.read(albumsProvider).cover(albumId) == null);
    await backHome();
    expect(coverOf('旅行'), 'gen1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('长按图片收藏，固定的「收藏」相册里可以取消', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showGalleryGrid(context),
            child: const Text('历史'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    Finder pill(String album) => find
        .ancestor(of: find.text(album), matching: find.byType(InkWell))
        .first;
    // 顶部为全部相册 Hero + 收藏/回收站快捷条 + 自定义海报卡。
    expect(find.byType(AllPhotosHeroCard), findsOneWidget);
    expect(find.byType(QuickFixedRow), findsOneWidget);
    expect(find.byType(EditorialPosterCard), findsOneWidget);
    expect(
      find.descendant(of: pill('收藏'), matching: find.text('0 张')),
      findsOneWidget,
    );
    // 固定快捷条「收藏」支持长按设为浏览相册,但不能改名/删除。
    expect(tester.widget<InkWell>(pill('收藏')).onLongPress, isNotNull);

    Future<void> longPressImage(String id) async {
      await tester.longPress(
        find.byWidgetPredicate((w) => w is MetaData && w.metaData == id),
      );
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
    }

    Future<void> settle(bool Function() done) async {
      for (var i = 0; i < 50 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    Future<void> backHome() async {
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('回到相册'));
      await tester.pumpAndSettle();
    }

    await tester.tap(find.text('全部相册'));
    await tester.pumpAndSettle();
    await longPressImage('gen2');
    expect(find.text('取消收藏'), findsNothing);
    await tester.tap(find.text('收藏'));
    await settle(() => container.read(albumsProvider).isFavorite('gen2'));
    expect(find.text('已收藏'), findsOneWidget);
    await backHome();
    expect(
      find.descendant(of: pill('收藏'), matching: find.text('1 张')),
      findsOneWidget,
    );
    // 封面固定是图标,不取图。
    expect(
      find.descendant(of: pill('收藏'), matching: find.byType(ResultThumb)),
      findsNothing,
    );
    expect(
      find.descendant(
        of: pill('收藏'),
        matching: find.byIcon(Icons.favorite_border),
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('收藏'));
    await tester.pumpAndSettle();
    await longPressImage('gen2');
    expect(find.text('设为封面'), findsNothing);
    await tester.tap(find.text('取消收藏'));
    await settle(() => !container.read(albumsProvider).isFavorite('gen2'));
    expect(find.text('已取消收藏'), findsOneWidget);
    expect(find.text('这个相册还没有图片'), findsOneWidget);
    // 撤销:图回到收藏里。
    await tester.tap(find.text('撤销'));
    await settle(() => container.read(albumsProvider).isFavorite('gen2'));
    expect(
      find.byWidgetPredicate((w) => w is MetaData && w.metaData == 'gen2'),
      findsOneWidget,
    );
    await backHome();
    expect(tester.takeException(), isNull);
  });

  testWidgets('删除进回收站，回收站里点图恢复，回到原相册', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showGalleryGrid(context),
            child: const Text('历史'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    Finder pill(String album) => find
        .ancestor(of: find.text(album), matching: find.byType(InkWell))
        .first;
    Finder poster(String album) => find.ancestor(
      of: find.text(album),
      matching: find.byType(EditorialPosterCard),
    );
    Finder image(String id) =>
        find.byWidgetPredicate((w) => w is MetaData && w.metaData == id);
    // 回收站位于顶部快捷条,空的时候也在;空着不挂长按菜单。
    expect(
      find.descendant(of: pill('回收站'), matching: find.text('0 张')),
      findsOneWidget,
    );
    expect(tester.widget<InkWell>(pill('回收站')).onLongPress, isNull);

    await tester.tap(find.text('全部相册'));
    await tester.pumpAndSettle();
    await tester.longPress(image('gen1'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.text('已移到回收站'), findsOneWidget);
    expect(image('gen1'), findsNothing);
    expect(container.read(galleryProvider).trash.single.image.id, 'gen1');

    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: pill('回收站'), matching: find.text('1 张')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: pill('回收站'), matching: find.byType(ResultThumb)),
      findsNothing,
    );
    expect(
      find.descendant(of: poster('旅行'), matching: find.text('0 张')),
      findsOneWidget,
    );

    await tester.tap(find.text('回收站'));
    await tester.pumpAndSettle();
    expect(find.text('1 张 · $kTrashKeepDays 天后删除'), findsOneWidget);
    // 修改回收站保留天数即时更新倒计时提示,设为 0(不自动清理)时不再显示倒计时
    container
        .read(uiPrefsProvider.notifier)
        .patch((p) => p.copyWith(galleryTrashKeepDays: 7));
    await tester.pumpAndSettle();
    expect(find.text('1 张 · 7 天后删除'), findsOneWidget);
    container
        .read(uiPrefsProvider.notifier)
        .patch((p) => p.copyWith(galleryTrashKeepDays: 0));
    await tester.pumpAndSettle();
    expect(find.text('1 张'), findsNWidgets(2));
    expect(find.textContaining('天后删除'), findsNothing);
    container
        .read(uiPrefsProvider.notifier)
        .patch((p) => p.copyWith(galleryTrashKeepDays: kTrashKeepDays));
    await tester.pumpAndSettle();
    expect(find.byTooltip('搜索提示词标签'), findsNothing);
    // 点一下就抬起,菜单里是恢复和彻底删除。
    await tester.tap(image('gen1'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('彻底删除'), findsOneWidget);
    await tester.tap(find.text('恢复'));
    await tester.pumpAndSettle();
    expect(find.text('回收站是空的'), findsOneWidget);
    expect(container.read(galleryProvider).trash, isEmpty);
    expect(
      [for (final r in container.read(galleryProvider).results) r.id],
      ['gen0', 'gen1', 'gen2'],
    );
    expect(container.read(albumsProvider).contains(albumId, 'gen1'), isTrue);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('「收藏」不出现在「保存到」里，多选时不能勾', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => Column(
            children: [
              TextButton(
                onPressed: () => showGalleryGrid(context),
                child: const Text('历史'),
              ),
              TextButton(
                onPressed: () => showGalleryBrowseAlbumPicker(context),
                child: const Text('浏览目标'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.text('浏览目标'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('browse-album-choice-all')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('browse-album-choice-$favoritesId')),
      findsOneWidget,
    );
    await tester.tapAt(const Offset(195, 20));
    await tester.pumpAndSettle();

    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('多选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('收藏'));
    await tester.pumpAndSettle();
    expect(find.text('已选 0 个相册'), findsOneWidget);
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 个相册'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('新建相册不再自动打开，且不再提供设为保存相册勾选框', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showGalleryGrid(context),
            child: const Text('历史'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建'));
    await tester.pumpAndSettle();
    expect(find.text('设为保存相册'), findsNothing);
    expect(find.byType(Checkbox), findsNothing);
    await tester.enterText(find.byType(TextField).last, '新相册');
    await tester.runAsync(() async {
      await tester.tap(find.text('保存').last);
      await stores.albums.idle;
    });
    await tester.pumpAndSettle();
    final created = container.read(albumsProvider).albums.first;
    expect(created.name, '新相册');
    expect(container.read(gallerySaveTargetProvider).albumId, stagingId);
    expect(container.read(galleryBrowseAlbumProvider), stagingId);
    // 新建后停留在相册首页,不再自动打开新相册。
    expect(find.byTooltip('回到相册'), findsNothing);
    expect(find.text('新相册'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('大相册分组:新建、归组、折叠、未分组在底层、选择弹层分段与解散保留相册', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late String other;
    await tester.runAsync(() async {
      other = await container.read(albumsProvider.notifier).create('表情包');
    });
    Future<void> settle(bool Function() done) async {
      for (var i = 0; i < 50 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => Column(
            children: [
              TextButton(
                onPressed: () => showGalleryGrid(context),
                child: const Text('历史'),
              ),
              TextButton(
                onPressed: () => showGalleryBrowseAlbumPicker(context),
                child: const Text('浏览目标'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();

    // 顶栏新建分组
    await tester.tap(find.byTooltip('新建分组'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '角色合集');
    await tester.runAsync(() async {
      await tester.tap(find.text('保存').last);
      await stores.albums.idle;
    });
    await tester.pumpAndSettle();
    final gid = container.read(albumsProvider).groups.single.id;
    expect(find.text('角色合集'), findsOneWidget);
    expect(find.text('未分组'), findsOneWidget);
    // 固定相册在顶,大分组在中,未分组在底层
    expect(
      tester.getTopLeft(find.text('全部相册')).dy,
      lessThan(tester.getTopLeft(find.text('角色合集')).dy),
    );
    expect(
      tester.getTopLeft(find.text('角色合集')).dy,
      lessThan(tester.getTopLeft(find.text('未分组')).dy),
    );

    // 长按相册「旅行」移至分组
    await tester.longPress(find.text('旅行'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    await tester.tap(find.text('移至分组'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('group-choice-$gid')));
    await settle(
      () => container.read(albumsProvider).album(albumId)?.groupId == gid,
    );
    expect(container.read(albumsProvider).album(albumId)?.groupId, gid);
    expect(container.read(albumsProvider).album(other)?.groupId, isNull);
    expect(
      tester.getTopLeft(find.text('旅行')).dy,
      lessThan(tester.getTopLeft(find.text('未分组')).dy),
    );

    // 等顶部提示条收起
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();

    // 点击分组段头折叠 / 展开
    await tester.tap(find.text('角色合集'));
    await tester.pumpAndSettle();
    expect(find.text('旅行'), findsNothing);
    expect(
      container.read(uiPrefsProvider).collapsedAlbumGroups.contains(gid),
      isTrue,
    );
    await tester.tap(find.text('角色合集'));
    await tester.pumpAndSettle();
    expect(find.text('旅行'), findsOneWidget);

    // 回到主界面测「浏览相册」弹层按分组分段展示
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    await tester.tap(find.text('浏览目标'));
    await tester.pumpAndSettle();
    expect(find.text('角色合集'), findsOneWidget);
    expect(find.text('未分组'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('旅行')).dy,
      lessThan(tester.getTopLeft(find.text('表情包')).dy),
    );
    await tester.tap(find.byKey(ValueKey('browse-album-choice-$other')));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), other);
    expect(container.read(gallerySaveTargetProvider).albumId, stagingId);

    // 重新进相册页(停在相册首页)并解散分组:相册与图片都保留
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('解散分组'));
    await tester.pumpAndSettle();
    expect(find.text('解散「角色合集」？'), findsOneWidget);
    await tester.tap(find.text('解散分组').last);
    await settle(() => container.read(albumsProvider).groups.isEmpty);
    expect(container.read(albumsProvider).album(albumId)?.groupId, isNull);
    expect(container.read(albumsProvider).exists(albumId), isTrue);
    expect(container.read(galleryProvider).results, hasLength(3));
    expect(find.text('未分组'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('挑图模式为全屏页面并展示大相册分组', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.runAsync(() async {
      final n = container.read(albumsProvider.notifier);
      final gid = await n.createGroup('日常');
      await n.setAlbumsGroup({albumId}, gid);
    });
    List<String>? picked;
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              picked = await showGalleryPicker(context, max: 1);
            },
            child: const Text('挑图'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('挑图'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(tester.getSize(find.byType(Scaffold).last), const Size(369, 821));
    expect(find.text('日常'), findsOneWidget);
    expect(find.text('回收站'), findsNothing);
    await tester.tap(find.text('旅行'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ResultThumb).first);
    await tester.pumpAndSettle();
    expect(picked, ['gen1']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('方案 A 分组卷轴/展开切换、新建相册不失焦选分组、浮动多选栏与快筛页按钮尺寸', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    late String gid;
    await tester.runAsync(() async {
      final n = container.read(albumsProvider.notifier);
      final second = await n.create('夏日');
      gid = await n.createGroup('主题合集');
      await n.setAlbumsGroup({albumId, second}, gid);
    });
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => Column(
            children: [
              TextButton(
                onPressed: () => showGalleryGrid(context),
                child: const Text('历史'),
              ),
              TextButton(
                onPressed: () => showGalleryCullPage(
                  context,
                  imageIds: const ['gen0', 'gen1'],
                  title: '暂存相册',
                ),
                child: const Text('打开快筛'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    // 分组卷轴/展开切换恢复旧版
    expect(find.byKey(ValueKey('group-layout-$gid')), findsOneWidget);
    expect(find.text('展开'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('旅行')).dy,
      moreOrLessEquals(tester.getTopLeft(find.text('夏日')).dy),
    );
    await tester.tap(find.byKey(ValueKey('group-layout-$gid')));
    await tester.pumpAndSettle();
    expect(
      container.read(uiPrefsProvider).expandedAlbumGroups.contains(gid),
      isTrue,
    );
    expect(find.text('卷轴'), findsOneWidget);
    await tester.tap(find.byKey(ValueKey('group-layout-$gid')));
    await tester.pumpAndSettle();
    expect(
      container.read(uiPrefsProvider).expandedAlbumGroups.contains(gid),
      isFalse,
    );

    // 进多选确认多选栏为浮动胶囊样式(两侧距屏幕有边距,底部悬空)
    await tester.tap(find.text('多选'));
    await tester.pumpAndSettle();
    final barRect = tester.getRect(
      find.byKey(const ValueKey('floating-selection-bar')),
    );
    expect(barRect.left, greaterThan(0));
    expect(barRect.bottom, lessThan(821));
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();

    // 新建相册弹窗:点分组胶囊不让输入框失去焦点
    await tester.tap(find.text('新建'));
    await tester.pumpAndSettle();
    final focusBefore = FocusManager.instance.primaryFocus;
    expect(focusBefore, isNotNull);
    await tester.tap(find.byKey(ValueKey('album-dialog-group-$gid')));
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus, same(focusBefore));
    await tester.enterText(find.byType(TextField).last, '秋日');
    await tester.runAsync(() async {
      await tester.tap(find.text('保存').last);
      await stores.albums.idle;
    });
    await tester.pumpAndSettle();
    expect(
      container
          .read(albumsProvider)
          .albumsInGroup(gid)
          .any((a) => a.name == '秋日'),
      isTrue,
    );

    // 退回主入口并打开快筛页:核对存入相册胶囊为适中尺寸(32dp)且不再展示底部滑动引导条
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开快筛'));
    await tester.pumpAndSettle();
    final targetRect = tester.getRect(
      find.byKey(const ValueKey('cull-target-album')),
    );
    expect(targetRect.height, inInclusiveRange(30, 36));
    expect(find.text('左滑丢弃'), findsNothing);
    expect(find.text('上滑收藏'), findsNothing);
    expect(find.text('右滑存入'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('演变链自动叠栈、检视选优只留终稿与撤销，且可随时切换展开', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bytes = File('assets/app_icon.png').readAsBytesSync();
    late String derivedId;
    await tester.runAsync(() async {
      final r = await container
          .read(galleryProvider.notifier)
          .addResultToGallery(
            bytes: bytes,
            width: 64,
            height: 64,
            seed: 99,
            target: const GallerySaveTarget.all(),
            badge: ResultBadge.inpaint,
            inpaintFrom: 'gen0',
          );
      derivedId = r.id;
    });
    await tester.pumpWidget(
      app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => showGalleryGrid(context),
            child: const Text('历史'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部相册'));
    await tester.pumpAndSettle();

    // 4 张图里 gen0 + derivedId 合为一叠「2 版」,网格里显示 3 格(叠栈格内含主图+实图叠层共 2 张缩略图)
    expect(find.text('折叠重复'), findsOneWidget);
    expect(
      tester.getRect(find.byKey(const ValueKey('gallery-stack-toggle'))).height,
      inInclusiveRange(32, 35),
    );
    expect(
      tester.getRect(find.byKey(const ValueKey('gallery-date-filter'))).height,
      inInclusiveRange(32, 35),
    );
    expect(find.text('2 版'), findsOneWidget);
    final gridTiles = find.byWidgetPredicate(
      (w) => w is MetaData && w.metaData is String,
    );
    expect(gridTiles, findsNWidgets(3));
    final stackTile = find.byWidgetPredicate(
      (w) => w is MetaData && w.metaData == derivedId,
    );
    expect(
      find.descendant(of: stackTile, matching: find.byType(ResultThumb)),
      findsNWidgets(2),
    );

    // 点开叠栈检视面板,一键只留终稿清理旧版
    await tester.tap(find.text('2 版'));
    await tester.pumpAndSettle();
    expect(find.text('演变过程'), findsOneWidget);
    expect(find.text('只留此版，清理其余 1 张'), findsOneWidget);
    await tester.tap(find.text('只留此版，清理其余 1 张'));
    await tester.pumpAndSettle();
    expect(container.read(galleryProvider).trash.single.image.id, 'gen0');
    expect(
      container.read(galleryProvider).results.any((e) => e.id == derivedId),
      isTrue,
    );
    expect(find.text('2 版'), findsNothing);

    // 撤销恢复旧版后,叠栈重新出现
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(container.read(galleryProvider).trash, isEmpty);
    expect(find.text('2 版'), findsOneWidget);

    // 切换叠栈开关展开全部 4 张,按钮文案切为「全部展开」
    await tester.tap(find.byKey(const ValueKey('gallery-stack-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('全部展开'), findsOneWidget);
    expect(find.text('2 版'), findsNothing);
    expect(gridTiles, findsNWidgets(4));
    expect(find.byType(ResultThumb), findsNWidgets(4));

    // 回到首页收尾,不影响后续测试的记忆状态
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('默认暂存相册与胶片条联动、画布一键收入、全屏快筛与过期自动进回收站', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bytes = File('assets/app_icon.png').readAsBytesSync();
    await tester.pumpWidget(
      app(
        Column(
          children: [
            Builder(
              builder: (context) => TextButton(
                onPressed: () => showGalleryGrid(context),
                child: const Text('历史'),
              ),
            ),
            const Expanded(child: GalleryPage()),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 默认保存目标就是暂存相册,新生成的 2 张图自动带 staged 标记并展示在底部胶片条。
    expect(container.read(gallerySaveTargetProvider).albumId, stagingId);
    late String s1, s2;
    await tester.runAsync(() async {
      final n = container.read(galleryProvider.notifier);
      final target = container.read(gallerySaveTargetProvider);
      s1 = (await n.addResultToGallery(
        bytes: bytes,
        width: 64,
        height: 64,
        seed: 201,
        target: target,
      )).id;
      s2 = (await n.addResultToGallery(
        bytes: bytes,
        width: 64,
        height: 64,
        seed: 202,
        target: target,
      )).id;
    });
    await tester.pumpAndSettle();
    expect(find.text('浏览：暂存相册'), findsOneWidget);
    // 直接浏览暂存相册时不画分隔标,也不显示画布存入按钮。
    expect(find.byKey(const ValueKey('film-strip-divider')), findsNothing);
    expect(find.text('存入'), findsNothing);
    expect(
      tester
          .widget<FilmStrip>(find.byType(FilmStrip))
          .results
          .map((e) => e.id)
          .toList(),
      [s2, s1],
    );

    // 上滑暂存图 s2 到中间「存入「全部相册」」,松手后正式存入全部相册,胶片条仅剩 s1。
    final drag = await tester.startGesture(
      tester.getCenter(find.byKey(ValueKey('r:$s2'))),
    );
    await drag.moveBy(const Offset(0, -40));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('拖到这里存入「全部相册」'), findsOneWidget);
    await drag.moveTo(tester.getCenter(find.text('拖到这里存入「全部相册」')));
    await tester.pump();
    await drag.up();
    await tester.pumpAndSettle();
    expect(
      container
          .read(galleryProvider)
          .results
          .firstWhere((e) => e.id == s2)
          .staged,
      isFalse,
    );
    expect(container.read(albumsProvider).ofImage(s2), isEmpty);
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results.single.id,
      s1,
    );

    // 进相册首页看到「暂存相册」横幅,且「全部相册」与暂存隔离(原 3 张 + 存入的 s2 = 4 张,不含未存的 s1)。
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    expect(find.byType(StagingInboxBanner), findsOneWidget);
    expect(
      tester.widget<AllPhotosHeroCard>(find.byType(AllPhotosHeroCard)).count,
      4,
    );
    expect(find.text('暂存相册'), findsOneWidget);
    await tester.tap(find.text('快筛'));
    await tester.pumpAndSettle();
    expect(find.byType(GalleryCullPage), findsOneWidget);

    await tester.tap(find.text('丢弃'));
    await tester.pumpAndSettle();
    expect(container.read(galleryProvider).trash.single.image.id, s1);
    expect(find.text('筛选完成'), findsOneWidget);

    // 撤销后回到 s1
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(container.read(galleryProvider).trash, isEmpty);
    expect(
      container
          .read(galleryProvider)
          .results
          .firstWhere((e) => e.id == s1)
          .staged,
      isTrue,
    );

    // 验证过期未留存暂存图自动进回收站(非暂存图不受影响)
    final oldAt = DateTime.now()
        .subtract(const Duration(days: 20))
        .millisecondsSinceEpoch;
    final oldStaged = container
        .read(galleryProvider.notifier)
        .addResult(bytes: bytes, width: 64, height: 64, seed: 300, staged: true);
    container.read(galleryProvider.notifier).state = container
        .read(galleryProvider)
        .copyWith(
          results: [
            for (final r in container.read(galleryProvider).results)
              r.id == oldStaged.id ? r.withCreatedAt(oldAt) : r,
          ],
        );
    final purged = container.read(galleryProvider.notifier).purgeExpiredStaged();
    expect(purged, 1);
    expect(container.read(galleryProvider).trash.single.image.id, oldStaged.id);
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
  });

  testWidgets('画布右侧「替旧」一键清理衍生旧版并支持撤销', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bytes = File('assets/app_icon.png').readAsBytesSync();
    await tester.runAsync(() async {
      await container
          .read(galleryProvider.notifier)
          .addResultToGallery(
            bytes: bytes,
            width: 64,
            height: 64,
            seed: 400,
            target: container.read(gallerySaveTargetProvider),
            badge: ResultBadge.upscaled,
            inpaintFrom: 'gen0',
          );
    });
    await tester.pumpWidget(app(const GalleryPage()));
    await tester.pumpAndSettle();

    expect(find.text('替旧'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.layers_clear_outlined));
    await tester.pumpAndSettle();
    expect(container.read(galleryProvider).trash.single.image.id, 'gen0');
    expect(find.text('替旧'), findsNothing);

    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(container.read(galleryProvider).trash, isEmpty);
    expect(find.text('替旧'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
