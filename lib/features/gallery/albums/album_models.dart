import 'package:flutter/foundation.dart' show listEquals, setEquals;
import '../../../l10n/l10n.dart';

String get allPhotosName => l10nNow.allAlbumsName;

/// 固定的「暂存」相册:设为保存相册时新图保存于此;图来自 `ResultImage.staged == true`。
const stagingId = 'staging';
String get stagingName => l10nNow.stagingAlbumName;

/// 固定的「已保存」相册:汇总已保存到手机相册的照片(`ResultImage.saved == true`)。
const savedId = 'saved';
String get savedName => l10nNow.savedAlbumName;

/// 固定的「收藏」相册:和用户相册一样记在 memberships 里,但不在 [AlbumsData.albums]
/// 列表中,不能改名或删除;封面是固定的图标。
const favoritesId = 'favorites';
String get favoritesName => l10nNow.favorites;

/// 相册墙末尾的「回收站」:不是相册,只在图库面板里当一本来浏览,
/// 图来自 `GalleryState.trash`。
const trashId = 'trash';
String get trashName => l10nNow.trashName;
bool validGalleryId(String id) => RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(id);

/// null 是明确的“仅全部作品”；stagingId 是“暂存相册”；其余为用户相册 id。
class GallerySaveTarget {
  const GallerySaveTarget.all() : albumId = null;
  const GallerySaveTarget.staging() : albumId = stagingId;
  const GallerySaveTarget.album(String id) : albumId = id;
  final String? albumId;
  bool get isStaging => albumId == stagingId;
}

class AlbumCover {
  const AlbumCover(this.key, {this.sourceImageId});
  final String key;
  final String? sourceImageId;
  Map<String, Object?> toJson() => {'key': key, 'source': sourceImageId};
  static AlbumCover? parse(Object? raw) {
    if (raw is! Map ||
        raw['key'] is! String ||
        !validGalleryId(raw['key'] as String)) {
      return null;
    }
    return AlbumCover(
      raw['key'] as String,
      sourceImageId: raw['source'] is String ? raw['source'] as String : null,
    );
  }
}

class AlbumGroup {
  const AlbumGroup({
    required this.id,
    required this.name,
    required this.createdAt,
  });
  final String id;
  final String name;
  final int createdAt;
  AlbumGroup copyWith({String? name}) =>
      AlbumGroup(id: id, name: name ?? this.name, createdAt: createdAt);
  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'createdAt': createdAt,
  };
}

class GalleryAlbum {
  const GalleryAlbum({
    required this.id,
    required this.name,
    required this.createdAt,
    this.cover,
    this.groupId,
  });
  final String id;
  final String name;
  final int createdAt;
  final AlbumCover? cover;
  final String? groupId;
  GalleryAlbum copyWith({
    String? name,
    AlbumCover? cover,
    bool clearCover = false,
    String? groupId,
    bool clearGroup = false,
  }) => GalleryAlbum(
    id: id,
    name: name ?? this.name,
    createdAt: createdAt,
    cover: clearCover ? null : (cover ?? this.cover),
    groupId: clearGroup ? null : (groupId ?? this.groupId),
  );
  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'createdAt': createdAt,
    'cover': cover?.toJson(),
    if (groupId != null) 'groupId': groupId,
  };
}

class AlbumsData {
  factory AlbumsData({
    Iterable<GalleryAlbum> albums = const [],
    Iterable<AlbumGroup> groups = const [],
    Map<String, Set<String>> memberships = const {},
    AlbumCover? allPhotosCover,
    Iterable<String> order = const [],
  }) {
    final seenGroups = <String>{};
    final groupList = <AlbumGroup>[
      for (final g in groups)
        if (seenGroups.add(g.id)) g,
    ];
    final list = [
      for (final a in albums)
        a.groupId != null && !seenGroups.contains(a.groupId)
            ? a.copyWith(clearGroup: true)
            : a,
    ];
    final seq = _sequence(list, order);
    final byId = {for (final a in list) a.id: a};
    return AlbumsData._(
      [for (final id in seq) ?byId[id]],
      groupList,
      memberships,
      allPhotosCover,
      seq,
    );
  }

