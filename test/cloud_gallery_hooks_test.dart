import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/store/storage_settings.dart';
import 'package:plana_app/features/gallery/gallery_state.dart';
import 'package:plana_app/features/gallery/gallery_store.dart';
import 'package:plana_app/features/gallery/models.dart';

/// 记下图库通知了什么;本机没原图的 id 从 [cloud] 里给。
class _Remote extends GalleryRemote {
  final cloud = <String, Uint8List>{};
  final purgedIds = <String>[];
  final forgottenIds = <String>[];
  var clears = 0;
  var fetches = 0;
  var thumbFetches = 0;

  @override
  bool has(String id) => cloud.containsKey(id);
  @override
  String? sha256Of(String id) => null;
  @override
  int? sizeOf(String id) => cloud[id]?.length;
  @override
  Future<Uint8List?> fetch(String id) async {
    fetches++;
    return cloud[id];
  }

  @override
  Future<Uint8List?> fetchThumb(String id) async {
    thumbFetches++;
    return cloud[id];
  }

  @override
  void purged(List<String> ids) => purgedIds.addAll(ids);
  @override
  void forgotten(List<String> ids) => forgottenIds.addAll(ids);
  @override
  void cleared() => clears++;
}

Uint8List _png(int seed, {int width = 2, int height = 2}) {
  final image = img.Image(width: width, height: height);
  image.setPixelRgb(0, 0, seed & 0xff, 1, 7);
  return img.encodePng(image);
}

