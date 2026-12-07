import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';

import '../../../core/ui/app_modals.dart';
import '../../../core/store/storage_stats.dart' show fmtBytes;
import '../../../core/theme/app_theme.dart';
import '../../../core/ui/param_input.dart';
import '../../../core/util/friendly_error.dart';
import '../../../core/util/webp_to_png.dart' show isWebp;
import '../../generate/widgets/common.dart' show hintSnack;
import '../gallery_state.dart';
import '../save_pipeline.dart';
import '../models.dart';
import '../phone_gallery_save.dart';
import '../phone_image_date.dart';
import '../save_settings.dart';
import '../../../l10n/l10n.dart';
import '../../../core/ui/expressive/button_group.dart';

/// 保存设置面板(长按图库「保存」进入,对齐 web SaveModal):
/// 格式 PNG/JPG + 压缩质量、元数据 原始/清除/自定义、实时预估大小;
/// 「单次保存」按面板当前选项存这一张,「设为默认」持久化为点按保存的默认行为。
Future<void> showSaveSheet(
  BuildContext context, {
  required Uint8List bytes,
  required ResultImage image,
}) {
  return showAppSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _SaveSheet(bytes: bytes, image: image),
  );
}

class _SaveSheet extends ConsumerStatefulWidget {
  const _SaveSheet({required this.bytes, required this.image});

  final Uint8List bytes;
  final ResultImage image;

  @override
  ConsumerState<_SaveSheet> createState() => _SaveSheetState();
}

class _SaveSheetState extends ConsumerState<_SaveSheet> {
  late SaveSettings _s;
  final _customCtl = TextEditingController();
  Timer? _debounce;
  int? _size;
  bool _saving = false;

  SaveSettings? _cachedSettings;
  Uint8List? _cachedOut;
  bool _estimating = false;
  SaveSettings? _pendingSettings;
  SaveSettings? _inFlightSettings;
  Completer<Uint8List?>? _inFlight;

  @override
  void initState() {
    super.initState();
    _s = ref.read(saveSettingsProvider).value ?? const SaveSettings();
    _customCtl.text = _s.customPrompt;
    _scheduleEstimate(initial: true);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _pendingSettings = null;
    _cachedOut = null;
    _cachedSettings = null;
    _customCtl.dispose();
    super.dispose();
  }

  SaveSettings get _current => _s.copyWith(customPrompt: _customCtl.text);

  bool _isPassthroughPng(SaveSettings s) =>
      s.format == SaveFormat.png &&
      s.meta == SaveMeta.original &&
      !isWebp(widget.bytes);

  int? _tryEstimateLength(Uint8List bytes, SaveFormat format) {
    try {
      return estimatePhoneCaptureDateLength(
        bytes,
        DateTime.now().millisecondsSinceEpoch,
        format,
      );
    } catch (_) {
      return null;
    }
  }

  void _set(SaveSettings next) {
    setState(() => _s = next);
    _scheduleEstimate();
  }