  AlbumsData._(
    List<GalleryAlbum> albums,
    List<AlbumGroup> groups,
    Map<String, Set<String>> memberships,
    this.allPhotosCover,
    List<String> order,
  ) : albums = List.unmodifiable(albums),
      groups = List.unmodifiable(groups),
      order = List.unmodifiable(order),
      _albumsById = {for (final a in albums) a.id: a},
      _groupsById = {for (final g in groups) g.id: g},
      memberships = Map.unmodifiable({
        for (final e in memberships.entries)
          e.key: Set<String>.unmodifiable(e.value),
      });

  /// 用户相册,按 [order] 里的先后。
  final List<GalleryAlbum> albums;
  final Map<String, GalleryAlbum> _albumsById;

  /// 用户创建的大相册分组,按展示先后。
  final List<AlbumGroup> groups;
  final Map<String, AlbumGroup> _groupsById;

  /// 相册墙上「全部相册」之后的顺序:收藏、回收站和每本用户相册各一次。
  final List<String> order;
  final Map<String, Set<String>> memberships;
  final AlbumCover? allPhotosCover;

  /// [raw] 里认不得的、重复的丢掉;收藏缺了放最前,回收站缺了放最后;
  /// 没排过的用户相册(新建的)插在第一本用户相册前,一本都没有就跟在收藏后。
  static List<String> _sequence(
    List<GalleryAlbum> albums,
    Iterable<String> raw,
  ) {
    final own = {for (final a in albums) a.id};
    final seen = <String>{};
    final seq = [
      for (final id in raw)
        if ((id == favoritesId || id == trashId || own.contains(id)) &&
            seen.add(id))
          id,
    ];
    if (!seen.contains(favoritesId)) seq.insert(0, favoritesId);
    if (!seen.contains(trashId)) seq.add(trashId);
    final fresh = [
      for (final a in albums)
        if (!seen.contains(a.id)) a.id,
    ];
    final first = seq.indexWhere(own.contains);
    seq.insertAll(first < 0 ? seq.indexOf(favoritesId) + 1 : first, fresh);
    return seq;
  }

  GalleryAlbum? album(String? id) => id == null ? null : _albumsById[id];
  AlbumGroup? group(String? id) => id == null ? null : _groupsById[id];
  bool groupExists(String? id) => id == null || group(id) != null;
  String groupName(String? id) => group(id)?.name ?? l10nNow.ungroupedAlbums;
  List<GalleryAlbum> albumsInGroup(String? groupId) => [
    for (final a in albums)
      if (a.groupId == groupId) a,
  ];
  bool exists(String? id) =>
      id == null || id == favoritesId || _albumsById.containsKey(id);
  String name(String? id) => switch (id) {
    stagingId => stagingName,
    savedId => savedName,
    favoritesId => favoritesName,
    trashId => trashName,
    null => allPhotosName,
    _ => album(id)?.name ?? allPhotosName,
  };
  bool contains(String? albumId, String imageId) =>
      albumId == null ||
      (exists(albumId) && (memberships[imageId]?.contains(albumId) ?? false));
  bool isFavorite(String imageId) => contains(favoritesId, imageId);
  Set<String> ofImage(String imageId) => memberships[imageId] ?? const {};
  AlbumCover? cover(String? id) =>
      id == null ? allPhotosCover : album(id)?.cover;

  /// 单遍分桶:按相册 id 归拢条目(保持传入顺序),仅含有效相册与收藏。
  Map<String, List<T>> bucketByAlbum<T>(
    Iterable<T> items,
    String Function(T) idOf,
  ) {
    final buckets = <String, List<T>>{};
    for (final item in items) {
      final ids = memberships[idOf(item)];
      if (ids == null || ids.isEmpty) continue;
      for (final albumId in ids) {
        if (albumId == favoritesId || _albumsById.containsKey(albumId)) {
          (buckets[albumId] ??= []).add(item);
        }
      }
    }
    return buckets;
  }

  AlbumsData copyWith({
    Iterable<GalleryAlbum>? albums,
    Iterable<AlbumGroup>? groups,
    Map<String, Set<String>>? memberships,
    AlbumCover? allPhotosCover,
    bool clearAllCover = false,
    Iterable<String>? order,
  }) => AlbumsData(
    albums: albums ?? this.albums,
    groups: groups ?? this.groups,
    memberships: memberships ?? this.memberships,
    allPhotosCover: clearAllCover
        ? null
        : allPhotosCover ?? this.allPhotosCover,
    order: order ?? this.order,
  );

