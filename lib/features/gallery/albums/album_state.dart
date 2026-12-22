import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/store/app_stores.dart';
import '../../../core/store/ui_prefs.dart';
import '../../generate/generation_controller.dart';
import '../gallery_state.dart';
import '../models.dart';
import 'album_models.dart';
import '../../../l10n/l10n.dart';

final albumsProvider = NotifierProvider<AlbumsNotifier, AlbumsData>(
  AlbumsNotifier.new,
);

/// 记下的浏览相册 id → 实际生效的那本:空、回收站或已删除一律落回「全部相册」(null);
/// 支持「暂存」、「已保存」、「收藏」与用户相册。
String? _browseScopeOf(AlbumsData albums, String raw) {
  if (raw.isEmpty || raw == '__all__') return null;
  if (raw == stagingId || raw == savedId) return raw;
  if (raw == trashId || !albums.exists(raw)) return null;
  return raw;
}

/// 记下的保存相册 id → 实际生效的那本:空、「已保存」、「收藏」、回收站或已删除一律落回「全部相册」(null);
/// 支持「暂存」与用户相册。
String? _saveScopeOf(AlbumsData albums, String raw) {
  if (raw.isEmpty || raw == '__all__') return null;
  if (raw == stagingId) return stagingId;
  if (raw == savedId ||
      raw == favoritesId ||
      raw == trashId ||
      !albums.exists(raw)) {
    return null;
  }
  return raw;
}

/// 新图保存目标:默认「全部相册」,支持「暂存相册」与用户相册。
final gallerySaveTargetProvider = Provider<GallerySaveTarget>((ref) {
  final id = _saveScopeOf(
    ref.watch(albumsProvider),
    ref.watch(uiPrefsProvider.select((p) => p.gallerySaveAlbum)),
  );
  return switch (id) {
    null => const GallerySaveTarget.all(),
    stagingId => const GallerySaveTarget.staging(),
    _ => GallerySaveTarget.album(id),
  };
});

/// 图库页(画布与底部胶片条)当前浏览的相册范围:默认为「全部相册」。
final galleryBrowseAlbumProvider = Provider<String?>(
  (ref) => _browseScopeOf(
    ref.watch(albumsProvider),
    ref.watch(uiPrefsProvider.select((p) => p.galleryBrowseAlbum)),
  ),
);

/// 相册卡的封面:长按设过、而且还在这本里的那张;否则是最新一张。
ResultImage? albumCoverOf(
  AlbumsData albums,
  String? id,
  List<ResultImage> items,
) {
  final pinned = albums.cover(id)?.sourceImageId;
  return items.where((r) => r.id == pinned).firstOrNull ?? items.firstOrNull;
}

/// 某个浏览范围在图库页展示的图片集合:
/// - `stagingId`: 全部暂存图
/// - `savedId`: 已保存到手机相册的图
/// - `null`(全部相册): 全部非暂存图
/// - `favoritesId` / 用户相册: 该相册内的非暂存图
List<ResultImage> galleryViewImagesOf(
  AlbumsData albums,
  String? scope,
  List<ResultImage> results,
) => switch (scope) {
  stagingId => [
    for (final r in results)
      if (r.staged) r,
  ],
  savedId => [
    for (final r in results)
      if (r.saved) r,
  ],
  null => [
    for (final r in results)
      if (!r.staged) r,
  ],
  _ => [
    for (final r in results)
      if (!r.staged && albums.contains(scope, r.id)) r,
  ],
};

/// 全量结果留在 galleryProvider；这里按当前浏览相册派生图库页显示集合。
/// 用单层 Notifier 直接订阅底层状态(并缓存范围列表对象,换选中时不重建列表,
/// 供胶片条按对象缓存排布),避免多层派生 Provider 在全屏路由返回恢复订阅时
/// 触发 Riverpod 的同步刷新冲突。
final galleryViewProvider = NotifierProvider<GalleryViewNotifier, GalleryState>(
  GalleryViewNotifier.new,
);

class GalleryViewNotifier extends Notifier<GalleryState> {
  List<ResultImage>? _lastResults;
  String? _lastScope;
  AlbumsData? _lastAlbums;
  List<ResultImage> _lastImages = const [];
  bool _hasCache = false;

