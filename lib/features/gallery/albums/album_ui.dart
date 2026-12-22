import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/store/app_stores.dart';
import '../../../core/store/ui_prefs.dart';
import '../../../core/theme/app_skin.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/util/friendly_error.dart';
import '../../generate/widgets/common.dart' show hintSnack;
import '../gallery_state.dart';
import '../models.dart';
import '../widgets/stack_card.dart';
import 'album_models.dart';
import 'album_state.dart';
import '../../../l10n/l10n.dart';

String _albumErrorMessage(Object error) =>
    error is StateError ? error.message : friendlyError(error);

void albumError(BuildContext context, Object error) =>
    hintSnack(context, _albumErrorMessage(error), icon: Icons.error_outline);

/// 收藏、已保存、回收站的固定封面图标;其余相册取图做封面,返回 null。
IconData? albumCoverIcon(String? id) => switch (id) {
  favoritesId => Icons.favorite_border,
  savedId => Icons.download_done,
  trashId => Icons.delete_outline,
  _ => null,
};

/// 收藏 / 取消收藏这一张。取消时给撤销:在「收藏」里看着的话,图会随即离开。
Future<void> toggleFavorite(BuildContext context, String imageId) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final albums = container.read(albumsProvider.notifier);
  final on = !container.read(albumsProvider).isFavorite(imageId);
  try {
    await albums.setFavorite(imageId, on);
  } catch (e) {
    if (context.mounted) albumError(context, e);
    return;
  }
  if (!context.mounted) return;
  hintSnack(
    context,
    on ? context.l10n.favorited : context.l10n.unfavoritedSnack,
    icon: on ? Icons.favorite : Icons.favorite_border,
    actionLabel: on ? null : context.l10n.undo,
    onAction: on
        ? null
        : () => unawaited(
            albums.setFavorite(imageId, true).catchError((Object _) {}),
          ),
  );
}

/// 将单张暂存图留存到「全部相册」(退出暂存态,支持撤销)。
Future<void> keepStagedImage(
  BuildContext context,
  WidgetRef ref,
  ResultImage image,
) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final live = ref.read(galleryProvider).results.any((r) => r.id == image.id);
  if (!live) {
    hintSnack(context, context.l10n.imageWasDeleted, icon: Icons.error_outline);
    return;
  }
  final gallery = ref.read(galleryProvider.notifier);
  final wasStaged = image.staged;
  gallery.markKept([image.id]);
  if (!context.mounted) return;
  hintSnack(
    context,
    context.l10n.keptToNamed(allPhotosName),
    icon: Icons.check_circle_outline,
    actionLabel: context.l10n.undo,
    onAction: () {
      if (wasStaged &&
          container.read(albumsProvider).ofImage(image.id).isEmpty) {
        gallery.setStaged([image.id], true);
      }
    },
  );
}

/// 选择新图保存相册(含全部相册、暂存相册与用户相册,不含收藏),选完同时切图库浏览过去。
Future<void> showGallerySaveAlbumPicker(BuildContext context) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final pick = await _pickAlbum(
    context,
    title: context.l10n.saveTo,
    keyPrefix: 'save-album-choice',
    includeStaging: true,
    includeFavorites: false,
    checked: (id: container.read(gallerySaveTargetProvider).albumId),
  );
  if (pick == null) return;
  try {
    container.read(albumsProvider.notifier).setSave(pick.id);
  } catch (e) {
    if (context.mounted) albumError(context, e);
  }
}

/// 选一个相册来浏览(空相册页的「选择相册」):点一张就切过去,不改保存相册。
Future<void> showAlbumBrowsePicker(BuildContext context) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final pick = await _pickAlbum(
    context,
    title: context.l10n.chooseAlbum,
    keyPrefix: 'browse-album-choice',
    includeStaging: true,
    includeSaved: true,
    includeFavorites: true,
    checked: (id: container.read(galleryBrowseAlbumProvider)),
  );
  if (pick == null) return;
  try {
    container.read(albumsProvider.notifier).browse(pick.id);
  } catch (e) {
    if (context.mounted) albumError(context, e);
  }
}

