import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:plana_app/core/auth/bot_session_store.dart';
import 'package:plana_app/core/net/backend_client.dart';
import 'package:plana_app/core/net/google_drive.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/store/atomic_file.dart';
import 'package:plana_app/core/store/blob_store.dart';
import 'package:plana_app/core/store/cache_sweep.dart';
import 'package:plana_app/core/store/storage_settings.dart';
import 'package:plana_app/features/assistant/application/session_repository.dart';
import 'package:plana_app/features/assistant/domain/conversation.dart';
import 'package:plana_app/features/gallery/models.dart';
import 'package:plana_app/features/gallery/phone_gallery_save.dart';
import 'package:plana_app/features/gallery/save_pipeline.dart';
import 'package:plana_app/features/gallery/save_settings.dart';
import 'package:plana_app/features/gallery/share_pipeline.dart';
import 'package:plana_app/features/generate/prompt_presets.dart';
import 'package:plana_app/features/inspiration/codex/codex_favorites.dart';
import 'package:plana_app/features/inspiration/codex/codex_models.dart';
import 'package:plana_app/features/inspiration/tag_cloud_backup.dart';
import 'package:plana_app/features/inspiration/tag_library.dart';
import 'package:plana_app/features/inspiration/tag_models.dart';
import 'package:plana_app/features/profile/cloud_backup_job.dart';
import 'package:plana_app/features/profile/drive_backup.dart';
import 'package:plana_app/features/profile/local_backup.dart';
import 'package:plana_app/features/vibe_library/vibe_cloud_sync.dart';
import 'package:plana_app/features/vibe_library/vibe_library.dart';

final _samplePng = Uint8List.fromList(
  img.encodePng(img.Image(width: 4, height: 4)),
);

final _samplePng2 = Uint8List.fromList(
  img.encodePng(img.Image(width: 6, height: 4)),
);

class _FakeSession extends BotSessionNotifier {
  _FakeSession(this.session);

  final BotSession? session;

  @override
  Future<BotSession?> build() async => session;
}

class _FixedStorageSettings extends StorageSettingsNotifier {
  _FixedStorageSettings(this.settings);

  final StorageSettings settings;

  @override
  Future<StorageSettings> build() async => settings;
}

class _DelayedTagLibrary extends TagLibrary {
  _DelayedTagLibrary(this.gate);

  final Completer<void> gate;

  @override
  Future<TagLibraryState> build() async {
    await gate.future;
    return super.build();
  }
}

class _FakeDrive implements DriveClient {
  final files =
      <String, ({String name, Uint8List bytes, Map<String, String> props})>{};
  final created = <String>[];
  final deleted = <String>[];
  var _next = 0;

  DriveException? Function(String name)? onCreateError;

  @override
  void close() {}

  @override
  Future<List<DriveFile>> list({String? nameContains}) async => [
    for (final e in files.entries)
      if (nameContains == null || e.value.name.contains(nameContains))
        (
          id: e.key,
          name: e.value.name,
          size: e.value.bytes.length,
          props: e.value.props,
        ),
  ];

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
    final err = onCreateError?.call(name);
    if (err != null) throw err;
    final id = 'f${_next++}';
    files[id] = (name: name, bytes: bytes, props: props ?? const {});
    created.add(name);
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
  Future<void> delete(String id) async {
    deleted.add(id);
    files.remove(id);
  }
}

Future<void> _deleteDir(Directory dir) async {
  for (var i = 0; i < 10; i++) {
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      return;
    } catch (_) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}