  @override
  GalleryState build() {
    final gallery = ref.watch(galleryProvider);
    final albums = ref.watch(albumsProvider);
    final raw = ref.watch(uiPrefsProvider.select((p) => p.galleryBrowseAlbum));
    final scope = _browseScopeOf(albums, raw);
    if (!_hasCache ||
        !identical(_lastResults, gallery.results) ||
        _lastScope != scope ||
        (scope != null &&
            scope != stagingId &&
            scope != savedId &&
            !identical(_lastAlbums, albums))) {
      _hasCache = true;
      _lastResults = gallery.results;
      _lastScope = scope;
      _lastAlbums = albums;
      _lastImages = galleryViewImagesOf(albums, scope, gallery.results);
    }
    final images = _lastImages;
    final id = images.any((r) => r.id == gallery.selectedId)
        ? gallery.selectedId
        : images.firstOrNull?.id;
    return GalleryState(results: images, selectedId: id);
  }
}

class GalleryResultPreview {
  const GalleryResultPreview(this.imageId, this.target);
  final String imageId;
  final GallerySaveTarget target;
}

/// 后台结果的轻提示；点击查看后切到目标相册并选中该图。
final gallerySavedNoticeProvider =
    NotifierProvider<GalleryResultPreviewNotifier, GalleryResultPreview?>(
      GalleryResultPreviewNotifier.new,
    );

class GalleryResultPreviewNotifier extends Notifier<GalleryResultPreview?> {
  @override
  GalleryResultPreview? build() => null;
  void show(String id, GallerySaveTarget target) =>
      state = GalleryResultPreview(id, target);
  void clear() => state = null;
}

class AlbumsNotifier extends Notifier<AlbumsData> {
  final _lastSelected = <String, String>{};
  @override
  AlbumsData build() => ref.watch(appStoresProvider).albums.data;
  Set<String> get _live => {
    for (final r in ref.read(galleryProvider).results) r.id,
  };

  Future<void> _edit(
    AlbumsData Function(AlbumsData) change, {
    bool reset = false,
  }) async {
    final store = ref.read(appStoresProvider).albums;
    await store.update(change, reset: reset);
    if (ref.mounted) state = store.data;
  }

  void _validateName(String name, {String? except}) {
    if (name.isEmpty || name.characters.length > 40) {
      throw StateError(l10nNow.albumNameInvalid);
    }
    if (name == allPhotosName ||
        name == stagingName ||
        name == savedName ||
        name == favoritesName ||
        name == trashName ||
        state.albums.any((a) => a.id != except && a.name == name)) {
      throw StateError(l10nNow.albumNameExists);
    }
  }

  void _validateGroupName(String name, {String? except}) {
    if (name.isEmpty || name.characters.length > 40) {
      throw StateError(l10nNow.albumGroupNameInvalid);
    }
    if (name == allPhotosName ||
        name == stagingName ||
        name == savedName ||
        name == favoritesName ||
        name == trashName ||
        name == l10nNow.ungroupedAlbums ||
        state.groups.any((g) => g.id != except && g.name == name)) {
      throw StateError(l10nNow.albumGroupNameExists);
    }
  }

  Future<String> create(String name, {String? groupId}) async {
    name = name.trim();
    _validateName(name);
    final id = ref.read(appStoresProvider).albums.newId();
    await _edit((d) {
      if (d.albums.any((a) => a.name == name)) {
        throw StateError(l10nNow.albumNameExists);
      }
      if (groupId != null && d.group(groupId) == null) {
        throw StateError(l10nNow.albumGroupDeleted);
      }
      return d.copyWith(
        albums: [
          GalleryAlbum(
            id: id,
            name: name,
            createdAt: DateTime.now().millisecondsSinceEpoch,
            groupId: groupId,
          ),
          ...d.albums,
        ],
      );
    });
    return id;
  }

  Future<String> createGroup(String name) async {
    name = name.trim();
    _validateGroupName(name);
    final id = 'grp_${ref.read(appStoresProvider).albums.newId()}';
    await _edit((d) {
      if (d.groups.any((g) => g.name == name)) {
        throw StateError(l10nNow.albumGroupNameExists);
      }
      return d.copyWith(
        groups: [
          AlbumGroup(
            id: id,
            name: name,
            createdAt: DateTime.now().millisecondsSinceEpoch,
          ),
          ...d.groups,
        ],
      );
    });
    return id;
  }

  Future<void> renameGroup(String id, String name) async {
    name = name.trim();
    _validateGroupName(name, except: id);
    await _edit((d) {
      if (d.group(id) == null) throw StateError(l10nNow.albumGroupDeleted);
      if (d.groups.any((g) => g.id != id && g.name == name)) {
        throw StateError(l10nNow.albumGroupNameExists);
      }
      return d.copyWith(
        groups: [
          for (final g in d.groups) g.id == id ? g.copyWith(name: name) : g,
        ],
      );
    });
  }