/// 多选「移动到」。在某个相册里:移到别的相册,选「全部相册」即移出本相册;
/// 在全部相册里:放进所选相册,原来所在的相册不动。没选返回 null。
Future<({String? id})?> showAlbumMovePicker(
  BuildContext context, {
  String? sourceAlbum,
  bool? includeAll,
  bool includeStaging = false,
}) => _pickAlbum(
  context,
  title: context.l10n.moveTo,
  keyPrefix: 'move-album-choice',
  exclude: sourceAlbum,
  includeAll: includeAll ?? sourceAlbum != null,
  includeStaging: includeStaging,
);

Future<({String? id})?> _pickAlbum(
  BuildContext context, {
  required String title,
  required String keyPrefix,
  String? exclude,
  bool includeAll = true,
  bool includeStaging = false,
  bool includeSaved = false,
  bool includeFavorites = true,
  ({String? id})? checked,
}) => showModalBottomSheet<({String? id})>(
  context: context,
  isScrollControlled: true,
  builder: (_) => _AlbumChoiceSheet(
    title: title,
    keyPrefix: keyPrefix,
    exclude: exclude,
    includeAll: includeAll,
    includeStaging: includeStaging,
    includeSaved: includeSaved,
    includeFavorites: includeFavorites,
    checked: checked,
  ),
);

/// 选一个相册的面板,「保存到」「选择相册」「移动到」共用。点一本即选中并关闭,
/// 返回 `(id: …)`(null 是全部相册,stagingId 是暂存,savedId 是已保存);「新建」建完直接选它。
/// 面板只管选,选完由调用方去做:连点两下也只会关一次。
class _AlbumChoiceSheet extends ConsumerWidget {
  const _AlbumChoiceSheet({
    required this.title,
    required this.keyPrefix,
    this.exclude,
    this.includeAll = true,
    this.includeStaging = false,
    this.includeSaved = false,
    this.includeFavorites = true,
    this.checked,
  });

  final String title;
  final String keyPrefix;

  /// 不列出的相册(移动时的来源相册)。
  final String? exclude;
  final bool includeAll;
  final bool includeStaging;
  final bool includeSaved;
  final bool includeFavorites;

  /// 打勾的那一项;null = 不打勾。
  final ({String? id})? checked;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final albums = ref.watch(albumsProvider);
    final photos = ref.watch(galleryProvider).results;
    final cols = ref.watch(uiPrefsProvider).galleryColumns;
    final scheme = context.scheme;
    final checked = this.checked;
    final hasGroups = albums.groups.isNotEmpty;
    final staged = [
      for (final r in photos)
        if (r.staged) r,
    ];
    final saved = [
      for (final r in photos)
        if (r.saved) r,
    ];
    final kept = [
      for (final r in photos)
        if (!r.staged) r,
    ];
    final byAlbum = albums.bucketByAlbum(kept, (r) => r.id);

    Widget cardFor(String? id) {
      final items = switch (id) {
        null => kept,
        stagingId => staged,
        savedId => saved,
        _ => byAlbum[id] ?? const <ResultImage>[],
      };
      final on = checked != null && checked.id == id;
      return GalleryStackCard(
        key: ValueKey('$keyPrefix-${id ?? 'all'}'),
        group: (key: id ?? '', label: albums.name(id), items: items),
        cover: id == stagingId
            ? items.firstOrNull
            : albumCoverOf(albums, id, items),
        coverIcon: id == stagingId
            ? (items.isEmpty ? Icons.inbox_outlined : null)
            : albumCoverIcon(id),
        // 当前那本:描边 + 左上角的勾,借多选的勾选圈来画;
        // 其余几本不画空圈,免得看着像能多选
        selecting: on,
        picked: on,
        stacked: false,
        onTap: () => Navigator.pop(context, (id: id)),
      );
    }

