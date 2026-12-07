import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ui/app_modals.dart';
import '../../../core/store/app_stores.dart';
import '../../../core/store/ui_prefs.dart';
import '../../../core/theme/app_theme.dart';
import '../../generate/widgets/common.dart' show hintSnack;
import '../gallery_state.dart';
import '../models.dart';
import '../widgets/stack_card.dart';
import 'album_models.dart';
import 'album_state.dart';
import '../../../l10n/l10n.dart';

void albumError(BuildContext context, Object error) => hintSnack(
  context,
  error.toString().replaceFirst('Bad state: ', ''),
  icon: Icons.error_outline,
);

/// 收藏、回收站的固定封面图标;其余相册取图做封面,返回 null。
IconData? albumCoverIcon(String? id) => switch (id) {
  favoritesId => Icons.favorite_border,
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

Future<void> showGallerySaveAlbumPicker(BuildContext context) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final pick = await _pickAlbum(
    context,
    title: context.l10n.saveTo,
    keyPrefix: 'save-album-choice',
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

/// 选一个相册来浏览(空相册页的「选择相册」):点一张就切过去。
Future<void> showAlbumBrowsePicker(BuildContext context) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final pick = await _pickAlbum(
    context,
    title: context.l10n.chooseAlbum,
    keyPrefix: 'browse-album-choice',
    includeFavorites: false,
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
}) => _pickAlbum(
  context,
  title: context.l10n.moveTo,
  keyPrefix: 'move-album-choice',
  exclude: sourceAlbum,
  includeAll: sourceAlbum != null,
);

Future<({String? id})?> _pickAlbum(
  BuildContext context, {
  required String title,
  required String keyPrefix,
  String? exclude,
  bool includeAll = true,
  bool includeFavorites = true,
  ({String? id})? checked,
}) => showAppSheet<({String? id})>(
  context: context,
  isScrollControlled: true,
  builder: (_) => _AlbumChoiceSheet(
    title: title,
    keyPrefix: keyPrefix,
    exclude: exclude,
    includeAll: includeAll,
    includeFavorites: includeFavorites,
    checked: checked,
  ),
);

/// 选一个相册的面板,「保存到」「选择相册」「移动到」共用。点一本即选中并关闭,
/// 返回 `(id: …)`(null 是全部相册);「新建」建完直接选它。
/// 面板只管选,选完由调用方去做:连点两下也只会关一次。
class _AlbumChoiceSheet extends ConsumerWidget {
  const _AlbumChoiceSheet({
    required this.title,
    required this.keyPrefix,
    this.exclude,
    this.includeAll = true,
    this.includeFavorites = true,
    this.checked,
  });

  final String title;
  final String keyPrefix;

  /// 不列出的相册(移动时的来源相册)。
  final String? exclude;
  final bool includeAll;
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
    final byAlbum = albums.bucketByAlbum(photos, (r) => r.id);

    Widget cardFor(String? id) {
      final items = id == null
          ? photos
          : (byAlbum[id] ?? const <ResultImage>[]);
      final on = checked != null && checked.id == id;
      return GalleryStackCard(
        key: ValueKey('$keyPrefix-${id ?? 'all'}'),
        group: (key: id ?? '', label: albums.name(id), items: items),
        cover: albumCoverOf(albums, id, items),
        coverIcon: albumCoverIcon(id),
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
                  // 照相册墙的顺序,回收站不在其列
                  final ids = <String?>[
                    if (includeAll) null,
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
                final total =
                    fixedIds.length +
                    sections.fold<int>(0, (n, s) => n + s.ids.length);
                return ConstrainedBox(
                  constraints: minBox,
                  child: CustomScrollView(
                    shrinkWrap: total <= 60,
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
}) => showAppDialog<String>(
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
  bool _saveNewImages = false;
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
      if (id == null && _saveNewImages) n.setSave(result);
      if (mounted) Navigator.pop(context, result);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e.toString().replaceFirst('Bad state: ', '');
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final groups = widget.album == null
        ? ref.watch(albumsProvider.select((d) => d.groups))
        : const <AlbumGroup>[];
    final currentGroup = groups.any((g) => g.id == _groupId) ? _groupId : null;
    return AlertDialog(
      title: Text(
        widget.album == null ? context.l10n.newAlbum : context.l10n.renameAlbum,
      ),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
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
            const SizedBox(height: 8),
            InputDecorator(
              decoration: InputDecoration(
                labelText: context.l10n.albumGroup,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                border: const OutlineInputBorder(),
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String?>(
                  value: currentGroup,
                  isExpanded: true,
                  isDense: true,
                  items: [
                    DropdownMenuItem<String?>(
                      value: null,
                      child: Text(
                        context.l10n.ungroupedAlbums,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    for (final g in groups)
                      DropdownMenuItem<String?>(
                        value: g.id,
                        child: Text(
                          g.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: _busy ? null : (v) => setState(() => _groupId = v),
                ),
              ),
            ),
          ],
          if (widget.album == null)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(context.l10n.setAsSaveAlbum),
              value: _saveNewImages,
              onChanged: _busy
                  ? null
                  : (value) => setState(() => _saveNewImages = value ?? false),
            ),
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
    showAppDialog<String>(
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
          _error = e.toString().replaceFirst('Bad state: ', '');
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