  Future<void> deleteGroup(String id) async {
    await _edit((d) => d.deleteGroup(id));
    if (!ref.mounted) return;
    final prefs = ref.read(uiPrefsProvider);
    if (prefs.collapsedAlbumGroups.contains(id) ||
        prefs.expandedAlbumGroups.contains(id)) {
      ref
          .read(uiPrefsProvider.notifier)
          .patch(
            (p) => p.copyWith(
              collapsedAlbumGroups: {...p.collapsedAlbumGroups}..remove(id),
              expandedAlbumGroups: {...p.expandedAlbumGroups}..remove(id),
            ),
          );
    }
  }

  Future<int> setAlbumsGroup(Set<String> albumIds, String? groupId) async {
    var changed = 0;
    await _edit((d) {
      if (groupId != null && d.group(groupId) == null) {
        throw StateError(l10nNow.albumGroupDeleted);
      }
      changed = d.albums
          .where((a) => albumIds.contains(a.id) && a.groupId != groupId)
          .length;
      return d.setAlbumsGroup(albumIds, groupId);
    });
    return changed;
  }

  Future<void> reorderGroups(List<String> order) =>
      _edit((d) => d.reorderGroups(order));

  Future<void> reorderWithGroups(
    List<String> order,
    Map<String, String?> groupByAlbum,
  ) => _edit((d) {
    var next = d;
    if (groupByAlbum.isNotEmpty) {
      final changed = d.albums.any(
        (a) =>
            groupByAlbum.containsKey(a.id) && a.groupId != groupByAlbum[a.id],
      );
      if (changed) {
        next = next.copyWith(
          albums: [
            for (final a in next.albums)
              if (groupByAlbum.containsKey(a.id))
                a.copyWith(
                  groupId: groupByAlbum[a.id],
                  clearGroup: groupByAlbum[a.id] == null,
                )
              else
                a,
          ],
        );
      }
    }
    return next.reorder(order);
  });

  Future<void> rename(String id, String name) async {
    if (id == favoritesId) {
      throw StateError(l10nNow.cantRenameFav(favoritesName));
    }
    name = name.trim();
    _validateName(name, except: id);
    await _edit((d) {
      if (!d.exists(id)) throw StateError(l10nNow.albumDeleted);
      if (d.albums.any((a) => a.id != id && a.name == name)) {
        throw StateError(l10nNow.albumNameExists);
      }
      return d.copyWith(
        albums: [
          for (final a in d.albums) a.id == id ? a.copyWith(name: name) : a,
        ],
      );
    });
  }

  Future<void> delete(String id) async {
    if (id == favoritesId) {
      throw StateError(l10nNow.cantDeleteFav(favoritesName));
    }
    final prefs = ref.read(uiPrefsProvider);
    final wasBrowse = prefs.galleryBrowseAlbum == id;
    final wasSave = prefs.gallerySaveAlbum == id;
    await _edit((d) => d.deleteAlbum(id));
    if (!ref.mounted) return;
    if (wasBrowse) browse(null, keepGeneration: true);
    if (wasSave) {
      ref
          .read(uiPrefsProvider.notifier)
          .patch((p) => p.copyWith(gallerySaveAlbum: ''));
    }
    _lastSelected.remove(id);
  }

  Future<void> reorder(List<String> order) => _edit((d) => d.reorder(order));

  /// 切换图库页浏览相册:支持 null(全部相册)、`stagingId`、`savedId`、`favoritesId` 及用户相册。
  /// [alsoSave] 为 true 时同步更新新图保存相册(不允许收藏或已保存)。
  void browse(
    String? id, {
    bool alsoSave = false,
    bool keepGeneration = false,
  }) {
    if (alsoSave && (id == favoritesId || id == savedId)) {
      throw StateError(l10nNow.cantSaveFav(state.name(id)));
    }
    if (id == trashId ||
        (id != stagingId && id != savedId && !state.exists(id))) {
      throw StateError(l10nNow.albumDeleted);
    }
    final prefs = ref.read(uiPrefsProvider);
    final old = _browseScopeOf(state, prefs.galleryBrowseAlbum);
    final pref = id ?? '';
    final sameSave = !alsoSave || prefs.gallerySaveAlbum == pref;
    if (old == id && prefs.galleryBrowseAlbum == pref && sameSave) {
      if (!keepGeneration) ref.read(generationProvider.notifier).select(null);
      return;
    }
    final all = ref.read(galleryProvider);
    final oldImages = galleryViewImagesOf(state, old, all.results);
    final selected = oldImages.any((r) => r.id == all.selectedId)
        ? all.selectedId
        : oldImages.firstOrNull?.id;
    if (selected != null) _lastSelected[old ?? ''] = selected;
    final newImages = galleryViewImagesOf(state, id, all.results);
    final inNew = selected != null && newImages.any((r) => r.id == selected);
    final candidate = inNew ? selected : _lastSelected[pref];
    final next = newImages.any((r) => r.id == candidate)
        ? candidate
        : newImages.firstOrNull?.id;
    if (!keepGeneration) ref.read(generationProvider.notifier).select(null);
    ref
        .read(uiPrefsProvider.notifier)
        .patch(
          (p) => p.copyWith(
            galleryBrowseAlbum: pref,
            gallerySaveAlbum: alsoSave ? pref : null,
          ),
        );
    ref.read(galleryProvider.notifier).select(next);
  }

