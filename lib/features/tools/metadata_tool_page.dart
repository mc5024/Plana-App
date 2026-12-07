import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/theme/app_skin.dart';
import '../../core/theme/app_theme.dart';
import '../../core/util/gallery_save.dart';
import '../../core/util/image_pick.dart';
import '../../core/util/png_meta.dart';
import '../generate/widgets/common.dart' show hintSnack, sharedAxisRoute;
import '../import/image_metadata.dart';
import '../import/metadata_detail_page.dart';
import '../../l10n/l10n.dart';
import '../../core/ui/expressive/button_group.dart';
import '../../core/ui/expressive/empty_art.dart';

class _Item {
  _Item({required this.name, required this.file, this.meta});

  final String name;
  final File file;
  final ImageMetadata? meta;
  bool selected = false;

  String get baseName => name.replaceAll(RegExp(r'\.[^.]+$'), '');
}

enum _BatchMode { clean, custom }

/// 图片元数据(工具箱页签):批量选图看生成参数,点开完整详情/角色识别/去导入,
/// 勾选后清除或覆写元数据,处理结果存回系统相册。
class MetadataToolView extends ConsumerStatefulWidget {
  const MetadataToolView({super.key});

  @override
  ConsumerState<MetadataToolView> createState() => _MetadataToolViewState();
}

class _MetadataToolViewState extends ConsumerState<MetadataToolView> {
  final List<_Item> _items = [];
  final _customPrompt = TextEditingController();
  Directory? _tempDir;
  int _nextFileId = 0;
  _BatchMode _mode = _BatchMode.clean;
  bool _loading = false;
  bool _processing = false;
  (int, int)? _progress; // (当前, 总数)

  @override
  void dispose() {
    _customPrompt.dispose();
    final dir = _tempDir;
    if (dir != null) {
      unawaited(dir.delete(recursive: true).catchError((_) => dir));
    }
    super.dispose();
  }

  Future<Directory> _ensureTempDir() async {
    final existing = _tempDir;
    if (existing != null) return existing;
    final base = await getTemporaryDirectory();
    final dir = Directory(
      '${base.path}/meta_tool_${DateTime.now().microsecondsSinceEpoch}',
    );
    await dir.create(recursive: true);
    _tempDir = dir;
    return dir;
  }

  Future<void> _pick() async {
    final files = await pickImageFiles(context, max: 30);
    if (files.isEmpty || !mounted) return;
    setState(() {
      _loading = true;
      _progress = (0, files.length);
    });
    final dir = await _ensureTempDir();
    for (var i = 0; i < files.length; i++) {
      try {
        final bytes = files[i].bytes;
        final meta = await extractImageMetadata(bytes);
        final file = File('${dir.path}/${_nextFileId++}.bin');
        await file.writeAsBytes(bytes);
        _items.add(_Item(name: files[i].name, file: file, meta: meta));
      } catch (_) {}
      if (!mounted) return;
      setState(() => _progress = (i + 1, files.length));
    }
    if (!mounted) return;
    setState(() {
      _loading = false;
      _progress = null;
    });
  }

  int get _selectedCount => _items.where((f) => f.selected).length;

