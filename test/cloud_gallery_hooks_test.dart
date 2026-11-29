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

  @override
  bool has(String id) => cloud.containsKey(id);
  @override
  String? sha256Of(String id) => null;
  @override
  int? sizeOf(String id) => cloud[id]?.length;
  @override
  Future<Uint8List?> fetch(String id) async => cloud[id];
  @override
  Future<Uint8List?> fetchThumb(String id) async => cloud[id];
  @override
  void purged(List<String> ids) => purgedIds.addAll(ids);
  @override
  void forgotten(List<String> ids) => forgottenIds.addAll(ids);
  @override
  void cleared() => clears++;
}

Uint8List _png(int seed) {
  final image = img.Image(width: 2, height: 2);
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
}
