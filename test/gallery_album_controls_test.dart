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
import 'package:plana_app/features/import/import_panel.dart';
import 'package:plana_app/features/shell/shell_state.dart';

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
    // 默认浏览与保存目标都是全部相册。
    expect(container.read(gallerySaveTargetProvider).albumId, isNull);
    expect(container.read(galleryBrowseAlbumProvider), isNull);
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results,
      hasLength(3),
    );

    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    expect(find.text('旅行'), findsOneWidget);
    await tester.longPress(find.text('旅行'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('设为保存相册'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), albumId);
    expect(container.read(gallerySaveTargetProvider).albumId, albumId);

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
    expect(find.text('保存到 旅行'), findsOneWidget);
    await tester.tap(find.text('保存到 旅行'));
    await tester.pumpAndSettle();
    expect(find.text('保存到'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
    // 「全部相册」在前,「暂存」紧随其后,收藏与已保存不可作为保存相册。
    final cards = tester
        .widgetList<GalleryStackCard>(find.byType(GalleryStackCard))
        .map((c) => c.group.label)
        .toList();
    expect(cards.take(2).toList(), ['全部相册', '暂存']);
    expect(
      find.byKey(const ValueKey('save-album-choice-$favoritesId')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('save-album-choice-$savedId')),
      findsNothing,
    );
    await tester.tap(find.byKey(const ValueKey('save-album-choice-all')));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), isNull);
    expect(container.read(gallerySaveTargetProvider).albumId, isNull);
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results,
      hasLength(3),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('长按相册卡只弹选项不放大预览，支持设保存相册、改名和删除', (tester) async {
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
    expect(find.text('设为浏览相册'), findsNothing);

    Future<void> longPress(String name) async {
      await tester.longPress(find.text(name));
      await tester.pumpAndSettle();
    }

    // 长按相册卡不再放大预览图卡片,只弹操作菜单。
    await longPress('旅行');
    expect(find.byKey(const ValueKey('lift-frame')), findsNothing);
    expect(find.text('设为保存相册'), findsOneWidget);
    expect(find.text('设为浏览相册'), findsNothing);
    expect(find.text('重命名'), findsOneWidget);
    expect(find.text('删除相册'), findsOneWidget);
    await tester.tap(find.text('设为保存相册'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), albumId);
    expect(container.read(gallerySaveTargetProvider).albumId, albumId);
    await longPress('旅行');
    expect(find.text('设为保存相册'), findsNothing);
    await tester.tapAt(const Offset(8, 8)); // 点遮罩收起菜单
    await tester.pumpAndSettle();

    // 全部相册只有设为保存相册,没有改名和删除。
    await longPress('全部相册');
    expect(find.byKey(const ValueKey('lift-frame')), findsNothing);
    expect(find.text('重命名'), findsNothing);
    expect(find.text('删除相册'), findsNothing);
    await tester.tap(find.text('设为保存相册'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), isNull);
    expect(container.read(gallerySaveTargetProvider).albumId, isNull);

    // 收藏不可长按设为保存相册；暂存可以长按设为保存相册。
    expect(
      tester.widget<QuickFixedRow>(find.byType(QuickFixedRow)).onLongPressFavorites,
      isNull,
    );

    await longPress('暂存');
    await tester.tap(find.text('设为保存相册'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), stagingId);
    expect(container.read(gallerySaveTargetProvider).albumId, stagingId);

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

  testWidgets('空相册页的「选择相册」切换浏览相册，不改保存相册', (tester) async {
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
    expect(find.text('选择相册'), findsOneWidget);
    expect(find.text('查看回收站'), findsNothing);
    expect(find.text('从全部作品添加'), findsNothing);
    expect(find.text('将新图保存到这里'), findsNothing);
    expect(find.byType(FilmStrip), findsNothing);

    // 有回收站内容时附带「查看回收站」入口。
    container.read(galleryProvider.notifier).deleteResults(['gen0']);
    await tester.pumpAndSettle();
    expect(find.text('查看回收站'), findsOneWidget);
    container.read(galleryProvider.notifier).restoreTrash(['gen0']);
    await tester.pumpAndSettle();
    expect(find.text('查看回收站'), findsNothing);

    await tester.tap(find.text('选择相册'));
    await tester.pumpAndSettle();
    // 打开「选择相册」面板,包含全部相册、暂存、已保存、收藏与用户相册。
    expect(find.byType(GalleryStackCard), findsNWidgets(6));
    expect(
      find.byKey(const ValueKey('browse-album-choice-$stagingId')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('browse-album-choice-$savedId')),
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
    expect(container.read(gallerySaveTargetProvider).albumId, isNull);
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results.single.id,
      'gen1',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('保存相册胶囊在画布左下角，字加粗，种子不再显示', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(app(const GalleryPage()));
    await tester.pumpAndSettle();
    final label = find.text('保存到 全部相册');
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

  testWidgets('胶片条上滑固定为收藏，无双区分隔条，且收藏暂存图会自动解除暂存态', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bytes = File('assets/app_icon.png').readAsBytesSync();
    final albums = container.read(albumsProvider.notifier);
    albums.setSave(albumId);
    await tester.pumpWidget(app(const GalleryPage()));
    await tester.pumpAndSettle();

    // 画布左下角展示「保存到 旅行」，普通图片上滑中间落点为收藏。
    expect(find.text('保存到 旅行'), findsOneWidget);
    expect(find.byKey(const ValueKey('film-strip-divider')), findsNothing);
    final favDrag = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('r:gen1'))),
    );
    await favDrag.moveBy(const Offset(0, -40));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('拖到这里收藏'), findsOneWidget);
    await favDrag.moveTo(tester.getCenter(find.text('拖到这里收藏')));
    await tester.pump();
    expect(find.text('松手收藏'), findsOneWidget);
    await favDrag.up();
    for (
      var i = 0;
      i < 50 && !container.read(albumsProvider).isFavorite('gen1');
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(container.read(albumsProvider).isFavorite('gen1'), isTrue);

    // 切到暂存相册作为保存相册后，新生成的暂存图上滑中间落点同样固定为「收藏」，松手后加入收藏并解除暂存。
    albums.setSave(stagingId);
    late String stagedId;
    await tester.runAsync(() async {
      final r = await container
          .read(galleryProvider.notifier)
          .addResultToGallery(
            bytes: bytes,
            width: 64,
            height: 64,
            seed: 9,
            target: container.read(gallerySaveTargetProvider),
          );
      stagedId = r.id;
    });
    await tester.pumpAndSettle();
    expect(find.text('保存到 暂存'), findsOneWidget);
    expect(find.byKey(const ValueKey('film-strip-divider')), findsNothing);

    final stagedDrag = await tester.startGesture(
      tester.getCenter(find.byKey(ValueKey('r:$stagedId'))),
    );
    await stagedDrag.moveBy(const Offset(0, -40));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('拖到这里收藏'), findsOneWidget);
    await stagedDrag.moveTo(tester.getCenter(find.text('拖到这里收藏')));
    await tester.pump();
    expect(find.text('松手收藏'), findsOneWidget);
    await stagedDrag.up();
    for (
      var i = 0;
      i < 50 && !container.read(albumsProvider).isFavorite(stagedId);
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(container.read(albumsProvider).isFavorite(stagedId), isTrue);
    expect(
      container
          .read(galleryProvider)
          .results
          .firstWhere((e) => e.id == stagedId)
          .staged,
      isFalse,
    );
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('打开相册不立即切库；点选相册内图片直接切换到该浏览相册并更新胶片条', (tester) async {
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

    // 仅打开「旅行」网格不切换浏览相册；点选 gen1 后直接切到「旅行」且无临时预览关闭条。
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
    expect(container.read(galleryBrowseAlbumProvider), albumId);
    expect(container.read(galleryViewProvider).selectedId, 'gen1');
    expect(find.byIcon(Icons.close), findsNothing);
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results.single.id,
      'gen1',
    );

    // 回到首页再结束:面板会记住关闭时停在哪一页。
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('收藏可设为浏览相册；在收藏里点图直接切到收藏并同步胶片条', (tester) async {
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
    // 收藏可以作为浏览相册,不能作为保存相册。
    albums.browse(favoritesId);
    expect(container.read(galleryBrowseAlbumProvider), favoritesId);
    expect(container.read(gallerySaveTargetProvider).albumId, isNull);
    expect(() => albums.setSave(favoritesId), throwsStateError);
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

    // 在收藏里点选 gen2:直接切换到收藏浏览相册并选中 gen2,不展示临时预览条。
    await tester.tap(thumb('gen2'));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), favoritesId);
    expect(container.read(galleryViewProvider).selectedId, 'gen2');
    expect(find.byIcon(Icons.close), findsNothing);
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results.map((e) => e.id),
      containsAll(['gen1', 'gen2']),
    );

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
    // 固定快捷条「收藏」不可设为保存相册,也不能改名/删除,不提供长按菜单。
    expect(tester.widget<InkWell>(pill('收藏')).onLongPress, isNull);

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
                onPressed: () => showGallerySaveAlbumPicker(context),
                child: const Text('保存目标'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.text('保存目标'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('save-album-choice-all')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('save-album-choice-$stagingId')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('save-album-choice-$favoritesId')),
      findsNothing,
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
    expect(container.read(gallerySaveTargetProvider).albumId, isNull);
    expect(container.read(galleryBrowseAlbumProvider), isNull);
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
                onPressed: () => showGallerySaveAlbumPicker(context),
                child: const Text('保存目标'),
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

    // 回到主界面测「保存到」弹层按分组分段展示
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存目标'));
    await tester.pumpAndSettle();
    expect(find.text('角色合集'), findsOneWidget);
    expect(find.text('未分组'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('旅行')).dy,
      lessThan(tester.getTopLeft(find.text('表情包')).dy),
    );
    await tester.tap(find.byKey(ValueKey('save-album-choice-$other')));
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), other);
    expect(container.read(gallerySaveTargetProvider).albumId, other);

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

  testWidgets('方案 A 分组卷轴/展开切换、新建相册不失焦选分组、浮动多选栏与快筛页按钮尺寸', (tester) async {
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

  testWidgets('暂存相册设为保存目标、胶片条联动、全屏快筛与过期自动进回收站', (tester) async {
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

    // 默认保存目标为全部相册；主动切为暂存相册后，新生成的 2 张图自动带 staged 标记并展示在底部胶片条。
    expect(container.read(gallerySaveTargetProvider).albumId, isNull);
    container.read(albumsProvider.notifier).setSave(stagingId);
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
    expect(find.text('保存到 暂存'), findsOneWidget);
    expect(find.byKey(const ValueKey('film-strip-divider')), findsNothing);
    expect(
      tester
          .widget<FilmStrip>(find.byType(FilmStrip))
          .results
          .map((e) => e.id)
          .toList(),
      [s2, s1],
    );

    // 进相册首页看到「暂存」与「已保存」并排入口，暂存有图时以「快筛」按钮替代张数显示。
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    final stagingRow = find.byType(StagingSavedRow);
    expect(stagingRow, findsOneWidget);
    expect(
      tester.widget<AllPhotosHeroCard>(find.byType(AllPhotosHeroCard)).count,
      3,
    );
    expect(find.text('暂存'), findsOneWidget);
    expect(find.text('已保存'), findsOneWidget);
    expect(
      find.descendant(of: stagingRow, matching: find.text('2 张')),
      findsNothing,
    );
    final cullBtn = find.descendant(
      of: stagingRow,
      matching: find.byTooltip('快筛'),
    );
    expect(cullBtn, findsOneWidget);
    expect(
      find.descendant(of: stagingRow, matching: find.text('快筛')),
      findsNothing,
    );
    expect(tester.getSize(cullBtn), const Size(34, 34));
    await tester.tap(cullBtn);
    await tester.pumpAndSettle();
    expect(find.byType(GalleryCullPage), findsOneWidget);

    // 快筛页第 1 张(s2)点存入全部相册,第 2 张(s1)点丢弃
    await tester.tap(find.text('存入'));
    await tester.pumpAndSettle();
    expect(
      container
          .read(galleryProvider)
          .results
          .firstWhere((e) => e.id == s2)
          .staged,
      isFalse,
    );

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
        .addResult(
          bytes: bytes,
          width: 64,
          height: 64,
          seed: 300,
          staged: true,
        );
    container.read(galleryProvider.notifier).state = container
        .read(galleryProvider)
        .copyWith(
          results: [
            for (final r in container.read(galleryProvider).results)
              r.id == oldStaged.id ? r.withCreatedAt(oldAt) : r,
          ],
        );
    final purged = container
        .read(galleryProvider.notifier)
        .purgeExpiredStaged();
    expect(purged, 1);
    expect(container.read(galleryProvider).trash.single.image.id, oldStaged.id);
    // 关掉快筛页回到相册首页收尾，不污染后续测试。
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
  });

  testWidgets('画布右侧操作轨不再展示替旧按钮', (tester) async {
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

    expect(find.byIcon(Icons.layers_clear_outlined), findsNothing);
    expect(find.text('2x'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('暂存相册记住关闭前所在页面，从图库主页重新进入时直接恢复', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bytes = File('assets/app_icon.png').readAsBytesSync();
    late String stagedId;
    await tester.runAsync(() async {
      stagedId = (await container
          .read(galleryProvider.notifier)
          .addResultToGallery(
            bytes: bytes,
            width: 64,
            height: 64,
            seed: 501,
            target: const GallerySaveTarget.staging(),
          ))
          .id;
    });
    await tester.pumpWidget(app(const GalleryPage()));
    await tester.pumpAndSettle();

    Finder openGridBtn() => find.descendant(
      of: find.byType(FilmStrip),
      matching: find.byKey(const ValueKey('film-strip-albums-btn')),
    );
    Finder thumb(String id) => find.descendant(
      of: find.byType(CustomScrollView),
      matching: find.byWidgetPredicate(
        (w) => w is ResultThumb && w.result.id == id,
      ),
    );

    await tester.tap(openGridBtn());
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(StagingSavedRow),
        matching: find.text('暂存'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('回到相册'), findsOneWidget);
    expect(thumb(stagedId), findsOneWidget);

    // 点图回填画布并返回图库主页
    await tester.tap(thumb(stagedId));
    await tester.pumpAndSettle();
    expect(find.byTooltip('回到相册'), findsNothing);
    expect(container.read(galleryBrowseAlbumProvider), stagingId);
    expect(container.read(galleryViewProvider).selectedId, stagedId);

    // 再次从胶片条进入图库网格，直接回到暂存而非相册首页
    await tester.tap(openGridBtn());
    await tester.pumpAndSettle();
    expect(find.byTooltip('回到相册'), findsOneWidget);
    expect(find.byType(StagingSavedRow), findsNothing);
    expect(thumb(stagedId), findsOneWidget);

    // 手动退回相册首页再关闭，下次进入落在相册首页
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();
    expect(find.byType(StagingSavedRow), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    await tester.tap(openGridBtn());
    await tester.pumpAndSettle();
    expect(find.byType(StagingSavedRow), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('任意打开的相册右下角显示「返回图库」按钮，可直返图库且多选与挑图模式隐藏', (tester) async {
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
            seed: 502,
            target: const GallerySaveTarget.staging(),
          );
    });
    await tester.pumpWidget(
      app(
        Column(
          children: [
            Builder(
              builder: (context) => TextButton(
                onPressed: () => showGalleryPicker(context, max: 1),
                child: const Text('挑图'),
              ),
            ),
            const Expanded(child: GalleryPage()),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    final backToGallery = find.byKey(const ValueKey('back-to-gallery-btn'));
    Finder openGridBtn() => find.descendant(
      of: find.byType(FilmStrip),
      matching: find.byKey(const ValueKey('film-strip-albums-btn')),
    );

    // 相册首页不展示「返回图库」
    await tester.tap(openGridBtn());
    await tester.pumpAndSettle();
    expect(backToGallery, findsNothing);

    // 打开自定义相册「旅行」:右下角出现「返回图库」
    await tester.tap(find.text('旅行'));
    await tester.pumpAndSettle();
    expect(backToGallery, findsOneWidget);
    expect(find.text('返回图库'), findsOneWidget);
    final rect = tester.getRect(backToGallery);
    expect(rect.right, closeTo(369 - 18, 1));
    expect(rect.bottom, closeTo(821 - 36, 1));

    // 进多选时让位给浮动多选栏，退出多选后恢复
    await tester.tap(find.text('多选'));
    await tester.pumpAndSettle();
    expect(backToGallery, findsNothing);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(backToGallery, findsOneWidget);

    // 点击「返回图库」直接回到图库主页(不经相册首页、不改当前浏览相册)
    await tester.tap(backToGallery);
    await tester.pumpAndSettle();
    expect(backToGallery, findsNothing);
    expect(find.byType(StagingSavedRow), findsNothing);
    expect(container.read(galleryBrowseAlbumProvider), stagingId);

    // 再次进入图库网格仍记住停在「旅行」
    await tester.tap(openGridBtn());
    await tester.pumpAndSettle();
    expect(find.byTooltip('回到相册'), findsOneWidget);
    expect(backToGallery, findsOneWidget);

    // 回到相册首页，再测暂存与回收站内也显示「返回图库」
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();
    expect(backToGallery, findsNothing);

    await tester.tap(
      find.descendant(
        of: find.byType(StagingSavedRow),
        matching: find.text('暂存'),
      ),
    );
    await tester.pumpAndSettle();
    expect(backToGallery, findsOneWidget);
    await tester.tap(backToGallery);
    await tester.pumpAndSettle();
    expect(backToGallery, findsNothing);

    // 重新进入恢复在暂存相册，退回相册首页后测试回收站
    await tester.tap(openGridBtn());
    await tester.pumpAndSettle();
    expect(backToGallery, findsOneWidget);
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('回收站'));
    await tester.pumpAndSettle();
    expect(backToGallery, findsOneWidget);
    await tester.tap(backToGallery);
    await tester.pumpAndSettle();
    expect(backToGallery, findsNothing);

    // 挑图模式进入相册后不显示「返回图库」
    await tester.tap(find.text('挑图'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('旅行'));
    await tester.pumpAndSettle();
    expect(backToGallery, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('相册内长按导入后返回留在原相册页，确认导入后才关闭相册页切回创作页', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    container.read(shellIndexProvider.notifier).select(kTabGallery);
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

    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('旅行'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('回到相册'), findsOneWidget);

    Future<void> waitUntil(bool Function() done) async {
      for (var i = 0; i < 60 && !done(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
    }

    Future<void> openImportOf(String id) async {
      await tester.longPress(
        find.byWidgetPredicate((w) => w is MetaData && w.metaData == id),
      );
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await tester.tap(find.text('导入'));
      await tester.pump();
      await waitUntil(() => find.text('图生图').evaluate().isNotEmpty);
      expect(find.byType(ImportImagePanel), findsOneWidget);
    }

    // 点关闭按钮返回：留在「旅行」相册页，不退回图库主页。
    await openImportOf('gen1');
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.byType(ImportImagePanel), findsNothing);
    expect(find.byTooltip('回到相册'), findsOneWidget);
    expect(find.text('旅行'), findsOneWidget);
    expect(find.byType(StagingSavedRow), findsNothing);

    // 系统返回键返回：同样留在「旅行」相册页。
    await openImportOf('gen1');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ImportImagePanel), findsNothing);
    expect(find.byTooltip('回到相册'), findsOneWidget);
    expect(find.text('旅行'), findsOneWidget);

    // 实际执行导入/用作：切回创作页并关闭相册页。
    await openImportOf('gen1');
    await tester.tap(find.text('图生图'));
    await tester.pump();
    await waitUntil(() => find.byType(ImportImagePanel).evaluate().isEmpty);
    expect(find.byType(ImportImagePanel), findsNothing);
    expect(find.byTooltip('回到相册'), findsNothing);
    expect(container.read(shellIndexProvider), kTabCreate);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();

    // 重新进入并退回相册首页收尾，不污染后续测试的记忆位置。
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('相册首页并排展示「暂存」与「已保存」，「已保存」只包含已保存到手机的照片', (tester) async {
    tester.view.physicalSize = const Size(369, 821);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    container.read(galleryProvider.notifier).markSaved(['gen0']);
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

    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    final row = find.byType(StagingSavedRow);
    expect(row, findsOneWidget);
    final stagingText = find.descendant(of: row, matching: find.text('暂存'));
    final savedText = find.descendant(of: row, matching: find.text('已保存'));
    expect(stagingText, findsOneWidget);
    expect(savedText, findsOneWidget);
    expect(
      tester.getCenter(stagingText).dy,
      moreOrLessEquals(tester.getCenter(savedText).dy),
    );
    expect(
      tester.getCenter(stagingText).dx,
      lessThan(tester.getCenter(savedText).dx),
    );
    expect(
      tester.widget<StagingSavedRow>(row).savedCount,
      1,
    );

    // 点「已保存」进入后只看到已保存到手机的 gen0。
    await tester.tap(savedText);
    await tester.pumpAndSettle();
    expect(find.byTooltip('回到相册'), findsOneWidget);
    final thumbs = find.descendant(
      of: find.byType(CustomScrollView),
      matching: find.byType(ResultThumb),
    );
    expect(thumbs, findsOneWidget);
    expect(tester.widget<ResultThumb>(thumbs).result.id, 'gen0');

    // 点图回填画布后，图库浏览相册切到「已保存」，胶片条也只有 gen0。
    await tester.tap(thumbs);
    await tester.pumpAndSettle();
    expect(container.read(galleryBrowseAlbumProvider), savedId);
    expect(
      tester.widget<FilmStrip>(find.byType(FilmStrip)).results.single.id,
      'gen0',
    );

    // 退回相册首页收尾。
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('回到相册'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
