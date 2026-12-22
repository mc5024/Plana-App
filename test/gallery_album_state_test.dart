import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/store/ui_prefs.dart';
import 'package:plana_app/features/gallery/albums/album_models.dart';
import 'package:plana_app/features/gallery/albums/album_state.dart';
import 'package:plana_app/features/gallery/gallery_state.dart';
import 'package:plana_app/features/generate/gen_queue.dart';
import 'package:plana_app/features/generate/generation_controller.dart';

final png = Uint8List.fromList([
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  0,
  0,
  0,
  0x0d,
  0x49,
  0x48,
  0x44,
  0x52,
  0,
  0,
  0,
  1,
  0,
  0,
  0,
  1,
  8,
  6,
  0,
  0,
  0,
  0x1f,
  0x15,
  0xc4,
  0x89,
  0,
  0,
  0,
  0x0d,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9c,
  0x62,
  0,
  0x01,
  0,
  0,
  0x05,
  0,
  0x01,
  0x0d,
  0x0a,
  0x2d,
  0xb4,
  0,
  0,
  0,
  0,
  0x49,
  0x45,
  0x4e,
  0x44,
  0xae,
  0x42,
  0x60,
  0x82,
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late AppStores stores;
  late ProviderContainer c;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('plana_album_state_');
    stores = await AppStores.open(rootOverride: root);
    c = ProviderContainer(
      overrides: [appStoresProvider.overrideWithValue(stores)],
    );
  });
  tearDown(() async {
    stores.flushNow();
    await stores.gallery.idle;
    await stores.albums.idle;
    c.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    for (var attempt = 0; ; attempt++) {
      try {
        if (await root.exists()) await root.delete(recursive: true);
        break;
      } on FileSystemException {
        if (attempt >= 9) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  for (final scoped in [false, true]) {
    test('${scoped ? '指定图库' : '全部作品'}删除后选相邻图片，删除其他图片不改选', () async {
      final albums = c.read(albumsProvider.notifier);
      final album = await albums.create('浏览图库');
      final other = await albums.create('其他图库');
      final gallery = c.read(galleryProvider.notifier);
      final ids = <String>[];
      for (var seed = 0; seed < 5; seed++) {
        ids.add(
          (await gallery.addResultToGallery(
            bytes: png,
            width: 1,
            height: 1,
            seed: seed,
            target: GallerySaveTarget.album(album),
          )).id,
        );
        if (scoped) {
          await gallery.addResultToGallery(
            bytes: png,
            width: 1,
            height: 1,
            seed: seed + 10,
            target: GallerySaveTarget.album(other),
          );
        }
      }
      albums.browse(scoped ? album : null);
      gallery.select(ids[2]);
      gallery.deleteResults([ids[2]]);
      expect(c.read(galleryViewProvider).selectedId, ids[1]);
      expect(c.read(galleryProvider).selectedId, ids[1]);

      // 删除左侧未选中的缩略图，不改变当前预览。
      gallery.deleteResults([ids[4]]);
      expect(c.read(galleryViewProvider).selectedId, ids[1]);

      // 最后一张没有下一张时，选最近的上一张。
      gallery.select(ids[0]);
      gallery.deleteResults([ids[0]]);
      expect(c.read(galleryViewProvider).selectedId, ids[1]);

      // 连续/批量删除跳过一起删除的项，选中结果也持久化。
      gallery.deleteResults([ids[1], ids[2]]);
      expect(c.read(galleryViewProvider).selectedId, ids[3]);
      stores.flushNow();
      await stores.gallery.idle;
      await stores.albums.idle;
      final restored = await AppStores.open(rootOverride: root);
      expect(restored.gallery.initialSelectedId, ids[3]);

      gallery.deleteResults([ids[3]]);
      expect(c.read(galleryViewProvider).results, isEmpty);
      expect(c.read(galleryViewProvider).selectedId, isNull);
      expect(c.read(galleryProvider).selectedId, isNull);
      expect(c.read(galleryProvider).results, hasLength(scoped ? 5 : 0));
      expect(c.read(galleryBrowseAlbumProvider), scoped ? album : null);
      expect(c.read(gallerySaveTargetProvider).albumId, isNull);
    });
  }

  test('批量删除跳过一并删除的相邻图片，正在入库的新图不抢回选择', () async {
    c.read(albumsProvider.notifier).browse(null);
    final gallery = c.read(galleryProvider.notifier);
    final ids = <String>[];
    for (var seed = 0; seed < 5; seed++) {
      ids.add(
        (await gallery.addResultToGallery(
          bytes: png,
          width: 1,
          height: 1,
          seed: seed,
          target: const GallerySaveTarget.all(),
        )).id,
      );
    }
    gallery.select(ids[3]);
    final pending = gallery.addResultToGallery(
      bytes: png,
      width: 1,
      height: 1,
      seed: 5,
      target: const GallerySaveTarget.all(),
    );
    gallery.deleteResults([ids[3], ids[2]]);
    expect(c.read(galleryProvider).selectedId, ids[1]);
    await pending;
    expect(c.read(galleryViewProvider).selectedId, ids[1]);
  });

  test('落盘期间改选图片，旧结果只提示；主动跟随跨相册结果直接切到目标相册并选中', () async {
    final albums = c.read(albumsProvider.notifier);
    final a = await albums.create('A'), b = await albums.create('B');
    final gallery = c.read(galleryProvider.notifier);
    final old = await gallery.addResultToGallery(
      bytes: png,
      width: 1,
      height: 1,
      seed: 1,
      target: GallerySaveTarget.album(b),
    );
    albums.browse(b);
    final pending = gallery.addResultToGallery(
      bytes: png,
      width: 1,
      height: 1,
      seed: 2,
      target: GallerySaveTarget.album(a),
    );
    gallery.select(old.id);
    final saved = await pending;
    expect(c.read(galleryBrowseAlbumProvider), b);
    expect(c.read(galleryViewProvider).selectedId, old.id);
    expect(c.read(gallerySavedNoticeProvider)?.imageId, saved.id);
    final followed = await gallery.addResultToGallery(
      bytes: png,
      width: 1,
      height: 1,
      seed: 3,
      target: GallerySaveTarget.album(a),
    );
    expect(c.read(galleryBrowseAlbumProvider), a);
    expect(c.read(galleryViewProvider).selectedId, followed.id);
  });

  test('清空期间的旧入库不会恢复已清除的图片、图库或关系', () async {
    final albums = c.read(albumsProvider.notifier);
    final a = await albums.create('A');
    albums.browse(a);
    final gallery = c.read(galleryProvider.notifier);
    final pending = gallery.addResultToGallery(
      bytes: png,
      width: 1,
      height: 1,
      seed: 1,
      target: GallerySaveTarget.album(a),
    );
    final clearing = gallery.clearAll();
    await pending;
    await clearing;
    await stores.gallery.idle;
    await stores.albums.idle;
    expect(c.read(galleryProvider).results, isEmpty);
    expect(c.read(albumsProvider).albums, isEmpty);
    expect(c.read(albumsProvider).memberships, isEmpty);
    expect(c.read(galleryBrowseAlbumProvider), isNull);
    expect(c.read(gallerySaveTargetProvider).albumId, isNull);
    await stores.prefs.write(key: '_test_barrier', value: '1');
    final back = await AppStores.open(rootOverride: root);
    expect(back.gallery.initialResults, isEmpty);
    expect(back.albums.data.albums, isEmpty);
  });

  test('新图默认保存到全部相册；设为保存相册同步切浏览且可随时选暂存或用户相册，收藏不可设为保存相册', () async {
    final albums = c.read(albumsProvider.notifier);
    expect(c.read(gallerySaveTargetProvider).albumId, isNull);
    expect(c.read(galleryBrowseAlbumProvider), isNull);
    final a = await albums.create('A'), b = await albums.create('B');
    c.read(generationProvider.notifier).select('running-preview');
    albums.setSave(a);
    expect(c.read(galleryBrowseAlbumProvider), a);
    expect(c.read(gallerySaveTargetProvider).albumId, a);
    expect(c.read(generationProvider).selectedId, 'running-preview');
    c.read(genQueueProvider.notifier).enqueue();
    albums.setSave(stagingId);
    expect(c.read(genQueueProvider).items.single.galleryTarget.albumId, a);
    expect(c.read(galleryBrowseAlbumProvider), stagingId);
    expect(c.read(gallerySaveTargetProvider).albumId, stagingId);
    albums.browse(b);
    expect(c.read(galleryBrowseAlbumProvider), b);
    expect(c.read(gallerySaveTargetProvider).albumId, stagingId);
    expect(() => albums.setSave(favoritesId), throwsStateError);
  });

  test('选暂存相册为保存目标时新图带 staged 标记，归类相册后解除暂存且重启恢复保存与浏览偏好', () async {
    final albums = c.read(albumsProvider.notifier);
    final a = await albums.create('A'), b = await albums.create('B');
    albums.setSave(stagingId);
    final staged = await c
        .read(galleryProvider.notifier)
        .addResultToGallery(
          bytes: png,
          width: 1,
          height: 1,
          seed: 42,
          target: c.read(gallerySaveTargetProvider),
          select: false,
        );
    expect(staged.staged, isTrue);
    expect(c.read(galleryViewProvider).results.single.id, staged.id);
    // 浏览其他相册时不再把暂存图硬塞到顶部双区。
    albums.browse(b);
    expect(c.read(galleryViewProvider).results, isEmpty);
    await albums.organize({staged.id}, {a, b});
    expect(c.read(galleryViewProvider).results.single.id, staged.id);
    expect(
      c
          .read(galleryProvider)
          .results
          .firstWhere((r) => r.id == staged.id)
          .staged,
      isFalse,
    );
    expect(await Directory('${root.path}/gallery/images').list().length, 1);
    await stores.prefs.write(key: '_test_barrier', value: '1');
    final back = await AppStores.open(rootOverride: root);
    final restoredPrefs = UiPrefs.fromJson(
      jsonDecode(back.prefs.get('ui_prefs')!),
    );
    expect(restoredPrefs.galleryBrowseAlbum, b);
    expect(restoredPrefs.gallerySaveAlbum, stagingId);
    expect(back.albums.data.ofImage(staged.id), {a, b});
    expect(back.gallery.initialResults.single.id, staged.id);
  });

  test('切空图库不会退回全量图片；删除正在浏览与保存的相册后回落全部相册，图片保留在全部相册', () async {
    final albums = c.read(albumsProvider.notifier);
    final a = await albums.create('A'), b = await albums.create('B');
    final image = await c
        .read(galleryProvider.notifier)
        .addResultToGallery(
          bytes: png,
          width: 1,
          height: 1,
          seed: 1,
          target: GallerySaveTarget.album(a),
        );
    albums.setSave(b);
    expect(c.read(galleryViewProvider).selected, isNull);
    await albums.delete(b);
    expect(c.read(galleryBrowseAlbumProvider), isNull);
    expect(c.read(gallerySaveTargetProvider).albumId, isNull);
    await albums.delete(a);
    final other = await c
        .read(galleryProvider.notifier)
        .addResultToGallery(
          bytes: png,
          width: 1,
          height: 1,
          seed: 2,
          target: GallerySaveTarget.album(a),
          select: false,
        );
    expect(
      c.read(galleryProvider).results.map((r) => r.id),
      containsAll([image.id, other.id]),
    );
    expect(c.read(albumsProvider).ofImage(other.id), isEmpty);
  });

  // 相册档读不出来(只读)时内存里是空的,删图没有归属可清:不该每删一张就报错,
  // 坏档也原样留着。
  test('相册数据读不出来时删图:不报「归属清理失败」,坏档不动', () async {
    final broken = await Directory.systemTemp.createTemp('plana_album_ro_');
    final file = File('${broken.path}/gallery/albums.json');
    await file.parent.create(recursive: true);
    await file.writeAsString('broken');
    final ro = await AppStores.open(rootOverride: broken);
    expect(ro.albums.readOnly, isTrue);
    final rc = ProviderContainer(
      overrides: [appStoresProvider.overrideWithValue(ro)],
    );
    addTearDown(() async {
      ro.flushNow();
      await ro.gallery.idle;
      rc.dispose();
      try {
        await broken.delete(recursive: true);
      } catch (_) {}
    });
    final gallery = rc.read(galleryProvider.notifier);
    final r = await gallery.addResultToGallery(
      bytes: png,
      width: 1,
      height: 1,
      seed: 1,
      target: const GallerySaveTarget.all(),
    );
    gallery.deleteResults([r.id]);
    await ro.albums.idle;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(rc.read(genNoticeProvider), isNull);
    expect(await file.readAsString(), 'broken');
  });

  test('已保存相册只汇总已保存到手机的照片，可浏览不可设为保存相册，且重启可恢复浏览偏好', () async {
    final albums = c.read(albumsProvider.notifier);
    final gallery = c.read(galleryProvider.notifier);
    final r1 = await gallery.addResultToGallery(
      bytes: png,
      width: 1,
      height: 1,
      seed: 11,
      target: const GallerySaveTarget.all(),
    );
    final r2 = await gallery.addResultToGallery(
      bytes: png,
      width: 1,
      height: 1,
      seed: 12,
      target: const GallerySaveTarget.staging(),
    );
    await gallery.addResultToGallery(
      bytes: png,
      width: 1,
      height: 1,
      seed: 13,
      target: const GallerySaveTarget.all(),
    );

    expect(() => albums.setSave(savedId), throwsStateError);
    expect(() => albums.browse(savedId, alsoSave: true), throwsStateError);

    albums.browse(savedId);
    expect(c.read(galleryBrowseAlbumProvider), savedId);
    expect(c.read(gallerySaveTargetProvider).albumId, isNull);
    expect(c.read(galleryViewProvider).results, isEmpty);

    gallery.markSaved([r1.id, r2.id]);
    expect(
      c.read(galleryViewProvider).results.map((r) => r.id).toSet(),
      {r1.id, r2.id},
    );

    // 取消暂存不影响已在「已保存」视图中的照片。
    gallery.markKept([r2.id]);
    expect(
      c.read(galleryViewProvider).results.map((r) => r.id).toSet(),
      {r1.id, r2.id},
    );

    await stores.prefs.write(key: '_test_barrier', value: '1');
    final back = await AppStores.open(rootOverride: root);
    final restoredPrefs = UiPrefs.fromJson(
      jsonDecode(back.prefs.get('ui_prefs')!),
    );
    expect(restoredPrefs.galleryBrowseAlbum, savedId);
  });
}
