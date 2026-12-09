import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plana_app/core/net/google_drive.dart';
import 'package:plana_app/core/store/prefs_store.dart';
import 'package:plana_app/features/inspiration/tag_library.dart';
import 'package:plana_app/features/inspiration/tag_models.dart';
import 'package:plana_app/features/profile/drive_backup.dart';
import 'package:plana_app/features/profile/drive_crypto.dart';
import 'package:plana_app/features/profile/drive_vault.dart';
import 'package:plana_app/features/profile/drive_vault_sheet.dart';
import 'package:plana_app/features/profile/local_backup.dart';
import 'package:plana_app/features/vibe_library/vibe_library.dart';
import 'package:plana_app/l10n/l10n.dart';

class _SyntheticDriveAuth extends GoogleDriveAuth {
  @override
  Future<String> token({bool interactive = false}) async => 'test-credential';
}

class _Library extends TagLibrary {
  _Library(this.initial);

  final List<TagEntry> initial;

  @override
  Future<TagLibraryState> build() async {
    await super.build();
    return TagLibraryState(entries: initial);
  }
}

/// 内存里的云端硬盘隐藏数据区。
class _FakeDrive implements DriveClient {
  final files =
      <String, ({String name, Uint8List bytes, Map<String, String> props})>{};
  final created = <String>[];
  Future<void> Function(String name)? onCreate;
  Future<void> Function()? onList;
  bool closed = false;
  var _next = 0;

  @override
  void close() => closed = true;

  @override
  Future<List<DriveFile>> list({String? nameContains}) async {
    await onList?.call();
    return [
      for (final e in files.entries)
        if (nameContains == null || e.value.name.contains(nameContains))
          (
            id: e.key,
            name: e.value.name,
            size: e.value.bytes.length,
            props: e.value.props,
          ),
    ];
  }

  @override
  Future<int?> free() async => null;

  @override
  Future<String> createBytes(
    String name,
    Uint8List bytes, {
    String mime = 'application/octet-stream',
    Map<String, String>? props,
    void Function(int sent)? onSent,
  }) async {
    await Future<void>.delayed(const Duration(milliseconds: 2));
    final id = 'f${_next++}';
    files[id] = (name: name, bytes: bytes, props: props ?? const {});
    created.add(name);
    await onCreate?.call(name);
    onSent?.call(bytes.length);
    return id;
  }

  @override
  Future<String> createFile(
    String name,
    File file, {
    String mime = 'application/octet-stream',
    void Function(int sent)? onSent,
  }) async => createBytes(name, await file.readAsBytes(), onSent: onSent);

  @override
  Future<Uint8List> download(String id) async => files[id]!.bytes;

  @override
  Future<void> replaceEnvelope(
    String id,
    Uint8List expected,
    Uint8List next,
  ) async {
    final old = files[id]!;
    if (base64.encode(old.bytes) != base64.encode(expected)) {
      throw const DriveException('changed', status: 412);
    }
    files[id] = (name: old.name, bytes: next, props: old.props);
  }

  @override
  Future<void> delete(String id) async => files.remove(id);

  List<String> names(String prefix) => [
    for (final f in files.values)
      if (f.name.startsWith(prefix)) f.name,
  ];

  Future<void> peer(Map<String, dynamic> sections) async {
    final times = [
      DateTime.now().millisecondsSinceEpoch,
      for (final n in names('backup_')) int.parse(n.substring(7, n.length - 5)),
    ]..sort();
    final body = {
      'identifier': kLocalBackupIdentifier,
      'version': 1,
      'createdAt': '2026-12-09',
      ...sections,
    };
    await createBytes(
      'backup_${times.last + 1}.json',
      utf8.encode(jsonEncode(body)),
    );
  }
}

class _RecoveryFilePicker extends FilePicker {
  PlatformFile? file;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    return file == null ? null : FilePickerResult([file!]);
  }
}

class _DelayedModeSettings extends DriveVaultSettings {
  _DelayedModeSettings(PrefsStore prefs)
    : super(prefs, const FlutterSecureStorage());

  final written = Completer<void>();
  int calls = 0;

  @override
  String? selected(String scope) => 'previous-vault';

  @override
  Future<String?> active(String scope) async => selected(scope);