  /// 预估大小：PNG 原样直出直接算头部增量；需重编码的选项防抖后单飞串行计算并缓存结果。
  void _scheduleEstimate({bool initial = false}) {
    _debounce?.cancel();
    final settings = _current;
    if (_isPassthroughPng(settings)) {
      _pendingSettings = null;
      _cachedOut = null;
      _cachedSettings = null;
      final size = _tryEstimateLength(widget.bytes, SaveFormat.png);
      if (initial) {
        _size = size;
      } else {
        setState(() => _size = size);
      }
      return;
    }
    if (_cachedSettings == settings && _cachedOut != null) {
      final size = _tryEstimateLength(_cachedOut!, settings.format);
      if (initial) {
        _size = size;
      } else {
        setState(() => _size = size);
      }
      return;
    }
    if (!initial) {
      setState(() => _size = null);
    }
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      _enqueueEstimate(_current);
    });
  }

  void _enqueueEstimate(SaveSettings settings) {
    if (_isPassthroughPng(settings)) return;
    if (_estimating) {
      _pendingSettings = settings;
      return;
    }
    unawaited(_runEstimateLoop(settings));
  }

  Future<void> _runEstimateLoop(SaveSettings first) async {
    _estimating = true;
    SaveSettings? next = first;
    try {
      while (mounted && next != null) {
        final target = next;
        next = null;
        if (_isPassthroughPng(target)) continue;
        final done = Completer<Uint8List?>();
        _inFlight = done;
        _inFlightSettings = target;
        Uint8List? out;
        try {
          out = await processForSave(widget.bytes, target);
          if (mounted) {
            _cachedSettings = target;
            _cachedOut = out;
          }
        } catch (_) {
          out = null;
        } finally {
          if (!done.isCompleted) done.complete(out);
          if (identical(_inFlight, done)) {
            _inFlight = null;
            _inFlightSettings = null;
          }
        }
        if (!mounted) return;
        if (_current == target) {
          final size = out == null
              ? null
              : _tryEstimateLength(out, target.format);
          setState(() => _size = size);
        }
        final pending = _pendingSettings;
        _pendingSettings = null;
        if (pending != null && pending != target) {
          next = pending;
        }
      }
    } finally {
      _estimating = false;
      if (!mounted) {
        _cachedOut = null;
        _cachedSettings = null;
      }
    }
  }

  Future<Uint8List> _resolveProcessed(SaveSettings settings) async {
    if (_isPassthroughPng(settings)) return widget.bytes;
    if (_cachedSettings == settings && _cachedOut != null) {
      return _cachedOut!;
    }
    _debounce?.cancel();
    _pendingSettings = null;
    if (_inFlight case final running?) {
      final matches = _inFlightSettings == settings;
      final res = await running.future;
      if (matches && res != null) return res;
    }
    if (_cachedSettings == settings && _cachedOut != null) {
      return _cachedOut!;
    }
    final out = await processForSave(widget.bytes, settings);
    if (mounted) {
      _cachedSettings = settings;
      _cachedOut = out;
    }
    return out;
  }

  Future<void> _saveOnce() async {
    if (_saving) return;
    final settings = _current;
    final gallery = ref.read(galleryProvider.notifier);
    setState(() => _saving = true);
    try {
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
      // 保存走手机相册管线:它保留生成日期(EXIF),并给这张图打上「已保存」
      // 标。iOS 的无后缀文件名问题在 saveProcessedImageToPhone 里统一兜住。
      final out = await _resolveProcessed(settings);
      final savedSize = await saveProcessedImageToPhone(
        out,
        image: widget.image,
        format: settings.format,
      );
      gallery.markSaved([widget.image.id]);
      if (!mounted) return;
      hintSnack(
        context,
        context.l10n.savedToPhotosSize(fmtBytes(savedSize)),
        icon: Icons.check_circle_outline,
      );
      Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        hintSnack(
          context,
          context.l10n.saveFailedSpace(friendlyError(e)),
          icon: Icons.error_outline,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _applyDefault() async {
    final next = _current;
    await ref.read(saveSettingsProvider.notifier).patch((_) => next);
    if (!mounted) return;
    hintSnack(
      context,
      context.l10n.setAsDefaultSave,
      icon: Icons.check_circle_outline,
    );
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final ext = _s.format == SaveFormat.jpg ? 'jpg' : 'png';
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          20,
          0,
          20,
          12 + MediaQuery.of(context).viewInsets.bottom,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Image.memory(
                      widget.bytes,
                      width: 52,
                      height: 52,
                      fit: BoxFit.cover,
                      cacheWidth: 128,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${phoneGalleryImageName(widget.image)}.$ext',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.texts.bodyMedium!.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          context.l10n.estimatedSize(
                            _size == null
                                ? context.l10n.calculating
                                : fmtBytes(_size!),
                          ),
                          style: context.texts.bodySmall!.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              ButtonGroup<SaveFormat>(
                segments: [
                  ButtonSegment(
                    value: SaveFormat.png,
                    label: Text(context.l10n.pngLossless),
                  ),
                  ButtonSegment(
                    value: SaveFormat.jpg,
                    label: Text(context.l10n.jpgLossy),
                  ),
                ],
                selected: {_s.format},
                onSelectionChanged: (v) => _set(_s.copyWith(format: v.first)),
                showSelectedIcon: false,
              ),
              if (_s.format == SaveFormat.jpg) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Text(
                      context.l10n.compressQuality,
                      style: context.texts.bodySmall,
                    ),
                    const Spacer(),
                    ParamValueBox(
                      text: '${(_s.quality * 100).round()}',
                      onTap: () async {
                        final v = await showParamInput(
                          context,
                          title: context.l10n.compressQuality,
                          value: (_s.quality * 100).roundToDouble(),
                          min: 10,
                          max: 100,
                          divisions: 90,
                        );
                        if (v != null && mounted) {
                          _set(_s.copyWith(quality: v / 100));
                        }
                      },
                    ),
                  ],
                ),
                Slider(
                  value: (_s.quality * 100).roundToDouble().clamp(10, 100),
                  min: 10,
                  max: 100,
                  // 不传 divisions:离散 Slider 会用 75ms 曲线把滑块吸到刻度,
                  // 拖起来黏手。步长(1,与原 divisions: 90 等价)就地取整。
                  onChanged: (v) =>
                      _set(_s.copyWith(quality: v.roundToDouble() / 100)),
                ),
                Text(
                  context.l10n.jpgNoParams,
                  style: context.texts.labelSmall!.copyWith(
                    color: scheme.outline,
                  ),
                ),
              ] else ...[
                const SizedBox(height: 6),
                RadioGroup<SaveMeta>(
                  groupValue: _s.meta,
                  onChanged: (v) {
                    if (v != null) _set(_s.copyWith(meta: v));
                  },
                  child: Column(
                    children: [
                      for (final m in SaveMeta.values)
                        RadioListTile<SaveMeta>(
                          value: m,
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(switch (m) {
                            SaveMeta.original => context.l10n.keepOriginalMeta,
                            SaveMeta.clean => context.l10n.clearGenInfo,
                            SaveMeta.custom => context.l10n.customPrompt,
                          }, style: context.texts.bodyMedium),
                        ),
                    ],
                  ),
                ),
                if (_s.meta == SaveMeta.custom)
                  TextField(
                    controller: _customCtl,
                    minLines: 2,
                    maxLines: 4,
                    style: mono(context, size: 12, weight: FontWeight.w400),
                    onChanged: (_) => _scheduleEstimate(),
                    decoration: InputDecoration(
                      filled: true,
                      fillColor: scheme.surfaceContainerHigh,
                      hintText: context.l10n.customPromptHint,
                      hintStyle: TextStyle(color: scheme.outline, fontSize: 12),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                        borderSide: BorderSide.none,
                      ),
                      contentPadding: const EdgeInsets.all(12),
                    ),
                  ),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: _saving ? null : _saveOnce,
                      icon: _saving
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.save_alt, size: 18),
                      label: Text(context.l10n.saveOnce),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _applyDefault,
                      icon: const Icon(Icons.check, size: 18),
                      label: Text(context.l10n.setAsDefault),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