  AlbumsData withCover(String? id, AlbumCover? cover) => id == null
      ? copyWith(allPhotosCover: cover, clearAllCover: cover == null)
      : copyWith(
          albums: [
            for (final a in albums)
              a.id == id
                  ? a.copyWith(cover: cover, clearCover: cover == null)
                  : a,
          ],
        );

  AlbumsData removeImages(Set<String> ids) {
    bool removed(AlbumCover? cover) =>
        cover != null && ids.contains(cover.sourceImageId);
    // 都不在任何相册里:返回自身,存储那边就不重写
    if (!ids.any(memberships.containsKey) &&
        !removed(allPhotosCover) &&
        !albums.any((a) => removed(a.cover))) {
      return this;
    }
    return copyWith(
      memberships: {
        for (final e in memberships.entries)
          if (!ids.contains(e.key)) e.key: e.value,
      },
      albums: [
        for (final a in albums)
          removed(a.cover) ? a.copyWith(clearCover: true) : a,
      ],
      clearAllCover: removed(allPhotosCover),
    );
  }

  AlbumsData deleteAlbum(String id) => copyWith(
    albums: albums.where((a) => a.id != id),
    memberships: {
      for (final e in memberships.entries)
        if (e.value.any((v) => v != id))
          e.key: e.value.where((v) => v != id).toSet(),
    },
  );

  /// 解散大相册分组;组内相册自动退回未分组,不删相册和图片。
  AlbumsData deleteGroup(String id) => group(id) == null
      ? this
      : copyWith(groups: groups.where((g) => g.id != id));

  /// 批量将相册移入指定分组([groupId] 为 null 即移出分组)。
  AlbumsData setAlbumsGroup(Set<String> albumIds, String? groupId) {
    if (groupId != null && group(groupId) == null) {
      throw StateError(l10nNow.albumGroupDeleted);
    }
    final changed = albums.any(
      (a) => albumIds.contains(a.id) && a.groupId != groupId,
    );
    if (!changed) return this;
    return copyWith(
      albums: [
        for (final a in albums)
          albumIds.contains(a.id)
              ? a.copyWith(groupId: groupId, clearGroup: groupId == null)
              : a,
      ],
    );
  }

  /// 分组改按 [groupOrder] 排;顺序没变返回自身。
  AlbumsData reorderGroups(List<String> groupOrder) {
    final byId = {for (final g in groups) g.id: g};
    final seen = <String>{};
    final next = <AlbumGroup>[
      for (final id in groupOrder)
        if (byId.containsKey(id) && seen.add(id)) byId[id]!,
      for (final g in groups)
        if (seen.add(g.id)) g,
    ];
    if (listEquals(
      [for (final g in next) g.id],
      [for (final g in groups) g.id],
    )) {
      return this;
    }
    return copyWith(groups: next);
  }

  /// 相册墙改按 [order] 排;顺序没变返回自身。
  AlbumsData reorder(List<String> order) {
    final next = copyWith(order: order);
    return listEquals(next.order, this.order) ? this : next;
  }

  /// 收藏 / 取消收藏。
  AlbumsData favorite(Set<String> imageIds, bool on) => on
      ? organize(imageIds, {favoritesId})
      : organize(imageIds, const {}, sources: {favoritesId});

  /// sources=null 表示添加；移动仅处理属于明确来源的图片。
  AlbumsData organize(
    Set<String> imageIds,
    Set<String> targets, {
    Set<String>? sources,
  }) {
    if (targets.any((id) => !exists(id)) ||
        sources?.any((id) => !exists(id)) == true) {
      throw StateError(l10nNow.galleryGone);
    }
    if (sources != null &&
        (sources.isEmpty || sources.intersection(targets).isNotEmpty)) {
      throw StateError(l10nNow.chooseDifferentAlbums);
    }
    final next = {...memberships};
    for (final id in imageIds) {
      final old = ofImage(id);
      if (sources != null && old.intersection(sources).isEmpty) continue;
      final value = {...old}
        ..removeAll(sources ?? const {})
        ..addAll(targets);
      if (value.isEmpty) {
        next.remove(id);
      } else {
        next[id] = value;
      }
    }
    return copyWith(memberships: next);
  }