  /// 设置新图保存相册(支持全部相册、暂存与用户相册,不支持收藏和已保存),同时切图库浏览到该相册。
  void setSave(String? id) {
    if (id == favoritesId || id == savedId) {
      throw StateError(l10nNow.cantSaveFav(state.name(id)));
    }
    if (id == trashId || (id != stagingId && !state.exists(id))) {
      throw StateError(l10nNow.albumDeleted);
    }
    browse(id, alsoSave: true, keepGeneration: true);
  }

  /// 长按图片「设为封面」:只记下是哪一张(key 只是编号,不另存裁剪图),
  /// 展示时按 sourceImageId 取原图。[imageId] 为 null 即取消,回到最新一张。
  Future<void> setCover(String? albumId, String? imageId) {
    if (imageId != null && !_live.contains(imageId)) {
      throw StateError(l10nNow.imageWasDeleted);
    }
    final key = ref.read(appStoresProvider).albums.newId();
    return _edit((d) {
      if (!d.exists(albumId)) throw StateError(l10nNow.albumDeleted);
      return d.withCover(
        albumId,
        imageId == null ? null : AlbumCover(key, sourceImageId: imageId),
      );
    });
  }

  Future<AlbumChange> organize(
    Set<String> images,
    Set<String> targets, {
    Set<String>? sources,
  }) async {
    final scope = _browseScopeOf(
      state,
      ref.read(uiPrefsProvider).galleryBrowseAlbum,
    );
    ({String? selectedId, bool changed}) adj = (
      selectedId: null,
      changed: false,
    );
    if (scope != null &&
        scope != stagingId &&
        scope != savedId &&
        sources != null &&
        sources.contains(scope) &&
        !targets.contains(scope)) {
      adj = ref
          .read(galleryProvider.notifier)
          .previewAdjacentOnLeaving(images, albums: state, scope: scope);
    }
    late AlbumChange change;
    await _edit((d) {
      final live = images.intersection(_live);
      final next = d.organize(live, targets, sources: sources);
      change = AlbumChange(d, next, live);
      return next;
    });
    if (!ref.mounted) return change;
    final gallery = ref.read(galleryProvider.notifier);
    if (targets.isNotEmpty) {
      gallery.markKept(images);
    }
    if (adj.changed) {
      gallery.select(adj.selectedId);
    }
    return change;
  }

  Future<void> setFavorite(String imageId, bool on) async {
    if (!_live.contains(imageId)) throw StateError(l10nNow.imageWasDeleted);
    final scope = _browseScopeOf(
      state,
      ref.read(uiPrefsProvider).galleryBrowseAlbum,
    );
    final adj = (!on && scope == favoritesId)
        ? ref
              .read(galleryProvider.notifier)
              .previewAdjacentOnLeaving({imageId}, albums: state, scope: scope)
        : (selectedId: null, changed: false);
    await _edit((d) => d.favorite({imageId}, on));
    if (!ref.mounted) return;
    final gallery = ref.read(galleryProvider.notifier);
    if (on) {
      gallery.markKept([imageId]);
    } else if (adj.changed) {
      gallery.select(adj.selectedId);
    }
  }

  Future<void> undo(AlbumChange change) => _edit((d) => change.undo(d, _live));

  /// 删图时清掉它的相册归属。相册数据读不出来(只读)时不清:内存里本来就是
  /// 空的,等读得出来那次载入会按现存图片清掉悬空的引用。
  Future<void> removeImages(Set<String> ids) async {
    if (ref.read(appStoresProvider).albums.readOnly) return;
    await _edit((d) => d.removeImages(ids));
  }

  Future<void> clearAll() async {
    await _edit((_) => AlbumsData(), reset: true);
    if (!ref.mounted) return;
    _lastSelected.clear();
    ref
        .read(uiPrefsProvider.notifier)
        .patch(
          (p) => p.copyWith(
            galleryBrowseAlbum: '',
            gallerySaveAlbum: '',
            collapsedAlbumGroups: const {},
            expandedAlbumGroups: const {},
          ),
        );
  }
}