    // 标题行、按钮、网格照相册首页(gallery_grid_sheet)那一页来,当前那本另外
    // 打勾。高度跟着内容走,相册多了才封顶在 82%。
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .82,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 8, 8),
            child: SizedBox(
              height: 36,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.texts.titleMedium!.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 40),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                    ),
                    onPressed: ref.watch(appStoresProvider).albums.readOnly
                        ? null
                        : () async {
                            final id = await showAlbumName(context);
                            if (id != null && context.mounted) {
                              Navigator.pop(context, (id: id));
                            }
                          },
                    icon: const Icon(Icons.add, size: 18),
                    label: Text(context.l10n.newLabel),
                  ),
                ],
              ),
            ),
          ),
          // 与相册首页同一种封面卡、同样的列数(跟着那边捏合调的走)。
          Flexible(
            child: LayoutBuilder(
              builder: (context, box) {
                const pad = 12.0, gap = 6.0;
                final cellW =
                    (box.maxWidth - pad * 2 - gap * (cols - 1)) / cols;
                final textH = 44 * MediaQuery.textScalerOf(context).scale(1);
                final gridDelegate = SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: cols,
                  mainAxisSpacing: 12,
                  crossAxisSpacing: gap,
                  mainAxisExtent: cellW + textH,
                );
                final bottomPad = 16 + MediaQuery.paddingOf(context).bottom;
                final minBox = BoxConstraints(
                  minHeight: GalleryStackCard.wallMinHeight(
                    context,
                    box.maxWidth,
                    cols,
                  ),
                );
                if (!hasGroups) {
                  // 照相册墙的顺序,回收站不在其列;「全部相册」在前,「暂存相册」紧随其后
                  final ids = <String?>[
                    if (includeAll) null,
                    if (includeStaging) stagingId,
                    if (includeSaved) savedId,
                    for (final id in albums.order)
                      if (id != trashId &&
                          id != exclude &&
                          (includeFavorites || id != favoritesId))
                        id,
                  ];
                  final rows = (ids.length + cols - 1) ~/ cols;
                  final estH =
                      rows * (cellW + textH) +
                      (rows > 1 ? (rows - 1) * 12 : 0) +
                      bottomPad;
                  final shrink = estH < box.maxHeight;
                  return ConstrainedBox(
                    constraints: minBox,
                    child: GridView.builder(
                      shrinkWrap: shrink,
                      padding: EdgeInsets.fromLTRB(pad, 0, pad, bottomPad),
                      gridDelegate: gridDelegate,
                      itemCount: ids.length,
                      itemBuilder: (context, index) => cardFor(ids[index]),
                    ),
                  );
                }
                final fixedIds = <String?>[
                  if (includeAll) null,
                  if (includeStaging) stagingId,
                  if (includeSaved) savedId,
                  if (includeFavorites && exclude != favoritesId) favoritesId,
                ];
                final sections = <({String label, List<String> ids})>[
                  for (final g in albums.groups)
                    if ([
                          for (final a in albums.albumsInGroup(g.id))
                            if (a.id != exclude) a.id,
                        ]
                        case final list when list.isNotEmpty)
                      (label: g.name, ids: list),
                  if ([
                        for (final a in albums.albumsInGroup(null))
                          if (a.id != exclude) a.id,
                      ]
                      case final list when list.isNotEmpty)
                    (label: context.l10n.ungroupedAlbums, ids: list),
                ];
                final fixedRows = fixedIds.isEmpty
                    ? 0
                    : (fixedIds.length + cols - 1) ~/ cols;
                var estH =
                    (fixedRows > 0
                        ? fixedRows * (cellW + textH) + (fixedRows - 1) * 12 + 6
                        : 0) +
                    bottomPad;
                for (final s in sections) {
                  final rows = (s.ids.length + cols - 1) ~/ cols;
                  estH +=
                      36 +
                      rows * (cellW + textH) +
                      (rows > 1 ? (rows - 1) * 12 : 0) +
                      6;
                }
                final shrink = estH < box.maxHeight;
                return ConstrainedBox(
                  constraints: minBox,
                  child: CustomScrollView(
                    shrinkWrap: shrink,
                    slivers: [
                      if (fixedIds.isNotEmpty)
                        SliverPadding(
                          padding: const EdgeInsets.fromLTRB(pad, 0, pad, 6),
                          sliver: SliverGrid(
                            gridDelegate: gridDelegate,
                            delegate: SliverChildBuilderDelegate(
                              (_, i) => cardFor(fixedIds[i]),
                              childCount: fixedIds.length,
                            ),
                          ),
                        ),
                      for (final s in sections) ...[
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    s.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: context.texts.titleSmall!.copyWith(
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 7),
                                Text(
                                  context.l10n.nAlbums(s.ids.length),
                                  style: context.texts.bodySmall!.copyWith(
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        SliverPadding(
                          padding: const EdgeInsets.fromLTRB(pad, 0, pad, 6),
                          sliver: SliverGrid(
                            gridDelegate: gridDelegate,
                            delegate: SliverChildBuilderDelegate(
                              (_, i) => cardFor(s.ids[i]),
                              childCount: s.ids.length,
                            ),
                          ),
                        ),
                      ],
                      SliverToBoxAdapter(
                        child: SizedBox(height: bottomPad - 6),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

Future<String?> showAlbumName(
  BuildContext context, {
  GalleryAlbum? album,
  String? initialGroupId,
}) => showDialog<String>(
  context: context,
  builder: (_) =>
      _AlbumNameDialog(album: album, initialGroupId: initialGroupId),
);

class _AlbumNameDialog extends ConsumerStatefulWidget {
  const _AlbumNameDialog({this.album, this.initialGroupId});
  final GalleryAlbum? album;
  final String? initialGroupId;
  @override
  ConsumerState<_AlbumNameDialog> createState() => _AlbumNameDialogState();
}

class _AlbumNameDialogState extends ConsumerState<_AlbumNameDialog> {
  late final _name = TextEditingController(text: widget.album?.name);
  late String? _groupId = widget.initialGroupId;
  String? _error;
  bool _busy = false;
  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final n = ref.read(albumsProvider.notifier);
      final id = widget.album?.id;
      final groupId =
          id == null && ref.read(albumsProvider).groupExists(_groupId)
          ? _groupId
          : null;
      final result = id ?? await n.create(_name.text, groupId: groupId);
      if (id != null) await n.rename(id, _name.text);
      if (mounted) Navigator.pop(context, result);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = _albumErrorMessage(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final groups = widget.album == null
        ? ref.watch(albumsProvider.select((d) => d.groups))
        : const <AlbumGroup>[];
    final currentGroup = groups.any((g) => g.id == _groupId) ? _groupId : null;

    Widget groupChip(String? id, String label) {
      final selected = currentGroup == id;
      return ExcludeFocus(
        child: Material(
          key: ValueKey('album-dialog-group-${id ?? 'ungrouped'}'),
          color: selected ? scheme.primary : context.pageControlFill,
          borderRadius: BorderRadius.circular(10),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            canRequestFocus: false,
            onTap: _busy ? null : () => setState(() => _groupId = id),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (selected) ...[
                    Icon(Icons.check, size: 14, color: scheme.onPrimary),
                    const SizedBox(width: 4),
                  ],
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 160),
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.texts.labelMedium!.copyWith(
                        color: selected
                            ? scheme.onPrimary
                            : scheme.onSurfaceVariant,
                        fontWeight: selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return AlertDialog(
      title: Text(
        widget.album == null ? context.l10n.newAlbum : context.l10n.renameAlbum,
      ),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _name,
            autofocus: true,
            maxLength: 40,
            enabled: !_busy,
            decoration: InputDecoration(
              labelText: context.l10n.albumName,
              errorText: _error,
            ),
            onSubmitted: (_) => _save(),
          ),
          if (widget.album == null && groups.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              context.l10n.albumGroup,
              style: context.texts.labelMedium!.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 120),
              child: SingleChildScrollView(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    groupChip(null, context.l10n.ungroupedAlbums),
                    for (final g in groups) groupChip(g.id, g.name),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: Text(context.l10n.cancel),
        ),
        FilledButton(
          onPressed: _busy ? null : _save,
          child: Text(_busy ? context.l10n.savingEllipsis : context.l10n.save),
        ),
      ],
    );
  }
}

Future<String?> showAlbumGroupName(BuildContext context, {AlbumGroup? group}) =>
    showDialog<String>(
      context: context,
      builder: (_) => _AlbumGroupNameDialog(group: group),
    );

class _AlbumGroupNameDialog extends ConsumerStatefulWidget {
  const _AlbumGroupNameDialog({this.group});
  final AlbumGroup? group;
  @override
  ConsumerState<_AlbumGroupNameDialog> createState() =>
      _AlbumGroupNameDialogState();
}

class _AlbumGroupNameDialogState extends ConsumerState<_AlbumGroupNameDialog> {
  late final _name = TextEditingController(text: widget.group?.name);
  String? _error;
  bool _busy = false;
  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final n = ref.read(albumsProvider.notifier);
      final id = widget.group?.id;
      final result = id ?? await n.createGroup(_name.text);
      if (id != null) await n.renameGroup(id, _name.text);
      if (mounted) Navigator.pop(context, result);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = _albumErrorMessage(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(
      widget.group == null
          ? context.l10n.newAlbumGroup
          : context.l10n.renameAlbumGroup,
    ),
    scrollable: true,
    content: TextField(
      controller: _name,
      autofocus: true,
      maxLength: 40,
      enabled: !_busy,
      decoration: InputDecoration(
        labelText: context.l10n.albumGroupName,
        errorText: _error,
      ),
      onSubmitted: (_) => _save(),
    ),
    actions: [
      TextButton(
        onPressed: _busy ? null : () => Navigator.pop(context),
        child: Text(context.l10n.cancel),
      ),
      FilledButton(
        onPressed: _busy ? null : _save,
        child: Text(_busy ? context.l10n.savingEllipsis : context.l10n.save),
      ),
    ],
  );
}

/// 选一个目标分组(移入已有分组、现场新建分组,或移出到未分组)。
Future<({String? groupId})?> showAlbumGroupPicker(
  BuildContext context, {
  String? currentGroupId,
  bool showCurrentMark = false,
  bool showUngrouped = true,
}) => showModalBottomSheet<({String? groupId})>(
  context: context,
  isScrollControlled: true,
  builder: (_) => _AlbumGroupPickerSheet(
    currentGroupId: currentGroupId,
    showCurrentMark: showCurrentMark,
    showUngrouped: showUngrouped,
  ),
);

class _AlbumGroupPickerSheet extends ConsumerWidget {
  const _AlbumGroupPickerSheet({
    this.currentGroupId,
    required this.showCurrentMark,
    required this.showUngrouped,
  });

  final String? currentGroupId;
  final bool showCurrentMark;
  final bool showUngrouped;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final albums = ref.watch(albumsProvider);
    final scheme = context.scheme;
    final readOnly = ref.watch(appStoresProvider).albums.readOnly;
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .75,
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 8, 8),
              child: SizedBox(
                height: 36,
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        context.l10n.moveToGroup,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.titleMedium!.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 40),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      onPressed: readOnly
                          ? null
                          : () async {
                              final id = await showAlbumGroupName(context);
                              if (id != null && context.mounted) {
                                Navigator.pop(context, (groupId: id));
                              }
                            },
                      icon: const Icon(Icons.add, size: 18),
                      label: Text(context.l10n.newLabel),
                    ),
                  ],
                ),
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final g in albums.groups)
                      ListTile(
                        key: ValueKey('group-choice-${g.id}'),
                        dense: true,
                        leading: Icon(
                          Icons.folder_outlined,
                          size: 20,
                          color: scheme.onSurfaceVariant,
                        ),
                        title: Text(
                          g.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.texts.bodyMedium,
                        ),
                        trailing: showCurrentMark && currentGroupId == g.id
                            ? Icon(Icons.check, size: 18, color: scheme.primary)
                            : Text(
                                '${albums.albumsInGroup(g.id).length}',
                                style: mono(
                                  context,
                                  size: 12,
                                  color: scheme.outline,
                                ),
                              ),
                        onTap: () => Navigator.pop(context, (groupId: g.id)),
                      ),
                    if (showUngrouped)
                      ListTile(
                        key: const ValueKey('group-choice-ungrouped'),
                        dense: true,
                        leading: Icon(
                          Icons.folder_off_outlined,
                          size: 20,
                          color: scheme.onSurfaceVariant,
                        ),
                        title: Text(
                          context.l10n.ungroupedAlbums,
                          style: context.texts.bodyMedium,
                        ),
                        trailing: showCurrentMark && currentGroupId == null
                            ? Icon(Icons.check, size: 18, color: scheme.primary)
                            : Text(
                                '${albums.albumsInGroup(null).length}',
                                style: mono(
                                  context,
                                  size: 12,
                                  color: scheme.outline,
                                ),
                              ),
                        onTap: () => Navigator.pop(context, (groupId: null)),
                      ),
                    const SizedBox(height: 8),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
