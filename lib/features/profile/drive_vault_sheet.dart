import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/net/google_drive.dart';
import '../../core/theme/app_theme.dart';
import '../../core/util/document_save.dart';
import '../../core/util/file_read.dart';
import '../../l10n/l10n.dart';
import '../generate/widgets/common.dart' show DashedBorderPainter;
import 'drive_crypto.dart';
import 'drive_vault.dart';

enum _Step {
  loading,
  create,
  code,
  unlock,
  manage,
  change,
  missing,
  recover,
  compatible,
  error,
}

/// Google 云端硬盘加密库管理底部弹层(建库、恢复码、解锁、改口令、离线恢复、切回兼容)。
class DriveVaultSheet extends StatefulWidget {
  const DriveVaultSheet({
    super.key,
    required this.repository,
    required this.settings,
    required this.scope,
    this.onWriting,
  });

  final DriveVaultRepository repository;
  final DriveVaultSettings settings;
  final String scope;
  final ValueChanged<Future<void>?>? onWriting;

  static Future<bool> show(
    BuildContext context, {
    required DriveVaultRepository repository,
    required DriveVaultSettings settings,
    required String scope,
  }) async {
    Future<void>? writing;
    try {
      final changed = await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * .85,
        ),
        builder: (_) => DriveVaultSheet(
          repository: repository,
          settings: settings,
          scope: scope,
          onWriting: (pending) => writing = pending,
        ),
      );
      final pending = writing;
      if (pending != null) {
        await pending;
        return true;
      }
      return changed == true;
    } finally {
      repository.drive.close();
    }
  }

  @override
  State<DriveVaultSheet> createState() => _DriveVaultSheetState();
}

class _DriveVaultSheetState extends State<DriveVaultSheet> {
  final _credential = TextEditingController();
  final _password = TextEditingController();
  final _repeat = TextEditingController();
  _Step _step = _Step.loading;
  _Step _landing = _Step.loading;
  bool _busy = true;
  bool _dismissed = false;
  bool _useCode = false;
  bool _savedCode = false;
  bool _savedFile = false;
  bool _copiedCode = false;
  String? _error;
  String? _loadError;
  String? _offlineName;
  DriveFile? _file;
  DriveVaultHeader? _offline;
  ({DriveVaultKey key, DriveVaultHeader header, String code})? _created;