  Map<String, Object?> toJson() => {
    'v': 1,
    'albums': [for (final a in albums) a.toJson()],
    if (groups.isNotEmpty) 'groups': [for (final g in groups) g.toJson()],
    'memberships': {
      for (final e in memberships.entries) e.key: e.value.toList(),
    },
    'allPhotosCover': allPhotosCover?.toJson(),
    'order': order,
  };

  factory AlbumsData.fromJson(Object? raw) {
    if (raw is! Map ||
        raw['v'] != 1 ||
        raw['albums'] is! List ||
        raw['memberships'] is! Map) {
      throw const FormatException('图库数据格式无效');
    }
    final groups = <AlbumGroup>[];
    final groupIds = <String>{};
    if (raw['groups'] is List) {
      for (final g in raw['groups'] as List) {
        if (g is! Map ||
            g['id'] is! String ||
            g['name'] is! String ||
            !validGalleryId(g['id'] as String) ||
            g['id'] == stagingId ||
            g['id'] == savedId ||
            g['id'] == favoritesId ||
            g['id'] == trashId ||
            (g['name'] as String).trim().isEmpty ||
            !groupIds.add(g['id'] as String)) {
          continue;
        }
        groups.add(
          AlbumGroup(
            id: g['id'] as String,
            name: g['name'] as String,
            createdAt: g['createdAt'] is num
                ? (g['createdAt'] as num).toInt()
                : 0,
          ),
        );
      }
    }
    final albums = <GalleryAlbum>[];
    final ids = <String>{favoritesId};
    for (final a in raw['albums'] as List) {
      if (a is! Map ||
          a['id'] is! String ||
          a['name'] is! String ||
          !validGalleryId(a['id'] as String) ||
          a['id'] == stagingId ||
          a['id'] == savedId ||
          a['id'] == trashId ||
          (a['name'] as String).trim().isEmpty ||
          !ids.add(a['id'] as String)) {
        continue;
      }
      final gid = a['groupId'] is String && groupIds.contains(a['groupId'])
          ? a['groupId'] as String
          : null;
      albums.add(
        GalleryAlbum(
          id: a['id'] as String,
          name: a['name'] as String,
          createdAt: a['createdAt'] is num
              ? (a['createdAt'] as num).toInt()
              : 0,
          cover: AlbumCover.parse(a['cover']),
          groupId: gid,
        ),
      );
    }
    return AlbumsData(
      albums: albums,
      groups: groups,
      order: raw['order'] is List
          ? (raw['order'] as List).whereType<String>()
          : const [],
      allPhotosCover: AlbumCover.parse(raw['allPhotosCover']),
      memberships: {
        for (final e in (raw['memberships'] as Map).entries)
          if (e.key is String && e.value is List)
            e.key as String: (e.value as List)
                .whereType<String>()
                .where(ids.contains)
                .toSet(),
      },
    );
  }
}

/// 仅撤销本次变化的关系；保留此后新增加的其他归属。
class AlbumChange {
  AlbumChange(AlbumsData before, AlbumsData after, Set<String> images)
    : before = {
        for (final id in images)
          if (!setEquals(before.ofImage(id), after.ofImage(id)))
            id: before.ofImage(id),
      },
      after = {
        for (final id in images)
          if (!setEquals(before.ofImage(id), after.ofImage(id)))
            id: after.ofImage(id),
      };
  final Map<String, Set<String>> before, after;
  int get count => before.length;
  AlbumsData undo(AlbumsData current, Set<String> liveImages) {
    final next = {...current.memberships};
    for (final id in before.keys.where(liveImages.contains)) {
      final added = after[id]!.difference(before[id]!);
      final removed = before[id]!.difference(after[id]!);
      final value = {...current.ofImage(id)}
        ..removeAll(added)
        ..addAll(removed.where(current.exists));
      if (value.isEmpty) {
        next.remove(id);
      } else {
        next[id] = value;
      }
    }
    return current.copyWith(memberships: next);
  }
}