  Future<void> _saveSelected() async {
    final sel = _items.where((f) => f.selected).toList();
    if (sel.isEmpty || _processing) return;
    if (_mode == _BatchMode.custom && _customPrompt.text.trim().isEmpty) {
      hintSnack(
        context,
        context.l10n.enterOverwritePrompt,
        icon: Icons.edit_outlined,
      );
      return;
    }
    final ok = await Gal.hasAccess() || await Gal.requestAccess();
    if (!ok) {
      if (mounted) {
        hintSnack(
          context,
          context.l10n.noPhotoPermission,
          icon: Icons.error_outline,
        );
      }
      return;
    }
    setState(() {
      _processing = true;
      _progress = (0, sel.length);
    });
    var saved = 0, failed = 0;
    for (var i = 0; i < sel.length; i++) {
      try {
        final bytes = await sel[i].file.readAsBytes();
        final out = _mode == _BatchMode.clean
            ? await cleanImagePng(bytes)
            : await writeCustomMetadataPng(
                bytes,
                _customPrompt.text.trim(),
              );
        final suffix = _mode == _BatchMode.clean ? '_clean' : '_custom';
        await saveImageBytesToGallery(
          out,
          name: '${sel[i].baseName}$suffix',
          extension: 'png',
        );
        saved++;
      } catch (_) {
        failed++;
      }
      if (!mounted) return;
      setState(() => _progress = (i + 1, sel.length));
    }
    if (!mounted) return;
    setState(() {
      _processing = false;
      _progress = null;
    });
    hintSnack(
      context,
      failed == 0
          ? context.l10n.savedToPhotos(saved)
          : context.l10n.savedToPhotosFailed(saved, failed),
      icon: failed == 0 ? Icons.check_circle_outline : Icons.error_outline,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final hasFiles = _items.isNotEmpty;
    final allSelected = hasFiles && _items.every((f) => f.selected);
    return Column(
      children: [
        if (hasFiles)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 6, 0),
            child: Row(
              children: [
                Text(
                  context.l10n.imagesN(_items.length),
                  style: context.texts.bodySmall!.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => setState(() {
                    for (final f in _items) {
                      f.selected = !allSelected;
                    }
                  }),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  child: Text(
                    allSelected
                        ? context.l10n.deselectAll
                        : context.l10n.selectAll,
                  ),
                ),
                IconButton(
                  onPressed: _loading ? null : _pick,
                  icon: const Icon(
                    Icons.add_photo_alternate_outlined,
                    size: 21,
                  ),
                  tooltip: context.l10n.addImages,
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
          ),
        if (_progress case (final cur, final total)?)
          LinearProgressIndicator(
            value: total > 0 ? cur / total : null,
            minHeight: 2,
          ),
        Expanded(child: hasFiles ? _grid(scheme) : _empty(scheme)),
        if (_selectedCount > 0) _batchBar(scheme),
      ],
    );
  }

  Widget _empty(ColorScheme scheme) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          EmptyArt(Icons.document_scanner_outlined, size: 88),
          const SizedBox(height: 16),
          Text(
            context.l10n.metadataToolIntro,
            style: context.texts.bodySmall!.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 18),
          FilledButton.icon(
            onPressed: _loading ? null : _pick,
            icon: _loading
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.add_photo_alternate_outlined, size: 19),
            label: Text(context.l10n.selectImage),
          ),
        ],
      ),
    );
  }

  Widget _grid(ColorScheme scheme) {
    return GridView.builder(
      padding: const EdgeInsets.all(10),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 6,
        crossAxisSpacing: 6,
      ),
      itemCount: _items.length,
      itemBuilder: (_, i) => _thumb(scheme, _items[i]),
    );
  }

  Future<void> _openDetail(_Item f) async {
    if (f.meta == null) {
      await Navigator.of(context).push(sharedAxisRoute(_NoMetaPage(item: f)));
      return;
    }
    try {
      final bytes = await f.file.readAsBytes();
      if (!mounted) return;
      await Navigator.of(context).push(
        sharedAxisRoute(
          MetadataDetailPage(
            meta: f.meta!,
            bytes: bytes,
            fileName: f.name,
            standalone: true,
          ),
        ),
      );
    } catch (_) {}
  }

  Widget _thumb(ColorScheme scheme, _Item f) {
    return InkWell(
      onTap: () => _openDetail(f),
      borderRadius: BorderRadius.circular(12),
      child: Stack(
        fit: StackFit.expand,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Image.file(
              f.file,
              fit: BoxFit.cover,
              cacheWidth: 256,
              errorBuilder: (_, _, _) => ColoredBox(
                color: scheme.surfaceContainerHigh,
                child: Icon(Icons.broken_image_outlined, color: scheme.outline),
              ),
            ),
          ),
          if (f.selected)
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: scheme.primary, width: 2),
                ),
              ),
            ),
          Positioned(
            top: 5,
            left: 5,
            child: InkWell(
              onTap: () => setState(() => f.selected = !f.selected),
              customBorder: const CircleBorder(),
              child: Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: f.selected
                      ? scheme.primary
                      : Colors.black.withValues(alpha: .35),
                  border: f.selected
                      ? null
                      : Border.all(color: Colors.white.withValues(alpha: .8)),
                ),
                child: f.selected
                    ? Icon(Icons.check, size: 15, color: scheme.onPrimary)
                    : null,
              ),
            ),
          ),
          if (f.meta != null)
            Positioned(
              top: 6,
              right: 6,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 5,
                  vertical: 1.5,
                ),
                decoration: BoxDecoration(
                  color: scheme.primary,
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  'META',
                  style: TextStyle(
                    fontSize: 8,
                    fontWeight: FontWeight.w800,
                    color: scheme.onPrimary,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _batchBar(ColorScheme scheme) {
    return Docked(
      child: Material(
        color: context.raisedFill(scheme.surfaceContainer),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_mode == _BatchMode.custom) ...[
                  TextField(
                    controller: _customPrompt,
                    style: mono(context, size: 12, weight: FontWeight.w400),
                    decoration: InputDecoration(
                      filled: true,
                      fillColor: scheme.surfaceContainerHigh,
                      hintText: context.l10n.overwritePromptHint,
                      hintStyle: TextStyle(color: scheme.outline, fontSize: 12),
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none,
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                Row(
                  children: [
                    ButtonGroup<_BatchMode>(
                      segments: [
                        ButtonSegment(
                          value: _BatchMode.clean,
                          label: Text(context.l10n.clearMeta),
                        ),
                        ButtonSegment(
                          value: _BatchMode.custom,
                          label: Text(context.l10n.overwrite),
                        ),
                      ],
                      selected: {_mode},
                      onSelectionChanged: (s) =>
                          setState(() => _mode = s.first),
                      showSelectedIcon: false,
                      style: const ButtonStyle(
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                    const Spacer(),
                    FilledButton.icon(
                      onPressed: _processing ? null : _saveSelected,
                      icon: _processing
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.save_alt, size: 18),
                      label: Text(context.l10n.saveToPhotosN(_selectedCount)),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 无元数据的图:只给基础信息,避免详情页空转。
class _NoMetaPage extends StatelessWidget {
  const _NoMetaPage({required this.item});

  final _Item item;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.imageInfo)),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: Image.file(
              item.file,
              fit: BoxFit.contain,
              cacheWidth:
                  ((MediaQuery.sizeOf(context).width - 28).clamp(64.0, 2048.0) *
                          MediaQuery.devicePixelRatioOf(context))
                      .round(),
            ),
          ),
          const SizedBox(height: 14),
          Text(
            context.l10n.noMetadataFor(item.name),
            textAlign: TextAlign.center,
            style: context.texts.bodySmall!.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