  bool get _visible => mounted && !_dismissed;
  bool get _enabled => widget.settings.selected(widget.scope) != null;
  bool get _validPassword =>
      _password.text.runes.length >= 12 && _password.text == _repeat.text;
  bool get _validCode =>
      DriveVaultHeader.recoveryDigits(_credential.text) != null;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _credential.dispose();
    _password.dispose();
    _repeat.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final repo = widget.repository;
    final settings = widget.settings;
    final scope = widget.scope;
    _Step next;
    String? error;
    try {
      final selected = await settings.active(scope);
      if (!_visible) return;
      _file = await repo.discover(selected);
      if (!_visible) return;
      next = _file == null ? _Step.create : _Step.unlock;
      if (selected != null && _file != null) {
        final header = await repo.read(_file!);
        try {
          await header.verify(await settings.keyFor(scope, selected));
          next = _Step.manage;
        } on VaultProblem catch (e) {
          if (e != VaultProblem.locked) rethrow;
        }
      }
    } catch (e) {
      next = e == VaultProblem.missing ? _Step.missing : _Step.error;
      if (next == _Step.error) {
        error = e is DriveException || e is VaultProblem
            ? vaultErrorText(e)
            : l10nNow.readFailed;
      }
    }
    if (_visible) {
      setState(() {
        _landing = _step = next;
        _loadError = error;
        _busy = false;
      });
    }
  }

  void _go(_Step step) => setState(() {
    _step = step;
    _error = null;
    _useCode = _savedFile = _savedCode = _copiedCode = false;
    _offline = null;
    _offlineName = null;
    if (step != _Step.code) _created = null;
    _credential.clear();
    _password.clear();
    _repeat.clear();
  });

  Future<void> _run(Future<void> Function() action) async {
    if (_busy || !_visible) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (e) {
      if (_visible) setState(() => _error = vaultErrorText(e));
    } finally {
      if (_visible) setState(() => _busy = false);
    }
  }

  Future<void> _commit(Future<void> Function() write) async {
    if (!_visible) return;
    final report = widget.onWriting;
    final pending = write();
    report?.call(pending);
    try {
      await pending;
      if (mounted && !_dismissed) Navigator.of(context).pop(true);
    } finally {
      if (_visible) report?.call(null);
    }
  }

  Future<void> _copyCode() async {
    final code = _created?.code;
    if (code == null) return;
    await Clipboard.setData(ClipboardData(text: code));
    if (_visible) setState(() => _copiedCode = true);
  }

  Future<void> _saveRecovery() async {
    final repo = widget.repository;
    final settings = widget.settings;
    final scope = widget.scope;
    final created = _created;
    final header = created?.header ?? await repo.read(_file!);
    if (created == null) {
      await header.verify(await settings.keyFor(scope, header.id));
    }
    if (!_visible) return;
    final dir = await Directory.systemTemp.createTemp('plana-recovery-');
    final file = File('${dir.path}/recovery.json');
    try {
      await file.writeAsBytes(header.encode(recoveryOnly: true), flush: true);
      if (!_visible) return;
      final saved = await saveFileAs(
        file,
        fileName: 'plana-recovery-${header.id}.json',
        mime: 'application/json',
      );
      if (_visible && saved != null) setState(() => _savedFile = true);
    } finally {
      if (await file.exists()) await file.delete();
      if (await dir.exists()) await dir.delete();
    }
  }

  Future<void> _chooseRecovery() async {
    final result = await FilePicker.platform.pickFiles(type: FileType.any);
    final file = result?.files.singleOrNull;
    if (!_visible || file == null) return;
    setState(() {
      _offline = null;
      _offlineName = null;
    });
    if (file.size > DriveVaultHeader.maxBytes) throw VaultProblem.invalid;
    final header = DriveVaultHeader.parse(
      await readPickedBytes(file),
      recoveryOnly: true,
    );
    if (_visible) {
      setState(() {
        _offline = header;
        _offlineName = file.name;
      });
    }
  }

  bool get _canSubmit => switch (_step) {
    _Step.create => _validPassword,
    _Step.code => _savedCode,
    _Step.unlock => _useCode ? _validCode : _credential.text.isNotEmpty,
    _Step.change =>
      _validPassword && (_useCode ? _validCode : _credential.text.isNotEmpty),
    _Step.recover => _validPassword && _validCode && _offline != null,
    _Step.compatible => true,
    _ => false,
  };

  Future<void> _submit() async {
    if (!_canSubmit) return;
    final repo = widget.repository;
    final settings = widget.settings;
    final scope = widget.scope;
    final password = _password.text;
    final credential = _credential.text;
    final useCode = _useCode;
    switch (_step) {
      case _Step.create:
        final created = await DriveVaultHeader.create(password);
        if (!_visible) return;
        _created = created;
        _go(_Step.code);
      case _Step.code:
        final created = _created!;
        await _commit(() async {
          await repo.create(created.header);
          await settings.enable(scope, created.key);
        });
      case _Step.unlock:
      case _Step.change:
        final change = _step == _Step.change;
        final file = _file!;
        final header = await repo.read(file);
        if (!_visible) return;
        final key = await header.unlock(credential, recovery: useCode);
        await _commit(() async {
          if (change) await repo.replacePassword(file, header, key, password);
          await settings.enable(scope, key);
        });
      case _Step.recover:
        final offline = _offline!;
        final key = await offline.unlock(credential, recovery: true);
        await _commit(() async {
          await repo.recover(offline, key, password);
          await settings.enable(scope, key);
        });
      case _Step.compatible:
        await _commit(() => settings.disable(scope));
      default:
        return;
    }
  }

  void _typed(String _) => setState(() => _error = null);
  void _close() => Navigator.of(context).pop();
  void _back() => _go(_landing);

  Widget _passwordFields() {
    final l = context.l10n;
    final count = _password.text.runes.length;
    final matches = _repeat.text == _password.text;
    final tooShort = count > 0 && count < 12;
    final scheme = context.scheme;
    final (String? statusText, Color? statusColor) =
        _repeat.text.isNotEmpty && !matches
        ? (l.vaultMismatch, scheme.error)
        : tooShort
        ? (l.vaultTooShort(12 - count), scheme.error)
        : _repeat.text.isNotEmpty && matches && count >= 12
        ? (l.vaultMatch, scheme.primary)
        : (null, null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _VaultField(
          key: ValueKey((_step, 'password')),
          controller: _password,
          label: _step == _Step.create
              ? l.vaultSetupPassword
              : l.vaultNewPassword,
          hint: l.vaultPasswordHint,
          badge: '$count / 12',
          badgeState: count >= 12
              ? _BadgeState.ok
              : tooShort
              ? _BadgeState.error
              : _BadgeState.neutral,
          enabled: !_busy,
          onChanged: _typed,
        ),
        const SizedBox(height: 12),
        _VaultField(
          key: ValueKey((_step, 'repeat')),
          controller: _repeat,
          label: _step == _Step.create ? l.vaultSetupRepeat : l.vaultRepeat,
          hint: l.vaultRepeatHint,
          enabled: !_busy,
          onChanged: _typed,
        ),
        if (statusText != null)
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Text(
              statusText,
              style: context.texts.bodySmall!.copyWith(color: statusColor),
            ),
          ),
      ],
    );
  }

  Widget _credentialField({required bool code}) {
    final l = context.l10n;
    return _VaultField(
      key: ValueKey((_step, code)),
      controller: _credential,
      label: code ? l.vaultCode : l.vaultPassword,
      hint: code ? l.vaultCodeHint : null,
      enabled: !_busy,
      onChanged: _typed,
    );
  }

  List<Widget> _content() {
    final l = context.l10n;
    final scheme = context.scheme;
    switch (_step) {
      case _Step.loading:
        return [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              l.readingProgress,
              style: context.texts.bodyMedium!.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ];
      case _Step.missing:
        return [
          _VaultNotice(
            l.vaultMissingBody,
            title: l.vaultMissingTitle,
            danger: true,
          ),
          _VaultPanel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l.vaultNoFile,
                  style: context.texts.bodyMedium!.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  l.vaultSwitchHint,
                  style: context.texts.bodySmall!.copyWith(
                    color: scheme.onSurfaceVariant,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton(
                    onPressed: _enabled ? () => _go(_Step.compatible) : _close,
                    child: Text(
                      _enabled ? l.vaultSwitch : l.vaultContinueCompatible,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ];
      case _Step.create:
        return [
          _VaultNotice(l.vaultFirstBody, title: l.vaultFirstTitle),
          _passwordFields(),
        ];
      case _Step.recover:
        return [
          _VaultSection(
            number: 1,
            title: l.vaultRecoveryStep,
            children: [
              _RecoveryFileTile(
                name: _offlineName,
                onTap: _busy ? null : () => _run(_chooseRecovery),
              ),
              _credentialField(code: true),
            ],
          ),
          _VaultSection(
            number: 2,
            title: l.vaultNewPassStep,
            children: [_passwordFields()],
          ),
        ];
      case _Step.code:
        return [
          _VaultNotice(l.vaultKeepCode),
          _VaultPanel(
            child: Row(
              children: [
                Expanded(
                  child: SelectableText(
                    _created!.code,
                    style: mono(context, size: 14, color: scheme.onSurface),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  tooltip: _copiedCode ? l.copied : l.copy,
                  icon: Icon(
                    _copiedCode ? Icons.check : Icons.copy_outlined,
                    size: 20,
                    color: _copiedCode
                        ? scheme.primary
                        : scheme.onSurfaceVariant,
                  ),
                  onPressed: _busy ? null : _copyCode,
                ),
              ],
            ),
          ),
          _saveButton(),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            title: Text(l.vaultSavedCode, style: context.texts.bodyMedium),
            value: _savedCode,
            onChanged: _busy
                ? null
                : (v) => setState(() => _savedCode = v == true),
          ),
        ];
      case _Step.unlock:
      case _Step.change:
        return [
          _VaultNotice(
            _step == _Step.change ? l.vaultChangeHint : l.vaultIntro,
          ),
          SegmentedButton<bool>(
            showSelectedIcon: false,
            segments: [
              ButtonSegment(value: false, label: Text(l.vaultPassword)),
              ButtonSegment(value: true, label: Text(l.vaultCode)),
            ],
            selected: {_useCode},
            onSelectionChanged: _busy
                ? null
                : (v) => setState(() {
                    _useCode = v.first;
                    _credential.clear();
                    _error = null;
                  }),
          ),
          _credentialField(code: _useCode),
          if (_step == _Step.change) _passwordFields() else _managementLinks(),
        ];
      case _Step.manage:
        return [
          _VaultNotice(l.vaultDeviceHint, title: l.vaultOn),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(44),
            ),
            onPressed: _busy ? null : () => _go(_Step.change),
            icon: const Icon(Icons.key_outlined, size: 18),
            label: Text(l.vaultChange),
          ),
          _saveButton(),
          _managementLinks(),
        ];
      case _Step.compatible:
        return [_VaultNotice(l.vaultSwitchHint, title: l.vaultSwitch)];
      case _Step.error:
        return [
          _VaultNotice(_loadError!, danger: true),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(44),
            ),
            onPressed: _busy
                ? null
                : () {
                    setState(() {
                      _busy = true;
                      _step = _Step.loading;
                    });
                    _load();
                  },
            icon: const Icon(Icons.refresh, size: 18),
            label: Text(l.retry),
          ),
          _managementLinks(),
        ];
    }
  }

  Widget _saveButton() {
    final l = context.l10n;
    return OutlinedButton.icon(
      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(44)),
      onPressed: _busy ? null : () => _run(_saveRecovery),
      icon: Icon(_savedFile ? Icons.check : Icons.save_alt, size: 18),
      label: Text(_savedFile ? l.vaultSavedRecovery : l.vaultSaveRecovery),
    );
  }

  Widget _managementLinks() {
    final l = context.l10n;
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 8,
      children: [
        TextButton(
          onPressed: _busy ? null : () => _go(_Step.recover),
          child: Text(l.vaultRecover),
        ),
        if (_enabled)
          TextButton(
            onPressed: _busy ? null : () => _go(_Step.compatible),
            child: Text(l.vaultSwitch),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final scheme = context.scheme;
    final (title, subtitle, badge) = switch (_step) {
      _Step.create => (
        l.vaultSetupTitle,
        l.vaultSetupSubtitle,
        l.vaultFirstSetup,
      ),
      _Step.missing => (
        l.vaultTitle,
        l.vaultMissingSubtitle,
        l.vaultMissingBadge,
      ),
      _Step.recover => (l.vaultRecoverTitle, l.vaultRecoverSubtitle, null),
      _Step.change => (l.vaultChange, null, null),
      _Step.code => (l.vaultCode, null, null),
      _Step.unlock => (l.vaultUnlock, null, null),
      _ => (l.vaultTitle, null, null),
    };
    final submit = switch (_step) {
      _Step.create => l.vaultSetupAction,
      _Step.code => l.vaultEnable,
      _Step.unlock => l.vaultUnlock,
      _Step.change => l.vaultChange,
      _Step.recover => l.vaultResetAction,
      _Step.compatible => l.vaultSwitch,
      _ => null,
    };
    final subpage = const {
      _Step.recover,
      _Step.change,
      _Step.compatible,
      _Step.code,
    }.contains(_step);
    final danger = _step == _Step.missing;
    final body = _content();
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return PopScope<bool>(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _dismissed = true;
      },
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 12, 8),
                child: Row(
                  children: [
                    if (subpage)
                      IconButton(
                        tooltip: l.previous,
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.arrow_back),
                        onPressed: _busy ? null : _back,
                      )
                    else
                      Icon(
                        danger
                            ? Icons.gpp_maybe_outlined
                            : Icons.lock_outline,
                        size: 20,
                        color: danger ? scheme.error : scheme.primary,
                      ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  title,
                                  style: context.texts.titleMedium!.copyWith(
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              if (badge != null) ...[
                                const SizedBox(width: 8),
                                DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: danger
                                        ? scheme.errorContainer
                                        : scheme.primaryContainer,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 7,
                                      vertical: 2,
                                    ),
                                    child: Text(
                                      badge,
                                      style: context.texts.labelSmall!.copyWith(
                                        color: danger
                                            ? scheme.onErrorContainer
                                            : scheme.onPrimaryContainer,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          if (subtitle != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                subtitle,
                                style: context.texts.bodySmall!.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: l.close,
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: _close,
                    ),
                  ],
                ),
              ),
              if (_busy)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16),
                  child: LinearProgressIndicator(),
                ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final (index, child) in body.indexed) ...[
                        if (index > 0) const SizedBox(height: 12),
                        child,
                      ],
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: _VaultNotice(_error!, danger: true),
                        ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
                child: Row(
                  children: [
                    if (submit == null && _step != _Step.missing)
                      Expanded(
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size.fromHeight(46),
                          ),
                          onPressed: _close,
                          child: Text(l.close),
                        ),
                      )
                    else ...[
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(84, 46),
                        ),
                        onPressed: _close,
                        child: Text(l.cancel),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _step == _Step.missing
                            ? FilledButton.icon(
                                style: FilledButton.styleFrom(
                                  minimumSize: const Size.fromHeight(46),
                                ),
                                onPressed: () => _go(_Step.recover),
                                icon: const Icon(
                                  Icons.folder_open_outlined,
                                  size: 18,
                                ),
                                label: Text(
                                  l.vaultRecover,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              )
                            : FilledButton(
                                style: FilledButton.styleFrom(
                                  minimumSize: const Size.fromHeight(46),
                                ),
                                onPressed: !_busy && _canSubmit
                                    ? () => _run(_submit)
                                    : null,
                                child: Text(
                                  submit!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _VaultPanel extends StatelessWidget {
  const _VaultPanel({required this.child, this.danger = false});

  final Widget child;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = context.scheme;
    final accent = danger ? c.error : c.primary;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: Color.alphaBlend(
          accent.withValues(alpha: danger ? .08 : .05),
          c.surfaceContainer,
        ),
        border: Border.all(
          color: danger
              ? c.error.withValues(alpha: .32)
              : c.outlineVariant.withValues(alpha: .45),
        ),
        borderRadius: BorderRadius.circular(14),
      ),
      child: child,
    );
  }
}

class _VaultNotice extends StatelessWidget {
  const _VaultNotice(this.text, {this.title, this.danger = false});

  final String text;
  final String? title;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = context.scheme;
    return _VaultPanel(
      danger: danger,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (title != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                title!,
                style: context.texts.bodyMedium!.copyWith(
                  fontWeight: FontWeight.w700,
                  color: danger ? c.error : c.onSurface,
                ),
              ),
            ),
          Text(
            text,
            style: context.texts.bodySmall!.copyWith(
              height: 1.5,
              color: danger ? c.onSurface : c.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

enum _BadgeState { neutral, ok, error }

class _VaultField extends StatefulWidget {
  const _VaultField({
    super.key,
    required this.controller,
    required this.label,
    required this.enabled,
    required this.onChanged,
    this.hint,
    this.badge,
    this.badgeState = _BadgeState.neutral,
  });

  final TextEditingController controller;
  final String label;
  final String? hint;
  final String? badge;
  final _BadgeState badgeState;
  final bool enabled;
  final ValueChanged<String> onChanged;

  @override
  State<_VaultField> createState() => _VaultFieldState();
}

class _VaultFieldState extends State<_VaultField> {
  bool _visible = false;

  @override
  Widget build(BuildContext context) {
    final c = context.scheme;
    final l = context.l10n;
    final shape = OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: BorderSide(color: c.outlineVariant),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: ExcludeSemantics(
                child: Text(
                  widget.label,
                  style: context.texts.labelLarge!.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            if (widget.badge != null)
              DecoratedBox(
                decoration: BoxDecoration(
                  color: switch (widget.badgeState) {
                    _BadgeState.ok => c.primaryContainer,
                    _BadgeState.error => c.errorContainer,
                    _BadgeState.neutral => c.surfaceContainerHighest,
                  },
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 1.5,
                  ),
                  child: Text(
                    widget.badge!,
                    style: context.texts.labelSmall!.copyWith(
                      color: switch (widget.badgeState) {
                        _BadgeState.ok => c.onPrimaryContainer,
                        _BadgeState.error => c.onErrorContainer,
                        _BadgeState.neutral => c.onSurfaceVariant,
                      },
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Semantics(
          label: widget.label,
          child: TextField(
            controller: widget.controller,
            enabled: widget.enabled,
            obscureText: !_visible,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            onChanged: widget.onChanged,
            decoration: InputDecoration(
              hintText: widget.hint,
              hintStyle: context.texts.bodySmall!.copyWith(
                color: c.onSurfaceVariant,
              ),
              filled: true,
              fillColor: c.surfaceContainerHigh,
              isDense: true,
              border: shape,
              enabledBorder: shape,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 12,
              ),
              suffixIcon: TextButton(
                onPressed: widget.enabled
                    ? () => setState(() => _visible = !_visible)
                    : null,
                child: Text(_visible ? l.hide : l.show),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _VaultSection extends StatelessWidget {
  const _VaultSection({
    required this.number,
    required this.title,
    required this.children,
  });

  final int number;
  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = context.scheme;
    return _VaultPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              CircleAvatar(
                radius: 11,
                backgroundColor: c.primaryContainer,
                foregroundColor: c.onPrimaryContainer,
                child: Text(
                  '$number',
                  style: context.texts.labelMedium!.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: context.texts.bodyMedium!.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          for (final child in children) ...[const SizedBox(height: 10), child],
        ],
      ),
    );
  }
}

class _RecoveryFileTile extends StatelessWidget {
  const _RecoveryFileTile({required this.name, required this.onTap});

  final String? name;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.scheme;
    final l = context.l10n;
    return CustomPaint(
      foregroundPainter: DashedBorderPainter(c.primary.withValues(alpha: .55)),
      child: Material(
        color: c.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: c.primary.withValues(alpha: .1),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Icon(
                    name == null
                        ? Icons.folder_open_outlined
                        : Icons.description_outlined,
                    color: c.primary,
                    size: 19,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        name ?? l.vaultChooseFile,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.bodyMedium!.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        l.vaultRecoveryFileHint,
                        style: context.texts.bodySmall!.copyWith(
                          color: c.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: c.primary.withValues(alpha: .1),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    child: Text(
                      l.vaultBrowse,
                      style: context.texts.labelMedium!.copyWith(
                        color: c.primary,
                        fontWeight: FontWeight.w700,
                      ),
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
}