  @override
  Future<void> disable(String scope) {
    calls++;
    return written.future;
  }
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() ready, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!ready()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Timed out waiting for condition');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump(const Duration(milliseconds: 25));
  }
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('plana_drive');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => root.path,
        );
  });

  tearDown(() {
    try {
      root.deleteSync(recursive: true);
    } catch (_) {}
  });

  ProviderContainer containerWith(
    List<TagEntry> entries,
    _FakeDrive drive, {
    String scope = 'test',
    DriveVaultSettings? vaults,
  }) {
    final c = ProviderContainer(
      overrides: [
        tagLibraryProvider.overrideWith(() => _Library(entries)),
        driveBackupProvider.overrideWith(
          (ref) => DriveBackup(
            ref,
            client: (_) => drive,
            syncScope: scope,
            vaults: vaults,
          ),
        ),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  TagEntry item(String id, [String? name]) => TagEntry(
    id: id,
    category: TagCategory.character,
    name: name ?? id,
    positive: 'prompt $id',
  );

  Map<String, dynamic> peerTags(List<Map<String, dynamic>> rows) => {
    'inspiration': {
      'categories': {'character': rows},
      'custom': {'defs': [], 'items': {}, 'order': [], 'hidden': []},
      'pools': {},
      'codex_favorites': [],
    },
  };

  Future<Map<String, dynamic>> cloudTags(DriveBackup backup) async {
    final snap = (await backup.snapshot())!;
    snap.drive.close();
    return {
      for (final row in snap.inspiration!['categories']['character'] as List)
        row['id'] as String: row,
    };
  }

  Future<void> sync(
    DriveBackup backup, {
    bool tags = true,
    bool vibes = false,
    bool overwrite = false,
  }) async {
    await backup.backup(
      await backup.plan(),
      inspiration: tags,
      vibes: vibes,
      overwrite: overwrite,
    );
  }

  Future<DriveVaultSettings> deviceSettings(String device) async {
    final dir = await Directory('${root.path}/$device').create();
    return DriveVaultSettings(
      await PrefsStore.open(dir, legacyRead: (_) async => null),
      const FlutterSecureStorage(),
    );
  }

  test('replaceEnvelope 使用 Drive v2 ETag 条件替换并处理 412 冲突', () async {
    final original = Uint8List.fromList([1, 2]);
    final replacement = Uint8List.fromList([3, 4]);
    var version = '"first"';
    var conflict = false;
    var writes = 0;
    Uint8List stored = original;
    final server = MockClient((request) async {
      final uri = request.url;
      if (request.method == 'GET' && uri.path == '/drive/v2/files/header') {
        expect(uri.queryParameters['fields'], 'etag');
        return http.Response(jsonEncode({'etag': version}), 200);
      }
      if (request.method == 'GET' && uri.path == '/drive/v3/files/header') {
        expect(uri.queryParameters['alt'], 'media');
        return http.Response.bytes(stored, 200);
      }
      expect(request.method, 'PUT');
      expect(uri.path, '/upload/drive/v2/files/header');
      expect(uri.queryParameters, {
        'uploadType': 'media',
        'newRevision': 'false',
      });
      expect(request.headers['If-Match'], version);
      writes++;
      if (conflict) return http.Response('{}', 412);
      stored = request.bodyBytes;
      version = '"second"';
      return http.Response('{}', 200);
    });
    final c = ProviderContainer(
      overrides: [
        googleDriveAuthProvider.overrideWith(_SyntheticDriveAuth.new),
      ],
    );
    addTearDown(c.dispose);
    final drive = DriveClient(
      c.read(googleDriveAuthProvider.notifier),
      httpClient: server,
    );
    try {
      await drive.replaceEnvelope('header', original, replacement);
      expect(stored, replacement);
      final stale = throwsA(
        isA<DriveException>().having((e) => e.status, 'status', 412),
      );
      await expectLater(
        drive.replaceEnvelope('header', original, original),
        stale,
      );
      expect(writes, 1);
      conflict = true;
      await expectLater(
        drive.replaceEnvelope('header', replacement, original),
        stale,
      );
      expect(stored, replacement);
    } finally {
      drive.close();
    }
  });

  Future<void> openVault(
    WidgetTester tester,
    _FakeDrive drive,
    DriveVaultSettings settings, {
    void Function(bool)? onResult,
    bool settle = true,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('zh'),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              key: const Key('open'),
              onPressed: () async {
                final changed = await DriveVaultSheet.show(
                  context,
                  repository: DriveVaultRepository(drive),
                  settings: settings,
                  scope: 'test',
                );
                onResult?.call(changed);
              },
              child: Text(context.l10n.vaultTitle),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const Key('open')));
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }
  }

  testWidgets('首次建库校验口令长度与一致,点击遮罩关闭不落盘', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final drive = _FakeDrive();
    final settings = DriveVaultSettings(
      PrefsStore.emptyForTest(root),
      const FlutterSecureStorage(),
    );
    bool? result;
    await openVault(tester, drive, settings, onResult: (v) => result = v);
    expect(find.text(l10nNow.vaultFirstSetup), findsOneWidget);
    final fields = find.byType(TextField);
    final action = find.widgetWithText(FilledButton, l10nNow.vaultSetupAction);
    expect(fields, findsNWidgets(2));
    expect(tester.widget<FilledButton>(action).onPressed, isNull);
    await tester.enterText(fields.first, '12345678');
    await tester.enterText(fields.last, '12345678');
    await tester.pump();
    expect(find.text('8 / 12'), findsOneWidget);
    expect(find.text(l10nNow.vaultTooShort(4)), findsOneWidget);
    expect(find.text(l10nNow.vaultMatch), findsNothing);
    expect(tester.widget<FilledButton>(action).onPressed, isNull);
    const secret = '🐈🐈🐈🐈🐈🐈🐈🐈🐈🐈🐈🐈';
    await tester.enterText(fields.first, secret);
    await tester.enterText(fields.last, 'different-password');
    await tester.pump();
    expect(find.text('12 / 12'), findsOneWidget);
    expect(find.text(l10nNow.vaultMismatch), findsOneWidget);
    expect(tester.widget<FilledButton>(action).onPressed, isNull);
    await tester.enterText(fields.last, secret);
    await tester.pump();
    expect(find.text(l10nNow.vaultMatch), findsOneWidget);
    expect(tester.widget<FilledButton>(action).onPressed, isNotNull);
    await tester.tap(find.widgetWithText(TextButton, l10nNow.show).first);
    await tester.pump();
    expect(tester.widget<TextField>(fields.first).obscureText, isFalse);
    expect(tester.widget<TextField>(fields.last).obscureText, isTrue);
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(result, isFalse);
    expect(find.byType(DriveVaultSheet), findsNothing);
    expect(settings.selected('test'), isNull);
    expect(drive.created, isEmpty);
  });

  testWidgets('缺少密钥文件时可跳转离线恢复、返回提示或继续兼容模式', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final drive = _FakeDrive();
    drive.files['preview'] = (
      name: 'ep_${'a' * 32}_${'b' * 64}',
      bytes: Uint8List(1),
      props: {},
    );
    final settings = DriveVaultSettings(
      PrefsStore.emptyForTest(root),
      const FlutterSecureStorage(),
    );
    await openVault(tester, drive, settings);
    expect(find.text(l10nNow.vaultMissingTitle), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, l10nNow.vaultRecover));
    await tester.pumpAndSettle();
    expect(find.text(l10nNow.vaultRecoverTitle), findsOneWidget);
    expect(find.text(l10nNow.vaultRecoveryStep), findsOneWidget);
    expect(find.text(l10nNow.vaultNewPassStep), findsOneWidget);
    expect(find.byType(TextField), findsNWidgets(3));
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, l10nNow.vaultResetAction),
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.byTooltip(l10nNow.previous));
    await tester.pumpAndSettle();
    expect(find.text(l10nNow.vaultMissingTitle), findsOneWidget);
    await tester.tap(
      find.widgetWithText(TextButton, l10nNow.vaultContinueCompatible),
    );
    await tester.pumpAndSettle();
    expect(find.byType(DriveVaultSheet), findsNothing);
    expect(drive.files.keys, ['preview']);
  });

  testWidgets('离线恢复拒绝损坏文件,接受合法恢复文件与恢复码并重设同库口令', (tester) async {
    await tester.binding.setSurfaceSize(const Size(369, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    FlutterSecureStorage.setMockInitialValues({});
    final drive = _FakeDrive(), repo = DriveVaultRepository(drive);
    final settings = DriveVaultSettings(
      PrefsStore.emptyForTest(root),
      const FlutterSecureStorage(),
    );
    final created = (await tester.runAsync(
      () => DriveVaultHeader.create('sample old passphrase'),
    ))!;
    final manifest = created.key.manifestName(1);
    drive.files['snapshot'] = (
      name: manifest,
      bytes: await created.key.encrypt(manifest, [1, 2, 3]),
      props: {},
    );
    final bytes = created.header.encode(recoveryOnly: true);
    final file = PlatformFile(
      name: 'plana-recovery-sample.json',
      size: bytes.length,
      bytes: bytes,
    );
    final picker = _RecoveryFilePicker()..file = file;
    FilePicker.platform = picker;
    bool? result;
    await openVault(tester, drive, settings, onResult: (v) => result = v);
    await tester.tap(find.widgetWithText(FilledButton, l10nNow.vaultRecover));
    await tester.pumpAndSettle();
    final browse = find.text(l10nNow.vaultBrowse);
    await tester.tap(browse);
    await tester.pumpAndSettle();
    expect(find.text(file.name), findsOneWidget);
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), created.code.toLowerCase());
    await tester.enterText(fields.at(1), 'a new sample passphrase');
    await tester.enterText(fields.at(2), 'a new sample passphrase');
    await tester.pump();
    final submit = find.widgetWithText(FilledButton, l10nNow.vaultResetAction);
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
    picker.file = PlatformFile(
      name: 'malformed.json',
      size: 2,
      bytes: Uint8List.fromList([123, 125]),
    );
    await tester.ensureVisible(browse);
    await tester.tap(browse);
    await tester.pumpAndSettle();
    expect(find.text(file.name), findsNothing);
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    expect(find.text(l10nNow.vaultInvalid), findsOneWidget);
    picker.file = file;
    await tester.ensureVisible(browse);
    await tester.tap(browse);
    await tester.pumpAndSettle();
    expect(find.text(file.name), findsOneWidget);
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
    await tester.tap(submit);
    await _pumpUntil(tester, () => result != null);
    expect(result, isTrue);
    expect(settings.selected('test'), created.key.id);
    expect(drive.created, [DriveVaultRepository.headerName]);
    final envelope = await repo.read((await repo.headers()).single);
    final unlocked = await tester.runAsync(
      () => envelope.unlock('a new sample passphrase'),
    );
    expect(unlocked?.id, created.key.id);
  });

  testWidgets('加载密钥文件卡住时点击遮罩可干净关闭并释放客户端', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final settings = DriveVaultSettings(
      PrefsStore.emptyForTest(root),
      const FlutterSecureStorage(),
    );
    final gate = Completer<void>(), drive = _FakeDrive();
    drive.onList = () => gate.future;
    bool? result;
    await openVault(
      tester,
      drive,
      settings,
      settle: false,
      onResult: (v) => result = v,
    );
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(result, isFalse);
    expect(drive.closed, isTrue);
    expect(find.byKey(const Key('open')), findsOneWidget);
    gate.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(drive.created, isEmpty);
  });

  testWidgets('已提交模式切换期间关闭弹层仍保持客户端存活至写入完成', (tester) async {
    final settings = _DelayedModeSettings(PrefsStore.emptyForTest(root));
    final drive = _FakeDrive();
    bool? result;
    await openVault(tester, drive, settings, onResult: (v) => result = v);
    await tester.tap(find.widgetWithText(TextButton, l10nNow.vaultSwitch));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, l10nNow.vaultSwitch));
    await tester.pump();
    expect(settings.calls, 1);
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(find.byType(DriveVaultSheet), findsNothing);
    expect(result, isNull);
    expect(drive.closed, isFalse);
    settings.written.complete();
    await tester.pumpAndSettle();
    expect(result, isTrue);
    expect(drive.closed, isTrue);
    expect(find.byKey(const Key('open')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('密钥库探测忽略兼容备份与无关文件', () async {
    final drive = _FakeDrive();
    for (final name in [
      'backup_123.json',
      'p_${'a' * 64}',
      'web_notes.json',
      'ep_notes',
    ]) {
      drive.files[name] = (name: name, bytes: Uint8List(0), props: {});
    }
    expect(await DriveVaultRepository(drive).discover(null), isNull);
  });

  test('普通设置文件丢失后仍保持加密模式不回退明文上传', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final drive = _FakeDrive(), repo = DriveVaultRepository(drive);
    final old = await deviceSettings('old');
    final created = await DriveVaultHeader.create('device-memory-test');
    await repo.create(created.header);
    await old.enable('test', created.key);
    final fresh = await deviceSettings('new-preferences');
    expect(fresh.selected('test'), isNull);
    final backup = containerWith(
      [item('private')],
      drive,
      vaults: fresh,
    ).read(driveBackupProvider);
    await sync(backup);
    expect(fresh.selected('test'), created.key.id);
    expect(drive.names('backup_'), isEmpty);
    expect(drive.names('eb_'), hasLength(1));
    await fresh.disable('test');
    expect(await fresh.active('test'), isNull);
  });

  test('加密备份与兼容模式完全隔离,不泄露明文元数据,篡改被拒且可在新设备完整恢复', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final drive = _FakeDrive(), repo = DriveVaultRepository(drive);
    final settings = await deviceSettings('first');
    final pic = File('${root.path}/local.png')..writeAsBytesSync([8, 3, 5, 1]);
    final c = containerWith(
      [
        item('secret-card').copyWith(previews: [pic.path]),
      ],
      drive,
      vaults: settings,
    );
    final backup = c.read(driveBackupProvider);
    await c.read(vibeLibraryProvider.notifier).importVibeRaws([
      {'id': 'secret-vibe', 'name': 'secret-vibe', 'encodings': {}},
    ]);
    await drive.peer(peerTags([encodeBackupEntry(item('compat-only'))]));
    final made = await DriveVaultHeader.create('correct passphrase');
    await repo.create(made.header);
    await settings.enable('test', made.key);
    for (var i = 0; i < 4; i++) {
      await sync(backup, vibes: true);
    }
    expect(drive.names('eb_'), hasLength(3));
    expect(drive.names('ep_'), hasLength(1));
    expect(drive.names('ev_'), hasLength(1));
    expect(drive.names('backup_'), hasLength(1));
    expect((await cloudTags(backup)).keys, ['secret-card']);
    final sha = sha256.convert(await pic.readAsBytes()).toString();
    for (final f in drive.files.values.where(
      (f) => f.name.startsWith('e') && f.name != 'evault.json',
    )) {
      expect(f.props, isEmpty);
      expect(f.name, isNot(contains(sha)));
      final bytes = latin1.decode(f.bytes);
      for (final term in ['secret-card', 'secret-vibe', sha]) {
        expect(bytes, isNot(contains(term)));
      }
      expect(bytes, startsWith('PVE1'));
    }
    final status = await backup.status();
    expect(status.tags?.count, 1);
    expect(status.vibes?.count, 1);

    // 模拟兼容端多次清理不影响加密区对象
    for (var i = 0; i < 4; i++) {
      await drive.peer(peerTags([]));
      final manifests =
          drive.files.entries
              .where(
                (e) => RegExp(r'^backup_[0-9]+\.json$').hasMatch(e.value.name),
              )
              .toList()
            ..sort((a, b) => b.value.name.compareTo(a.value.name));
      for (final old in manifests.skip(3)) {
        await drive.delete(old.key);
      }
      drive.files.removeWhere(
        (_, f) => f.name.startsWith('p_') || f.name.startsWith('v_'),
      );
    }

    final second = await deviceSettings('second');
    final freshRoot = await Directory('${root.path}/fresh-profile').create();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => freshRoot.path,
        );
    await pic.delete();
    final read = await repo.read(repo.choose(await repo.headers())!);
    await second.enable('new-device', await read.unlock('correct passphrase'));
    final fresh = containerWith([], drive, scope: 'new-device', vaults: second);
    final restored = fresh.read(driveBackupProvider);
    final preview = drive.files.entries.singleWhere(
      (e) => e.value.name.startsWith('ep_'),
    );
    final damaged = Uint8List.fromList(preview.value.bytes)..[16] ^= 1;
    drive.files[preview.key] = (
      name: preview.value.name,
      bytes: damaged,
      props: preview.value.props,
    );
    await expectLater(
      restored.restore(
        (await restored.snapshot())!,
        inspiration: true,
        vibes: true,
      ),
      throwsA(VaultProblem.unlockFailed),
    );
    expect(
      await fresh.read(tagLibraryProvider.future).then((s) => s.entries),
      isEmpty,
    );
    expect(await fresh.read(vibeLibraryProvider.future), isEmpty);

    drive.files[preview.key] = preview.value;
    await restored.restore(
      (await restored.snapshot())!,
      inspiration: true,
      vibes: true,
    );
    final entry = fresh.read(tagLibraryProvider).requireValue.entries.single;
    expect(entry.id, 'secret-card');
    expect(File(entry.previews.single).readAsBytesSync(), [8, 3, 5, 1]);
    expect(
      fresh.read(vibeLibraryProvider).requireValue.single.id,
      'secret-vibe',
    );
    await second.disable('new-device');
    expect((await cloudTags(restored)).keys, isEmpty);
    expect(drive.names('eb_'), hasLength(3));
  });

  test('云端密钥文件丢失后可用离线恢复文件重建而不重传附件', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final drive = _FakeDrive();
    final repo = DriveVaultRepository(drive);
    final settings = await deviceSettings('phone');
    final c = containerWith([item('private')], drive, vaults: settings);
    final backup = c.read(driveBackupProvider);
    final created = await DriveVaultHeader.create('long old passphrase');
    await repo.create(created.header);
    await settings.enable('test', created.key);
    await sync(backup);
    final offline = DriveVaultHeader.parse(
      created.header.encode(recoveryOnly: true),
      recoveryOnly: true,
    );
    await expectLater(
      offline.unlock('wrong', recovery: true),
      throwsA(VaultProblem.unlockFailed),
    );
    await repo.replacePassword(
      repo.choose(await repo.headers())!,
      created.header,
      created.key,
      'new first passphrase',
    );
    await expectLater(
      repo.replacePassword(
        repo.choose(await repo.headers())!,
        created.header,
        created.key,
        'stale password',
      ),
      throwsA(VaultProblem.changed),
    );
    await drive.delete(repo.choose(await repo.headers())!.id);
    await expectLater(backup.plan(), throwsA(isA<DriveException>()));
    expect(drive.names('backup_'), isEmpty);
    await expectLater(
      repo.create((await DriveVaultHeader.create('another vault')).header),
      throwsA(VaultProblem.missing),
    );
    final key = await offline.unlock(created.code, recovery: true);
    drive.created.clear();
    await repo.recover(offline, key, 'recovered new password');
    expect(drive.created, ['evault.json']);
    final repaired = await repo.read(repo.choose(await repo.headers())!);
    await expectLater(
      repaired.unlock('long old passphrase'),
      throwsA(VaultProblem.unlockFailed),
    );
    expect((await repaired.unlock('recovered new password')).id, key.id);
    expect((await cloudTags(backup)).keys, ['private']);
  });

  test('从兼容备份导入不写明文区,模式切换后的旧 plan 拒绝发布', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final drive = _FakeDrive(), settings = await deviceSettings('dual');
    final c = containerWith([item('local')], drive, vaults: settings);
    final backup = c.read(driveBackupProvider);
    await drive.peer(peerTags([encodeBackupEntry(item('compat'))]));
    final stale = await backup.plan();
    final vault = await DriveVaultHeader.create('compatibility test');
    await backup.vaultRepository().create(vault.header);
    await settings.enable('test', vault.key);
    await expectLater(
      backup.backup(stale, inspiration: true, vibes: false),
      throwsA(isA<DriveException>()),
    );
    expect(await backup.snapshot(), isNull);
    final original = Map.of(drive.files);
    await backup.restore(
      (await backup.snapshot(fromCompatible: true))!,
      inspiration: true,
      vibes: false,
    );
    expect(drive.files, original);
    await sync(backup);
    expect((await cloudTags(backup)).keys, unorderedEquals(['local', 'compat']));
    final compat = await backup.snapshot(fromCompatible: true);
    expect(DriveBackup.entryCount(compat!), 1);
    compat.drive.close();
  });

  test('双端各自新增内容智能合并并回落本机,预览只下载一次', () async {
    final drive = _FakeDrive();
    final data = Uint8List.fromList([8, 14, 21]);
    final sha = sha256.convert(data).toString();
    await drive.createBytes('p_$sha', data);
    final row = encodeBackupEntry(item('remote'))
      ..['preview'] = previewRef(sha)
      ..['previews'] = [previewRef(sha)];
    await drive.peer(peerTags([row, encodeBackupEntry(item('shared'))]));
    final c = containerWith([item('local'), item('shared')], drive);
    final backup = c.read(driveBackupProvider);
    drive.created.clear();
    await sync(backup);
    expect(
      (await cloudTags(backup)).keys,
      unorderedEquals(['local', 'remote', 'shared']),
    );
    final local = c.read(tagLibraryProvider).requireValue.entries;
    final imported = local.singleWhere((e) => e.id == 'remote');
    expect(File(imported.previews.single).readAsBytesSync(), data);
    expect(drive.created.where((n) => n.startsWith('p_')), isEmpty);
    await sync(backup);
    expect(c.read(tagLibraryProvider).requireValue.entries, hasLength(3));
    final snap = (await backup.snapshot())!;
    snap.drive.close();
    expect(snap.body['identifier'], kLocalBackupIdentifier);
    expect(snap.body['version'], 1);
    expect(snap.body.containsKey('deleted'), isFalse);
    expect(drive.names('p_'), hasLength(1));
  });

  test('本机删除跨重启生效,远端删除保留本机副本并在再编辑后重新上传', () async {
    final drive = _FakeDrive();
    final entries = [item('drop'), item('keep'), item('remoteDeleted')];
    final c = containerWith(entries, drive);
    final backup = c.read(driveBackupProvider);
    await sync(backup);
    await c.read(tagLibraryProvider.notifier).remove('drop');
    await drive.peer(
      peerTags([encodeBackupEntry(item('drop')), encodeBackupEntry(item('keep'))]),
    );
    await sync(backup);
    expect((await cloudTags(backup)).keys, ['keep']);
    expect(
      c.read(tagLibraryProvider).requireValue.entries.map((e) => e.id),
      contains('remoteDeleted'),
    );
    final next = containerWith(
      c.read(tagLibraryProvider).requireValue.entries,
      drive,
    );
    final reopened = next.read(driveBackupProvider);
    await drive.peer(
      peerTags([encodeBackupEntry(item('drop')), encodeBackupEntry(item('keep'))]),
    );
    await sync(reopened);
    expect((await cloudTags(reopened)).keys, ['keep']);
    await next
        .read(tagLibraryProvider.notifier)
        .upsert(item('remoteDeleted', 'Edited again'));
    await sync(reopened);
    expect(
      (await cloudTags(reopened))['remoteDeleted']['name'],
      'Edited again',
    );
  });

  test('远端单方修改同步回本机,双端同改以本机为准,账本按账号隔离', () async {
    final drive = _FakeDrive();
    final c = containerWith([item('id')], drive);
    final backup = c.read(driveBackupProvider);
    await sync(backup);
    await drive.peer(peerTags([encodeBackupEntry(item('id', 'peer edit'))]));
    await sync(backup);
    expect(
      c.read(tagLibraryProvider).requireValue.entries.single.name,
      'peer edit',
    );
    await c
        .read(tagLibraryProvider.notifier)
        .upsert(item('id', 'local edit'));
    await drive.peer(
      peerTags([encodeBackupEntry(item('id', 'new peer edit'))]),
    );
    await sync(backup);
    expect((await cloudTags(backup))['id']['name'], 'local edit');
    await c.read(tagLibraryProvider.notifier).remove('id');
    await sync(backup);
    final otherDrive = _FakeDrive();
    await otherDrive.peer(
      peerTags([encodeBackupEntry(item('id', 'local edit'))]),
    );
    final empty = containerWith([], otherDrive, scope: 'other-account');
    await sync(empty.read(driveBackupProvider));
    expect(
      empty.read(tagLibraryProvider).requireValue.entries.single.id,
      'id',
    );
  });

  test('上传期间并发新清单会被合并,覆盖模式仅替换所选块', () async {
    final drive = _FakeDrive();
    final file = File('${root.path}/picture.png')
      ..writeAsBytesSync([1, 2, 3, 4]);
    final local = item('local').copyWith(previews: [file.path]);
    final c = containerWith([local], drive);
    final backup = c.read(driveBackupProvider);
    final plan = await backup.plan();
    drive.onCreate = (name) async {
      if (!name.startsWith('p_')) return;
      drive.onCreate = null;
      await drive.peer({
        ...peerTags([encodeBackupEntry(item('new-peer'))]),
        'vibes': [],
        'vibesAt': 33,
      });
    };
    await backup.backup(plan, inspiration: true, vibes: false);
    expect(
      (await cloudTags(backup)).keys,
      unorderedEquals(['local', 'new-peer']),
    );
    await drive.peer({
      ...peerTags([encodeBackupEntry(item('peer-only'))]),
      'vibes': [],
      'vibesAt': 33,
    });
    await sync(backup, overwrite: true);
    expect(
      (await cloudTags(backup)).keys,
      unorderedEquals(['local', 'new-peer']),
    );
    final snap = (await backup.snapshot())!;
    snap.drive.close();
    expect(snap.body['vibesAt'], 33);
    expect(drive.names('p_'), hasLength(1));
  });

  test('兼容旧 Vibe 按内容复用去重,新 Vibe 使用规范化 SHA-256 指纹', () async {
    final drive = _FakeDrive();
    final c = containerWith([], drive), backup = c.read(driveBackupProvider);
    final lib = c.read(vibeLibraryProvider.notifier);
    Map<String, dynamic> raw(String id) => {
      'id': id,
      'name': id,
      'encodings': {},
      'importInfo': {'strength': 1.0},
    };
    final shared = raw('shared'), newPeer = raw('from-peer');
    await lib.importVibeRaws([shared, raw('from-local')]);
    final rows = <Map<String, dynamic>>[];
    for (final v in [shared, newPeer]) {
      final id = v['id'] as String, key = 'old-mobile-$id';
      final bytes = utf8.encode(jsonEncode(v));
      await drive.createBytes('v_$key', bytes);
      rows.add({'id': id, 'name': id, 'key': key, 'bytes': bytes.length});
    }
    await drive.peer({'vibes': rows});
    drive.created.clear();
    final plan = await backup.plan();
    expect(plan.vibesToSend, hasLength(1));
    await backup.backup(plan, inspiration: false, vibes: true);
    final snap = (await backup.snapshot())!;
    snap.drive.close();
    expect(
      snap.vibes.map((row) => row['id']),
      unorderedEquals(['from-peer', 'shared', 'from-local']),
    );
    expect(
      snap.vibes.singleWhere((row) => row['id'] == 'shared')['key'],
      'old-mobile-shared',
    );
    expect(
      snap.vibes.singleWhere((row) => row['id'] == 'from-local')['key'],
      matches(RegExp(r'^[a-f0-9]{64}$')),
    );
    expect(
      c.read(vibeLibraryProvider).requireValue.map((v) => v.id),
      contains('from-peer'),
    );
    expect(drive.created.where((name) => name.startsWith('v_')), hasLength(1));
    final e = c
        .read(vibeLibraryProvider)
        .requireValue
        .singleWhere((v) => v.id == 'from-local');
    await lib.fileOf(e).setLastModified(DateTime(2025));
    await sync(backup, tags: false, vibes: true);
    expect(drive.created.where((n) => n.startsWith('v_')), hasLength(1));
  });

  test('损坏预览在发布前中止,修复后重试成功;损坏本地 Vibe 不覆盖云端', () async {
    final drive = _FakeDrive();
    final c = containerWith([item('local')], drive);
    final backup = c.read(driveBackupProvider);
    final data = Uint8List.fromList([1, 4, 9]);
    final sha = sha256.convert(data).toString();
    final fid = await drive.createBytes('p_$sha', Uint8List.fromList([9]));
    await drive.peer(
      peerTags([
        encodeBackupEntry(item('peer'))..['previews'] = [previewRef(sha)],
      ]),
    );
    await expectLater(sync(backup), throwsFormatException);
    expect(drive.names('backup_'), hasLength(1));
    expect(c.read(tagLibraryProvider).requireValue.entries.map((e) => e.id), [
      'local',
    ]);
    await drive.delete(fid);
    await drive.createBytes('p_$sha', data);
    await sync(backup);
    expect((await cloudTags(backup)).keys, unorderedEquals(['local', 'peer']));

    final lib = c.read(vibeLibraryProvider.notifier);
    final e = (await lib.importVibeRaws([
      {'id': 'v', 'name': 'v', 'encodings': {}},
    ])).single;
    await sync(backup, tags: false, vibes: true);
    await lib.fileOf(e).delete();
    await expectLater(
      sync(backup, tags: false, vibes: true),
      throwsFormatException,
    );
    await sync(backup);
    final snap = (await backup.snapshot())!;
    snap.drive.close();
    expect(snap.vibes.single['id'], 'v');
  });

  test('只传云端硬盘没有的预览;清单留 3 份;没人引用的预览删掉', () async {
    final drive = _FakeDrive();
    final a = File('${root.path}/a.png')..writeAsBytesSync([1, 2, 3]);
    final b = File('${root.path}/b.png')..writeAsBytesSync([4, 5]);
    final entry = TagEntry(
      id: 'a1',
      category: TagCategory.artist,
      name: '水彩',
      positive: 'artist:foo',
      previews: [a.path],
    );
    final c = containerWith([entry], drive);
    await c.read(tagLibraryProvider.future);
    final backup = c.read(driveBackupProvider);

    Future<void> run() async =>
        backup.backup(await backup.plan(), inspiration: true, vibes: false);

    await run();
    expect(drive.names('p_'), hasLength(1));
    expect(drive.names('backup_'), hasLength(1));

    drive.created.clear();
    await run();
    expect(drive.created.single, startsWith('backup_'));

    await c
        .read(tagLibraryProvider.notifier)
        .upsert(entry.copyWith(previews: [b.path]));
    await run();
    expect(drive.names('p_'), hasLength(2));
    expect(drive.names('backup_'), hasLength(3));

    await run();
    await run();
    expect(drive.names('backup_'), hasLength(3));
    expect(drive.names('p_'), hasLength(1));
  });

  test('恢复:条目并入本机,预览从云端硬盘取回落成本机文件', () async {
    final drive = _FakeDrive();
    final pic = File('${root.path}/a.png')..writeAsBytesSync([7, 8, 9]);
    final src = containerWith([
      TagEntry(
        id: 'a1',
        category: TagCategory.artist,
        name: '水彩',
        positive: 'artist:foo',
        previews: [pic.path],
      ),
    ], drive);
    await src.read(tagLibraryProvider.future);
    final up = src.read(driveBackupProvider);
    await up.backup(await up.plan(), inspiration: true, vibes: false);
    pic.deleteSync();

    final dst = containerWith(const [], drive);
    await dst.read(tagLibraryProvider.future);
    final down = dst.read(driveBackupProvider);
    final snap = (await down.snapshot())!;
    expect(DriveBackup.entryCount(snap), 1);
    final r = await down.restore(snap, inspiration: true, vibes: false);
    expect(r.stat![TagCategory.artist]!.added, 1);

    final e = dst.read(tagLibraryProvider).requireValue.entries.single;
    expect(e.previews.single, startsWith('${root.path}/tag_previews/'));
    expect(File(e.previews.single).readAsBytesSync(), [7, 8, 9]);
  });

  test('只备份 Vibe 时灵感库沿用上一份清单,两块各记各的备份时间', () async {
    final drive = _FakeDrive();
    final c = containerWith([
      TagEntry(id: 'a1', category: TagCategory.artist, name: '水彩'),
    ], drive);
    await c.read(tagLibraryProvider.future);
    final backup = c.read(driveBackupProvider);
    expect(await backup.status(), (tags: null, vibes: null));

    await backup.backup(await backup.plan(), inspiration: true, vibes: false);
    final first = await backup.status();
    expect(first.tags?.count, 1);
    expect(first.vibes, isNull);

    await Future<void>.delayed(const Duration(milliseconds: 5));
    await backup.backup(await backup.plan(), inspiration: false, vibes: true);
    final second = await backup.status();
    expect(second.tags, first.tags);
    expect(second.vibes?.count, 0);
    expect(second.vibes!.at.isAfter(first.tags!.at), isTrue);

    final snap = (await backup.snapshot())!;
    expect(DriveBackup.entryCount(snap), 1);
    expect(snap.vibes, isEmpty);
    expect(jsonDecode(jsonEncode(snap.body))['vibes'], isEmpty);
  });
}