Directory _tempRoot(String name) {
  final root = Directory.systemTemp.createTempSync(name);
  addTearDown(() async {
    for (var i = 0; i < 10; i++) {
      try {
        root.deleteSync(recursive: true);
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });
  return root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<(ProviderContainer, AppStores, _Remote)> open(String name) async {
    final stores = await AppStores.open(rootOverride: _tempRoot(name));
    final remote = _Remote();
    stores.gallery.remote = remote;
    final c = ProviderContainer(
      overrides: [appStoresProvider.overrideWithValue(stores)],
    );
    addTearDown(c.dispose);
    return (c, stores, remote);
  }

  test('云端拉回的记录按生成时刻插进列表,缩略图落盘,原图走云端', () async {
    final (c, stores, remote) = await open('cg_hooks_restore');
    final g = c.read(galleryProvider.notifier);
    g.addResult(bytes: _png(1), width: 2, height: 2, seed: 1);
    await stores.gallery.idle;
    final newest = c.read(galleryProvider).results.single;

    final thumb = _png(9);
    final ids = await g.addFromCloud([
      (
        image: const ResultImage(
          id: '',
          width: 2,
          height: 2,
          seed: 7,
          createdAt: 1000,
        ),
        files: (thumb: thumb, thumbJpeg: false, input: null),
      ),
    ]);
    expect(ids, hasLength(1));
    final results = c.read(galleryProvider).results;
    expect(results.map((r) => r.id), [newest.id, ids.single]);
    expect(results.last.seed, 7);
    expect(c.read(galleryProvider).selectedId, newest.id, reason: '不抢选中');
    expect((await stores.gallery.readThumbFile(ids.single))!.bytes, thumb);

    remote.cloud[ids.single] = _png(2);
    expect(await stores.gallery.readImage(ids.single), _png(2));
    expect(await stores.gallery.readImage(ids.single, remote: false), isNull);
  });

  test('彻底删除通知云端;移进回收站不通知', () async {
    final (c, stores, remote) = await open('cg_hooks_purge');
    final g = c.read(galleryProvider.notifier);
    final r = g.addResult(bytes: _png(1), width: 2, height: 2, seed: 1);
    await stores.gallery.idle;
    g.deleteResults([r.id]);
    expect(remote.purgedIds, isEmpty);
    g.purgeTrash([r.id]);
    expect(remote.purgedIds, [r.id]);
  });

  test('图库上限裁剪只让云端「忘掉」;清空图库通知云端重拉', () async {
    final (c, stores, remote) = await open('cg_hooks_cap');
    final g = c.read(galleryProvider.notifier);
    final first = g.addResult(bytes: _png(1), width: 2, height: 2, seed: 1);
    g.addResult(bytes: _png(2), width: 2, height: 2, seed: 2);
    await stores.gallery.idle;
    await c.read(storageSettingsProvider.future);
    await c
        .read(storageSettingsProvider.notifier)
        .patch((s) => s.copyWith(galleryCap: 1));
    g.enforceCap();
    expect(remote.forgottenIds, [first.id]);
    expect(remote.purgedIds, isEmpty, reason: '裁剪不删云端');

    await g.clearAll();
    expect(remote.clears, 1);
    expect(remote.purgedIds, isEmpty, reason: '清空图库不删云端');
  });

  test('云端没了、本机也没原图的直接拿掉,不进回收站', () async {
    final (c, stores, _) = await open('cg_hooks_vanish');
    final g = c.read(galleryProvider.notifier);
    final a = g.addResult(bytes: _png(1), width: 2, height: 2, seed: 1);
    final b = g.addResult(bytes: _png(2), width: 2, height: 2, seed: 2);
    await stores.gallery.idle;
    g.removeVanished([a.id]);
    final s = c.read(galleryProvider);
    expect(s.results.map((r) => r.id), [b.id]);
    expect(s.trash, isEmpty);
  });

  test('云端还在连时,读只在云端的图先等它连上,不当成没有', () async {
    final stores = await AppStores.open(
      rootOverride: _tempRoot('cg_hooks_ready'),
    );
    final gallery = stores.gallery;
    final connecting = Completer<void>();
    gallery.remoteReady = connecting.future;
    final image = gallery.readImage('gen7');
    final thumb = gallery.readThumb('gen7');
    var done = false;
    unawaited(Future.wait([image, thumb]).then((_) => done = true));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(done, isFalse, reason: '连上之前不能先答「没有」');

    final remote = _Remote()..cloud['gen7'] = _png(7);
    gallery.remote = remote;
    connecting.complete();
    expect(await image, _png(7));
    expect(await thumb, _png(7));
    expect(remote.thumbFetches, 1, reason: '缩略图拉缩略图,不拉原图');

    // 只看本机的(扫全库算哈希那种)不等
    gallery.remoteReady = Completer<void>().future;
    expect(await gallery.readImage('gen7', remote: false), isNull);
    gallery.remoteReady = null;
  });

  test('本机原图 id 一次列出来;只在云端的不算', () async {
    final (c, stores, _) = await open('cg_hooks_local_ids');
    final g = c.read(galleryProvider.notifier);
    final local = g.addResult(bytes: _png(1), width: 2, height: 2, seed: 1);
    final ids = await g.addFromCloud([
      (
        image: const ResultImage(id: '', width: 2, height: 2, seed: 7),
        files: (thumb: _png(9), thumbJpeg: false, input: null),
      ),
    ]);
    await stores.gallery.idle;
    final got = await stores.gallery.localOriginalIds();
    expect(got, contains(local.id));
    expect(got, isNot(contains(ids.single)));
  });

  test('原图只在云端:等比缩略图直接用,旧版方形裁切的才拉原图重做', () async {
    final (c, stores, remote) = await open('cg_hooks_legacy_thumb');
    final g = c.read(galleryProvider.notifier);
    final legacy = _png(3, width: 256, height: 256);
    final ids = await g.addFromCloud([
      (
        image: const ResultImage(id: '', width: 300, height: 600, seed: 7),
        files: (thumb: legacy, thumbJpeg: false, input: null),
      ),
    ]);
    final id = ids.single;
    await stores.gallery.idle;
    remote.cloud[id] = _png(4, width: 300, height: 600);

    // 不知道尺寸(或本来就是方图)时照旧用盘上那张,不去拉原图
    expect(await stores.gallery.readThumb(id), legacy);
    expect(remote.fetches, 0);

    // 方形缩略图配竖图:构图被裁过,拉原图重做一张并落盘
    final fresh = await stores.gallery.readThumb(id, width: 300, height: 600);
    expect(fresh, isNot(legacy));
    expect(remote.fetches, 1);
    for (var i = 0; i < 50; i++) {
      final f = await stores.gallery.readThumbFile(id);
      if (f != null && f.bytes.length == fresh!.length) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(await stores.gallery.readThumb(id, width: 300, height: 600), fresh);
    expect(remote.fetches, 1, reason: '重做过的落了盘,下次不再拉');
  });
}