Uint8List _vibeBytes(String id, String name) => Uint8List.fromList(
  utf8.encode(
    jsonEncode({
      'identifier': 'novelai-vibe-transfer',
      'id': id,
      'name': name,
      'createdAt': 1000,
      'image': base64Encode(_samplePng),
    }),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  const photosChannel = MethodChannel('com.fluttercandies/photo_manager');
  const galChannel = MethodChannel('gal');
  const codecChannel = MethodChannel('plana/image_codec');
  const liveProgressChannel = MethodChannel('plana/live_progress');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('plana_storage_backup_test');
    messenger.setMockMethodCallHandler(
      pathProviderChannel,
      (_) async => root.path,
    );
    messenger.setMockMethodCallHandler(liveProgressChannel, (_) async => null);
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    messenger.setMockMethodCallHandler(photosChannel, null);
    messenger.setMockMethodCallHandler(galChannel, null);
    messenger.setMockMethodCallHandler(codecChannel, null);
    messenger.setMockMethodCallHandler(liveProgressChannel, null);
    await _deleteDir(root);
  });

  group('原子写与串行写入链', () {
    test('并发 writeStringAtomic / writeBytesAtomic 不碰撞且异常路径清理临时文件', () async {
      final f = File('${root.path}/atomic.json');
      final payloads = [for (var i = 0; i < 20; i++) '{"seq":$i}'];
      await Future.wait([for (final p in payloads) writeStringAtomic(f, p)]);
      expect(payloads, contains(await f.readAsString()));

      final bin = File('${root.path}/atomic.bin');
      await Future.wait([
        for (var i = 0; i < 16; i++) writeBytesAtomic(bin, [i, i + 1, i + 2]),
      ]);
      expect((await bin.readAsBytes()).length, 3);

      // 目标路径为目录时 rename 必失败，残留 .tmp 须被清理。
      final dirTarget = Directory('${root.path}/as_dir')..createSync();
      await expectLater(
        writeStringAtomic(File(dirTarget.path), 'fail'),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        writeBytesAtomic(File(dirTarget.path), [1, 2, 3]),
        throwsA(isA<FileSystemException>()),
      );

      final leftovers = root
          .listSync()
          .where((e) => e.path.endsWith('.tmp'))
          .toList();
      expect(leftovers, isEmpty);
    });

    test('CodexFavoritesNotifier 并发写入串行落盘且与最新状态一致', () async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      await c.read(codexFavoritesProvider.future);
      final notifier = c.read(codexFavoritesProvider.notifier);

      await Future.wait([
        for (var i = 0; i < 10; i++)
          notifier.toggle(
            'c1',
            CodexEntry(id: 'e$i', title: 't$i', tags: 'tag$i'),
            now: 1000 + i,
          ),
      ]);
      await notifier.remove(codexFavKey('c1', 'e0'));

      final saved =
          jsonDecode(File('${root.path}/codex_favorites.json').readAsStringSync())
              as List;
      final stateIds = c
          .read(codexFavoritesProvider)
          .requireValue
          .map((e) => e.entry.id)
          .toList();
      final diskIds = [
        for (final it in saved) ((it as Map)['entry'] as Map)['id'],
      ];
      expect(diskIds, stateIds);
      expect(diskIds, isNot(contains('e0')));
      expect(diskIds.length, 9);
    });

    test('PromptPresetsNotifier 并发写入串行原子落盘', () async {
      final stores = AppStores.ephemeral();
      final c = ProviderContainer(
        overrides: [appStoresProvider.overrideWithValue(stores)],
      );
      addTearDown(c.dispose);
      await c.read(promptPresetsProvider.future);
      final notifier = c.read(promptPresetsProvider.notifier);

      await Future.wait([
        notifier.importPresets([
          const PromptPreset(id: 'p1', name: 'A', positive: 'a', negative: ''),
        ]),
        notifier.importPresets([
          const PromptPreset(id: 'p2', name: 'B', positive: 'b', negative: ''),
        ]),
        notifier.importPresets([
          const PromptPreset(id: 'p3', name: 'C', positive: 'c', negative: ''),
        ]),
      ]);

      final f = File('${root.path}/prompt_presets.json');
      final decoded = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      final customIds = [
        for (final e in decoded['custom'] as List) (e as Map)['id'],
      ];
      expect(customIds, containsAll(['p1', 'p2', 'p3']));
      expect(
        root.listSync().where((e) => e.path.endsWith('.tmp')),
        isEmpty,
      );
    });
  });

  group('BlobStore 并发安全、全仓 GC 防雪崩与缓存清理', () {
    test('BlobStore.put 命中已有文件刷新 mtime，防止复用后立刻被 GC 删除', () async {
      final blobs = BlobStore(root);
      await blobs.ensureReady();
      final h = await blobs.put(_samplePng);
      final file = File('${root.path}/blobs/$h.bin');
      final oldTime = DateTime.now().subtract(const Duration(days: 5));
      await file.setLastModified(oldTime);
      expect(
        (await file.stat()).modified.isBefore(
          DateTime.now().subtract(const Duration(days: 4)),
        ),
        isTrue,
      );

      // 再次 put 同一内容应刷新 mtime。
      await blobs.put(_samplePng);
      expect(
        (await file.stat()).modified.isAfter(
          DateTime.now().subtract(const Duration(minutes: 1)),
        ),
        isTrue,
      );

      await blobs.gc(const {}, minAge: const Duration(days: 1));
      expect(file.existsSync(), isTrue);
    });

    test('BlobStore.put 与 gc 并发互斥：正在写入的 blob 不被 GC 误删', () async {
      final blobs = BlobStore(root);
      await blobs.ensureReady();
      final staleHash = await blobs.put(_samplePng);
      final staleFile = File('${root.path}/blobs/$staleHash.bin');
      await staleFile.setLastModified(
        DateTime.now().subtract(const Duration(days: 3)),
      );

      final bigBytes = Uint8List(300 * 1024);
      for (var i = 0; i < bigBytes.length; i++) {
        bigBytes[i] = i & 0xff;
      }

      final results = await Future.wait([
        blobs.put(bigBytes),
        blobs.gc(const {}, minAge: Duration.zero).then((_) => 'gc'),
      ]);
      final newHash = results.first;
      expect(staleFile.existsSync(), isFalse);
      expect(await blobs.get(newHash), equals(bigBytes));
    });

    test('workspace/state.json 损坏时备份 .bad-*、置 loadFailed 并跳过雪崩清理', () async {
      final stateFile = File('${root.path}/workspace/state.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{corrupt-json');
      final histFile = File('${root.path}/workspace/history/canvas1.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{"v":1,"entries":[]}');
      await histFile.setLastModified(
        DateTime.now().subtract(const Duration(days: 2)),
      );

      final blobs = BlobStore(root);
      await blobs.ensureReady();
      final h = await blobs.put(_samplePng);
      final blobFile = File('${root.path}/blobs/$h.bin');
      await blobFile.setLastModified(
        DateTime.now().subtract(const Duration(days: 5)),
      );

      final stores = await AppStores.open(rootOverride: root);
      expect(stores.workspace.loadFailed, isTrue);
      expect(stores.hasCorruptCoreIndex, isTrue);
      final badCopies = stateFile.parent
          .listSync()
          .where((e) => e.path.contains('state.json.bad-'))
          .toList();
      expect(badCopies, hasLength(1));

      await stores.runBlobMaintenance(bootedAt: DateTime.now());
      expect(histFile.existsSync(), isTrue);
      expect(blobFile.existsSync(), isTrue);
    });

    test('assistant/sessions.json 损坏时备份 .bad-*、置 loadFailed 并跳过 blob GC', () async {
      final sesFile = File('${root.path}/assistant/sessions.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('not-json!!!');
      final blobs = BlobStore(root);
      await blobs.ensureReady();
      final h = await blobs.put(_samplePng);
      final blobFile = File('${root.path}/blobs/$h.bin');
      await blobFile.setLastModified(
        DateTime.now().subtract(const Duration(days: 5)),
      );

      final stores = await AppStores.open(rootOverride: root);
      expect(stores.assistant.loadFailed, isTrue);
      expect(stores.hasCorruptCoreIndex, isTrue);
      final badCopies = sesFile.parent
          .listSync()
          .where((e) => e.path.contains('sessions.json.bad-'))
          .toList();
      expect(badCopies, hasLength(1));

      await stores.runBlobMaintenance(bootedAt: DateTime.now());
      expect(blobFile.existsSync(), isTrue);
    });

    test('SessionRepository 合并过期快照并暴露 idle，AppStores.liveBlobRefs 聚合全路引用', () async {
      final stores = await AppStores.open(rootOverride: root);
      final h1 = await stores.blobs.put(_samplePng);
      final h2 = await stores.blobs.put(_samplePng2);

      for (var i = 0; i < 6; i++) {
        stores.assistant.schedule(
          [
            AssistantMsg(
              id: 'm$i',
              role: MsgRole.user,
              text: 'msg $i',
              at: 1000 + i,
              imageHashes: [i == 5 ? h2 : h1],
            ),
          ],
          const [],
        );
        stores.assistant.flush();
      }
      await stores.assistant.idle;

      final refs = await stores.liveBlobRefs();
      expect(refs, contains(h2));
      expect(refs, isNot(contains(h1)));

      final reload = SessionRepository(stores.blobs, root);
      await reload.load();
      expect(reload.initialCurrent.single.id, 'm5');
    });

    test('sweepPickerCache 清理过期 meta_tool_* 临时目录', () async {
      final junkDir = Directory('${root.path}/meta_tool_12345')..createSync();
      File('${junkDir.path}/a.png').writeAsBytesSync(_samplePng);
      final keepFile = File('${root.path}/keep.txt')..writeAsStringSync('ok');

      await sweepPickerCache(minAge: Duration.zero);
      expect(junkDir.existsSync(), isFalse);
      expect(keepFile.existsSync(), isTrue);
    });
  });

  group('备份恢复水合、并发快照保护与上限裁剪暂缓', () {
    test('TagLibrary.mergeBackup 等待水合并在长耗时期间保留并发编辑', () async {
      File('${root.path}/tag_library.json').writeAsStringSync(
        jsonEncode({
          'version': 1,
          'entries': [
            const TagEntry(
              id: 'local_1',
              category: TagCategory.artist,
              name: '旧画风',
              positive: 'artist:old',
            ).toJson(),
          ],
          'pools': {
            'artist-style': ['本地标签'],
          },
          'usage': const {},
          'categories': const {'defs': [], 'order': [], 'hidden': []},
        }),
      );

      final initGate = Completer<void>();
      final resolveGate = Completer<void>();
      final resolveStarted = Completer<void>();

      final c = ProviderContainer(
        overrides: [
          tagLibraryProvider.overrideWith(() => _DelayedTagLibrary(initGate)),
        ],
      );
      addTearDown(c.dispose);

      // 不提前 await future，直接调用 mergeBackup 验证入口水合。
      final lib = c.read(tagLibraryProvider.notifier);
      final sha = 'a' * 64;
      final mergeFuture = lib.mergeBackup(
        {
          'artist-style': [
            {
              'id': 'cloud_1',
              'name': '云端画风',
              'prompt': 'artist:cloud',
              'previews': [previewRef(sha)],
            },
          ],
        },
        pools: {
          'artist-style': ['云端标签'],
        },
        resolvePreview: (s, id, idx, local) async {
          resolveStarted.complete();
          await resolveGate.future;
          return 'https://example.test/p/$s';
        },
      );

      // 放行初始化后，mergeBackup 进入异步预览解析。
      initGate.complete();
      await resolveStarted.future;

      // 在 mergeBackup 耗时解析期间并发新增条目、修改已有条目与标签池。
      await lib.upsert(
        const TagEntry(
          id: 'concurrent_new',
          category: TagCategory.artist,
          name: '并发新建',
          positive: 'artist:new',
        ),
      );
      await lib.upsert(
        const TagEntry(
          id: 'local_1',
          category: TagCategory.artist,
          name: '并发改名',
          positive: 'artist:edited',
        ),
      );
      await lib.addPoolTag(TagCategory.artist, '并发标签');

      resolveGate.complete();
      final stat = await mergeFuture;
      expect(stat[TagCategory.artist], (added: 1, updated: 0));

      final s = c.read(tagLibraryProvider).requireValue;
      final byId = {for (final e in s.entries) e.id: e};
      expect(byId.keys, containsAll(['local_1', 'cloud_1', 'concurrent_new']));
      expect(byId['local_1']!.name, '并发改名');
      expect(byId['concurrent_new']!.positive, 'artist:new');
      expect(
        s.poolOf(TagCategory.artist),
        containsAll(['本地标签', '并发标签', '云端标签']),
      );
    });

    test('VibeLibrary 恢复路径传 applyCap: false 不触发上限裁剪', () async {
      final c = ProviderContainer(
        overrides: [
          storageSettingsProvider.overrideWith(
            () => _FixedStorageSettings(const StorageSettings(vibeCap: 2)),
          ),
        ],
      );
      addTearDown(c.dispose);
      await c.read(storageSettingsProvider.future);
      await c.read(vibeLibraryProvider.future);
      final lib = c.read(vibeLibraryProvider.notifier);

      final got = await lib.importVibeFiles([
        _vibeBytes('v1', '一'),
        _vibeBytes('v2', '二'),
        _vibeBytes('v3', '三'),
        _vibeBytes('v4', '四'),
      ], applyCap: false);

      expect(got, hasLength(4));
      expect(c.read(vibeLibraryProvider).requireValue, hasLength(4));
    });

    test('VibeLibrary._ingest 异步解码期间保留并发新增条目', () async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      await c.read(vibeLibraryProvider.future);
      final lib = c.read(vibeLibraryProvider.notifier);

      final batchFuture = lib.importVibeFiles([
        for (var i = 0; i < 12; i++) _vibeBytes('batch_$i', '批$i'),
      ], applyCap: false);

      // 并发插入另一条 Vibe，验证最终列表保留两者。
      final concurrent = await lib.importImageBytes(_samplePng2, '并发图');
      await batchFuture;

      final ids = {
        for (final e in c.read(vibeLibraryProvider).requireValue) e.id,
      };
      expect(ids, contains(concurrent.id));
      expect(ids, containsAll(['batch_0', 'batch_11']));
    });

    test('VibeCloudSync.pushAll 自动水合并容错单条元数据更新异常', () async {
      final files = Directory('${root.path}/vibe_library/files')
        ..createSync(recursive: true);
      File('${files.path}/v1.naiv4vibe').writeAsBytesSync(_vibeBytes('v1', '甲'));
      File('${files.path}/v2.naiv4vibe').writeAsBytesSync(_vibeBytes('v2', '乙'));
      File('${root.path}/vibe_library/index.json').writeAsStringSync(
        jsonEncode({
          'version': 1,
          'entries': [
            {
              'id': 'v1',
              'name': '甲',
              'fileName': 'v1.naiv4vibe',
              'imageHash': 'h1',
              'cloudFilename': 'v1.naiv4vibe',
              'pushedImageHash': 'h1',
              'pushedMetaFp': 'stale',
            },
            {
              'id': 'v2',
              'name': '乙',
              'fileName': 'v2.naiv4vibe',
              'imageHash': 'h2',
            },
          ],
        }),
      );

      final c = ProviderContainer(
        overrides: [
          botSessionProvider.overrideWith(
            () => _FakeSession(const BotSession(sessionId: 'sid')),
          ),
          backendClientProvider.overrideWithValue(
            BackendClient('https://plana.test'),
          ),
        ],
      );
      addTearDown(c.dispose);
      await c.read(botSessionProvider.future);

      final mock = MockClient((req) async {
        if (req.method == 'PUT' && req.url.path.contains('/user-vibes/file/')) {
          // 触发非 BackendException 的解析/类型异常，验证不会中断后续条目。
          return http.Response(
            jsonEncode({'success': true, 'image_hash': 12345}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/user-vibes/upload') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final vibeData = body['vibe_data'] as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'success': true,
              'filename': '${vibeData['id']}.naiv4vibe',
              'image_hash': 'ih',
              'meta_hash': 'mh',
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.url.path == '/api/user-vibes/tag-pool') {
          return http.Response(
            jsonEncode({'success': true}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 404);
      });

      final r = await http.runWithClient(
        () => c.read(vibeCloudSyncProvider).pushAll(),
        () => mock,
      );
      expect(r.pushed, 2);
      expect(r.failed, 0);
    });

    test('VibeCloudSync.restoreAll 报告失败计数，CloudJob 不再静默报「已是最新」', () async {
      final c = ProviderContainer(
        overrides: [
          botSessionProvider.overrideWith(
            () => _FakeSession(const BotSession(sessionId: 'sid')),
          ),
          backendClientProvider.overrideWithValue(
            BackendClient('https://plana.test'),
          ),
        ],
      );
      addTearDown(c.dispose);
      await c.read(botSessionProvider.future);

      final mock = MockClient((req) async {
        if (req.url.path == '/api/user-vibes/list') {
          return http.Response(
            jsonEncode({
              'vibes': [
                {
                  'id': 'v1',
                  'filename': 'v1.naiv4vibe',
                  'name': '一',
                  'image_hash': 'h1',
                  'meta_hash': 'm1',
                },
                {
                  'id': 'v2',
                  'filename': 'v2.naiv4vibe',
                  'name': '二',
                  'image_hash': 'h2',
                  'meta_hash': 'm2',
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.url.path.startsWith('/api/user-vibes/file/')) {
          return http.Response('server error', 500);
        }
        if (req.url.path == '/api/user-vibes/tag-pool') {
          return http.Response(
            jsonEncode({'tags': []}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response(
          jsonEncode({'success': true}),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final r = await http.runWithClient(
        () => c.read(vibeCloudSyncProvider).restoreAll(),
        () => mock,
      );
      expect(r.added, 0);
      expect(r.updated, 0);
      expect(r.skipped, 0);
      expect(r.failed, 2);

      await http.runWithClient(
        () => c
            .read(cloudJobProvider.notifier)
            .restore('sid', vibes: true, vibeCount: 2),
        () => mock,
      );
      final job = c.read(cloudJobProvider);
      expect(job.result, isNotNull);
      expect(job.result!.ok, isFalse);
      expect(job.result!.text, contains('失败 2'));
      expect(job.result!.text, isNot(contains('已是最新')));
    });
  });

  group('云端预览上传失败策略与 Drive 快照冻结', () {
    test('TagCloudBackup.upload 遇网络错误/500/403 中止覆写清单，遇 413 仍写清单并报 failed', () async {
      final pic = File('${root.path}/p.png')..writeAsBytesSync(_samplePng);
      var mode = 500; // 0 = 网络异常
      final calls = <String>[];
      final mock = MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        if (req.url.path == '/api/user-tag-previews/check') {
          final shas = (jsonDecode(req.body) as Map)['shas'];
          return http.Response(
            jsonEncode({'missing': shas, 'used': 0, 'quota': 100000}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (req.url.path.startsWith('/api/user-tag-previews/')) {
          if (mode == 0) throw http.ClientException('network down');
          return http.Response(
            jsonEncode({'detail': 'err $mode'}),
            mode,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('{}', 200);
      });

      await http.runWithClient(() async {
        final c = ProviderContainer(
          overrides: [
            backendClientProvider.overrideWithValue(
              BackendClient('https://plana.test'),
            ),
          ],
        );
        addTearDown(c.dispose);
        await c.read(tagLibraryProvider.future);
        await c
            .read(tagLibraryProvider.notifier)
            .upsert(
              TagEntry(
                id: 'a1',
                category: TagCategory.artist,
                name: '水彩',
                previews: [pic.path],
              ),
            );

        for (final testMode in [0, 500, 403]) {
          mode = testMode;
          calls.clear();
          await expectLater(
            c.read(tagCloudBackupProvider).upload('sid'),
            throwsA(
              isA<BackendException>().having(
                (e) => e.status,
                'status',
                testMode == 0 ? isNull : testMode,
              ),
            ),
          );
          expect(calls, isNot(contains('POST /api/user-tag-backup')));
        }

        // 413 空间满仍写清单并带回 failed 与 quotaFull。
        mode = 413;
        calls.clear();
        final r413 = await c.read(tagCloudBackupProvider).upload('sid');
        expect(calls, contains('POST /api/user-tag-backup'));
        expect(r413.quotaFull, isTrue);
        expect(r413.failed, 1);
        expect(r413.uploaded, 0);
      }, () => mock);
    });

    test('DriveBackup.backup 遇 500/403 限流中止覆写且不 prune，plan() 冻结快照', () async {
      final drive = _FakeDrive();
      final pic1 = File('${root.path}/p1.png')..writeAsBytesSync(_samplePng);
      final pic2 = File('${root.path}/p2.png')..writeAsBytesSync(_samplePng2);

      final c = ProviderContainer(
        overrides: [
          driveBackupProvider.overrideWith(
            (ref) => DriveBackup(ref, client: (_) => drive, syncScope: 'test'),
          ),
        ],
      );
      addTearDown(c.dispose);
      await c.read(tagLibraryProvider.future);
      final lib = c.read(tagLibraryProvider.notifier);
      await lib.upsert(
        TagEntry(
          id: 'a1',
          category: TagCategory.artist,
          name: '初版',
          previews: [pic1.path],
        ),
      );
      final backup = c.read(driveBackupProvider);

      // 先做一次完整备份。
      await backup.backup(await backup.plan(), inspiration: true, vibes: false);
      final beforeFiles = Map.of(drive.files);

      // 再加第二张图，模拟预览上传遇 503 与 403 限流：必须中止写清单且不删旧文件。
      await lib.upsert(
        TagEntry(
          id: 'a2',
          category: TagCategory.artist,
          name: '新图',
          previews: [pic2.path],
        ),
      );

      for (final err in [
        DriveException('Google 云端硬盘出错(503)', status: 503),
        DriveException('Google 云端硬盘请求太频繁,稍后再试', status: 403),
      ]) {
        drive.created.clear();
        drive.deleted.clear();
        drive.onCreateError = (name) => name.startsWith('p_') ? err : null;
        await expectLater(
          backup.backup(await backup.plan(), inspiration: true, vibes: false),
          throwsA(
            isA<DriveException>().having(
              (e) => e.status,
              'status',
              err.status,
            ),
          ),
        );
        expect(drive.created.where((n) => n.startsWith('backup_')), isEmpty);
        expect(drive.deleted, isEmpty);
        expect(drive.files.keys, beforeFiles.keys);
      }

      // 413 空间满也中止写清单,不发布残缺引用。
      drive.created.clear();
      drive.deleted.clear();
      drive.onCreateError = (name) =>
          name.startsWith('p_') ? const DriveException('空间满', status: 413) : null;
      await expectLater(
        backup.backup(await backup.plan(), inspiration: true, vibes: false),
        throwsA(
          isA<DriveException>().having((e) => e.status, 'status', 413),
        ),
      );
      expect(drive.created.where((n) => n.startsWith('backup_')), isEmpty);
      expect(drive.deleted, isEmpty);

      // plan() 后本机库变更会被检测并中止发布,避免写出陈旧/残缺快照。
      drive.onCreateError = null;
      final pic3 = File('${root.path}/p3.png')..writeAsBytesSync([9, 8, 7, 6]);
      final frozenPlan = await backup.plan();
      await lib.upsert(
        TagEntry(
          id: 'a3_after_plan',
          category: TagCategory.artist,
          name: '后增',
          previews: [pic3.path],
        ),
      );
      await expectLater(
        backup.backup(frozenPlan, inspiration: true, vibes: false),
        throwsA(isA<DriveException>()),
      );
      final snap = (await backup.snapshot())!;
      addTearDown(snap.drive.close);
      final encoded = jsonEncode(snap.inspiration);
      expect(encoded, isNot(contains('a3_after_plan')));
    });
  });

  group('local_backup 解压上限、预览哈希校验与失败计数', () {
    test('超限 manifest.json 在同步与异步打开路径均拒绝', () async {
      final zipPath = '${root.path}/bomb_manifest.zip';
      final enc = ZipFileEncoder()..create(zipPath);
      final huge = Uint8List(kMaxManifestBytes + 1024)..fillRange(0, kMaxManifestBytes + 1024, 0x20);
      enc.addArchiveFile(ArchiveFile.bytes('manifest.json', huge));
      await enc.close();

      expect(
        () => LocalBackupFile.open(zipPath),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('上限'),
          ),
        ),
      );
      await expectLater(
        LocalBackupFile.openAsync(zipPath),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('上限'),
          ),
        ),
      );
    });

    test('预览图内容 sha256 与文件名不一致时同步与异步读取均抛 FormatException', () async {
      final zipPath = '${root.path}/bad_sha.zip';
      final enc = ZipFileEncoder()..create(zipPath);
      final manifest = jsonEncode({
        'identifier': kLocalBackupIdentifier,
        'version': kLocalBackupVersion,
        'createdAt': DateTime.now().toIso8601String(),
        'inspiration': 1,
      });
      enc.addArchiveFile(ArchiveFile.string('manifest.json', manifest));
      final declaredSha = sha256.convert([1, 2, 3]).toString();
      enc.addArchiveFile(
        ArchiveFile.bytes('previews/$declaredSha', [9, 9, 9, 9]),
      );
      await enc.close();

      final syncFile = LocalBackupFile.open(zipPath);
      addTearDown(syncFile.close);
      expect(
        () => syncFile.preview(declaredSha),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('校验失败'),
          ),
        ),
      );

      final asyncFile = await LocalBackupFile.openAsync(zipPath);
      addTearDown(asyncFile.close);
      await expectLater(
        asyncFile.readPreview(declaredSha),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('校验失败'),
          ),
        ),
      );
    });

    test('importVibeBlobs 准确累计读取异常、空返回与损坏条目失败数', () async {
      final c = ProviderContainer(
        overrides: [
          storageSettingsProvider.overrideWith(
            () => _FixedStorageSettings(const StorageSettings(vibeCap: 1)),
          ),
        ],
      );
      addTearDown(c.dispose);
      await c.read(storageSettingsProvider.future);
      await c.read(vibeLibraryProvider.future);

      final r = await c.read(localBackupProvider).importVibeBlobs(
        4,
        (i) async => switch (i) {
          0 => _vibeBytes('v1', '好一'),
          1 => throw const FormatException('boom'),
          2 => Uint8List.fromList(utf8.encode('{bad json')),
          _ => _vibeBytes('v2', '好二'),
        },
        label: '测试',
      );
      expect(r.imported, 2);
      expect(r.failed, 2);
      // 恢复路径暂缓上限裁剪，cap=1 时 2 条仍全部保留。
      expect(c.read(vibeLibraryProvider).requireValue, hasLength(2));
    });
  });

  group('批量分享命名与相册保存 EXIF 降级 / JPG 编码回退', () {
    test('prepareShareFiles 同 seed 不覆写且不清空 kShareCacheDir 其他临时文件', () async {
      final shareRoot = Directory('${root.path}/$kShareCacheDir')
        ..createSync(recursive: true);
      final otherFile = File('${shareRoot.path}/plana_backup.zip')
        ..writeAsBytesSync([1, 2, 3, 4]);

      final stores = await AppStores.open(rootOverride: root);
      final items = [
        ResultImage(
          id: 'gen1',
          width: 4,
          height: 4,
          seed: 42,
          bytes: _samplePng,
        ),
        ResultImage(
          id: 'gen2',
          width: 6,
          height: 4,
          seed: 42,
          bytes: _samplePng2,
        ),
      ];

      final prep = await prepareShareFiles(
        items,
        store: stores.gallery,
        settings: const SaveSettings(),
      );
      expect(prep.failed, 0);
      expect(prep.files, hasLength(2));
      expect(prep.files[0].path, isNot(prep.files[1].path));
      expect(prep.files[0].path, contains('batch_'));
      expect(prep.files[0].path, contains('gen1'));
      expect(prep.files[1].path, contains('gen2'));
      expect(File(prep.files[0].path).readAsBytesSync(), equals(_samplePng));
      expect(File(prep.files[1].path).readAsBytesSync(), equals(_samplePng2));
      expect(otherFile.existsSync(), isTrue);
    });

    test('saveProcessedImageToPhone 遇坏 EXIF 降级直接写出原字节完成保存', () async {
      resetPhoneGallerySaveForTest();
      final savedBytes = <Uint8List>[];
      messenger.setMockMethodCallHandler(photosChannel, (call) async {
        if (call.method == 'systemVersion') return '34';
        final args = Map<dynamic, dynamic>.from(call.arguments as Map);
        savedBytes.add(File(args['path'] as String).readAsBytesSync());
        return {'id': '1', 'type': 1, 'width': 4, 'height': 4};
      });
      messenger.setMockMethodCallHandler(galChannel, (_) async => true);

      // 构造非法 PNG 字节，使 writeWithPhoneCaptureDateToFile 抛 FormatException。
      final badBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);
      final imgItem = ResultImage(
        id: 'gen9',
        width: 4,
        height: 4,
        seed: 9,
        createdAt: DateTime(2026, 9, 21, 13, 0).millisecondsSinceEpoch,
      );

      final size = await saveProcessedImageToPhone(
        badBytes,
        image: imgItem,
        format: SaveFormat.png,
      );
      expect(size, badBytes.length);
      expect(savedBytes.single, equals(badBytes));
    });

    test('processForSave Android 原生 JPG 输出缺失或为空时回退 Dart 编码', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      var mode = 'missing';
      messenger.setMockMethodCallHandler(codecChannel, (call) async {
        expect(call.method, 'encodeJpg');
        if (mode == 'empty') {
          File(call.arguments['outputPath'] as String).writeAsBytesSync([]);
        }
        return null;
      });

      final outMissing = await processForSave(
        _samplePng,
        const SaveSettings(format: SaveFormat.jpg, quality: 0.9),
      );
      expect(outMissing.length, greaterThan(2));
      expect(outMissing[0], 0xff);
      expect(outMissing[1], 0xd8);

      mode = 'empty';
      final outEmpty = await processForSave(
        _samplePng,
        const SaveSettings(format: SaveFormat.jpg, quality: 0.9),
      );
      expect(outEmpty.length, greaterThan(2));
      expect(outEmpty[0], 0xff);
      expect(outEmpty[1], 0xd8);
    });
  });
}
