import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/store/storage_settings.dart';
import 'package:plana_app/core/store/storage_stats.dart';
import 'package:plana_app/core/store/ui_prefs.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/core/ui/param_input.dart';
import 'package:plana_app/features/assistant/application/proposal_service.dart';
import 'package:plana_app/features/gallery/albums/album_models.dart';
import 'package:plana_app/features/gallery/albums/album_state.dart';
import 'package:plana_app/features/gallery/gallery_dates.dart';
import 'package:plana_app/features/gallery/gallery_groups.dart';
import 'package:plana_app/features/gallery/gallery_stacks.dart';
import 'package:plana_app/features/gallery/gallery_state.dart';
import 'package:plana_app/features/gallery/models.dart';
import 'package:plana_app/features/gallery/widgets/gallery_cull_page.dart';
import 'package:plana_app/features/gallery/widgets/gallery_grid_sheet.dart';
import 'package:plana_app/features/gallery/widgets/gallery_workflow_guide.dart';
import 'package:plana_app/features/generate/canvas_models.dart';
import 'package:plana_app/features/generate/generate_state.dart';
import 'package:plana_app/features/generate/generation_controller.dart';
import 'package:plana_app/features/generate/models.dart';
import 'package:plana_app/l10n/app_localizations.dart';

/// 1×1 透明 PNG。
final _png = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, //
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, //
  0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x62, 0x00, 0x01, 0x00, 0x00, //
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, //
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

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

ProviderContainer _container(
  AppStores stores, {
  List<dynamic> extraOverrides = const [],
}) {
  final c = ProviderContainer(
    overrides: [
      appStoresProvider.overrideWithValue(stores),
      ...extraOverrides.cast(),
    ],
  );
  addTearDown(c.dispose);
  return c;
}

Future<void> _settle(AppStores stores) async {
  stores.flushNow();
  await stores.gallery.idle;
  await stores.albums.idle;
  await Future<void>.delayed(const Duration(milliseconds: 80));
}

class _ConcurrentGenController extends GenerationNotifier {
  @override
  Future<GenOutcome> generate({
    GenerateState? using,
    bool stay = false,
    CanvasOrigin? origin,
    GallerySaveTarget? galleryTarget,
    void Function(String jobId)? onJob,
    void Function(List<String> resultIds)? onResults,
  }) async {
    final gal = ref.read(galleryProvider.notifier);
    final own = gal.addResult(bytes: _png, width: 8, height: 8, seed: 101);
    onResults?.call([own.id]);
    // 模拟并发任务在 generate 返回前把另一张图插到图库头部
    gal.addResult(bytes: _png, width: 8, height: 8, seed: 202);
    return GenOutcome.ok;
  }
}

class _FixedStorageSettings extends StorageSettingsNotifier {
  _FixedStorageSettings(this.settings);
  final StorageSettings settings;

  @override
  Future<StorageSettings> build() async => settings;
}

class _FakeCharTags extends GalleryCharTags {
  _FakeCharTags(this.tags);
  final Map<String, List<GroupTag>> tags;

  @override
  Future<Map<String, List<GroupTag>>> build() async => tags;
}

final _testProposalProvider = Provider((ref) => ProposalService(ref));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('无索引从磁盘重建按新到旧降序，上限裁剪保留最新图', () async {
    final root = _tempRoot('plana_rebuild_desc');
    final imagesDir = Directory('${root.path}/gallery/images')
      ..createSync(recursive: true);
    for (var i = 1; i <= 3; i++) {
      File('${imagesDir.path}/gen$i.png').writeAsBytesSync(_png);
    }

    final stores = await AppStores.open(rootOverride: root);
    expect(
      [for (final r in stores.gallery.initialResults) r.id],
      ['gen3', 'gen2', 'gen1'],
    );
    expect(stores.gallery.seq, 4);

    final c = _container(
      stores,
      extraOverrides: [
        storageSettingsProvider.overrideWith(
          () => _FixedStorageSettings(const StorageSettings(galleryCap: 2)),
        ),
      ],
    );
    await c.read(storageSettingsProvider.future);
    c.read(galleryProvider.notifier).enforceCap();
    expect(
      [for (final r in c.read(galleryProvider).results) r.id],
      ['gen3', 'gen2'],
    );
    await _settle(stores);
    expect(File('${imagesDir.path}/gen1.png').existsSync(), isFalse);
    expect(File('${imagesDir.path}/gen3.png').existsSync(), isTrue);
  });

  test('24 小时保留期跨零点不误清，时间戳缺失不误判过期', () {
    final at = DateTime(2026, 12, 8, 23, 59).millisecondsSinceEpoch;
    final afterMidnight = DateTime(2026, 12, 9, 0, 1);
    final after24h = DateTime(2026, 12, 9, 23, 59);

    expect(galleryRetentionExpired(at, 1, afterMidnight), isFalse);
    expect(galleryDaysRemaining(at, 1, afterMidnight), 1);

    expect(galleryRetentionExpired(at, 1, after24h), isTrue);
    expect(galleryDaysRemaining(at, 1, after24h), 0);

    expect(galleryRetentionExpired(0, 1, after24h), isFalse);
    expect(galleryDaysRemaining(0, 1, after24h), isNull);
    expect(galleryRetentionExpired(at, 0, after24h), isFalse);
    expect(galleryDaysRemaining(at, 0, after24h), isNull);
  });

  test('偏好文件损坏时跳过回收站与暂存自动清理', () async {
    final root = _tempRoot('plana_prefs_corrupt');
    final stores = await AppStores.open(rootOverride: root);
    final c = _container(stores);
    final gal = c.read(galleryProvider.notifier);
    final oldTrash = gal.addResult(bytes: _png, width: 8, height: 8, seed: 1);
    final oldStaged = gal.addResult(
      bytes: _png,
      width: 8,
      height: 8,
      seed: 2,
      staged: true,
    );
    gal.deleteResults([oldTrash.id]);
    await _settle(stores);

    final indexFile = File('${root.path}/gallery/index.json');
    final indexJson =
        jsonDecode(indexFile.readAsStringSync()) as Map<String, dynamic>;
    final longAgo = DateTime.now()
        .subtract(const Duration(days: 60))
        .millisecondsSinceEpoch;
    for (final e in indexJson['trash'] as List) {
      (e as Map)['dt'] = longAgo;
    }
    for (final e in indexJson['items'] as List) {
      final m = e as Map;
      if (m['id'] == oldStaged.id) m['t'] = longAgo;
    }
    indexFile.writeAsStringSync(jsonEncode(indexJson));

    // 破坏偏好文件，触发 loadFailed
    File('${root.path}/settings.json').writeAsStringSync('{corrupted');

    final stores2 = await AppStores.open(rootOverride: root);
    expect(stores2.prefs.loadFailed, isTrue);
    final c2 = _container(stores2);
    c2.read(galleryProvider);
    await Future<void>.delayed(Duration.zero);
    expect(
      [for (final t in c2.read(galleryProvider).trash) t.image.id],
      [oldTrash.id],
    );
    expect(
      [for (final r in c2.read(galleryProvider).results) r.id],
      [oldStaged.id],
    );
  });

  test('回收站条目缺失删除时间戳不误删，恢复已过期暂存图自动退出暂存态', () async {
    final root = _tempRoot('plana_trash_dt0_restore_staged');
    final stores = await AppStores.open(rootOverride: root);
    final c = _container(stores);
    final gal = c.read(galleryProvider.notifier);
    final noDt = gal.addResult(bytes: _png, width: 8, height: 8, seed: 1);
    final expiredStaged = gal.addResult(
      bytes: _png,
      width: 8,
      height: 8,
      seed: 2,
      staged: true,
    );
    gal.deleteResults([noDt.id, expiredStaged.id]);
    await _settle(stores);

    final indexFile = File('${root.path}/gallery/index.json');
    final indexJson =
        jsonDecode(indexFile.readAsStringSync()) as Map<String, dynamic>;
    final oldAt = DateTime.now()
        .subtract(const Duration(days: 30))
        .millisecondsSinceEpoch;
    for (final e in indexJson['trash'] as List) {
      final m = e as Map;
      if (m['id'] == noDt.id) m['dt'] = 0;
      if (m['id'] == expiredStaged.id) m['t'] = oldAt;
    }
    indexFile.writeAsStringSync(jsonEncode(indexJson));

    final stores2 = await AppStores.open(rootOverride: root);
    final c2 = _container(stores2);
    final gal2 = c2.read(galleryProvider.notifier);
    await Future<void>.delayed(Duration.zero);

    // dt == 0 的条目不会被自动清理
    expect(
      c2.read(galleryProvider).trash.map((t) => t.image.id),
      contains(noDt.id),
    );

    // 恢复已超过暂存期的旧暂存图后，staged 自动清为 false，不会被立刻扫回回收站
    expect(gal2.restoreTrash([expiredStaged.id]), 1);
    final restored = c2
        .read(galleryProvider)
        .results
        .firstWhere((r) => r.id == expiredStaged.id);
    expect(restored.staged, isFalse);
    expect(gal2.purgeExpiredStaged(), 0);
    expect(
      c2.read(galleryProvider).results.map((r) => r.id),
      contains(expiredStaged.id),
    );
  });

  test('启动自愈 staged 与相册归属冲突，且存量非暂存用户平滑迁移到全部相册', () async {
    final root = _tempRoot('plana_boot_migrate');
    final stores = await AppStores.open(rootOverride: root);
    final c = _container(stores);
    final gal = c.read(galleryProvider.notifier);
    final albums = c.read(albumsProvider.notifier);
    final kept = gal.addResult(bytes: _png, width: 8, height: 8, seed: 1);
    final conflicted = gal.addResult(
      bytes: _png,
      width: 8,
      height: 8,
      seed: 2,
      staged: true,
    );
    final trip = await albums.create('旅行');
    await albums.organize({conflicted.id}, {trip});
    await _settle(stores);

    // 人为制造 index.json 中 staged=true 与 albums.json 归属并存，并模拟旧版无 browseAlbum 配置
    final indexFile = File('${root.path}/gallery/index.json');
    final indexJson =
        jsonDecode(indexFile.readAsStringSync()) as Map<String, dynamic>;
    for (final e in indexJson['items'] as List) {
      final m = e as Map;
      if (m['id'] == conflicted.id) m['st'] = true;
    }
    indexFile.writeAsStringSync(jsonEncode(indexJson));

    final prefsFile = File('${root.path}/settings.json');
    if (prefsFile.existsSync()) {
      final pj =
          jsonDecode(prefsFile.readAsStringSync()) as Map<String, dynamic>;
      pj.remove('ui_prefs');
      prefsFile.writeAsStringSync(jsonEncode(pj));
    }

    final stores2 = await AppStores.open(rootOverride: root);
    final healed = stores2.gallery.initialResults.firstWhere(
      (r) => r.id == conflicted.id,
    );
    expect(healed.staged, isFalse);
    final c2 = _container(stores2);
    expect(c2.read(uiPrefsProvider).galleryBrowseAlbum, allPhotosBrowseKey);
    expect(c2.read(galleryBrowseAlbumProvider), isNull);
    expect(
      c2.read(galleryProvider).results.map((r) => r.id),
      containsAll([kept.id, conflicted.id]),
    );

    // 全新空库仍默认进入暂存相册
    final emptyRoot = _tempRoot('plana_fresh_install');
    final fresh = await AppStores.open(rootOverride: emptyRoot);
    final cFresh = _container(fresh);
    expect(cFresh.read(galleryBrowseAlbumProvider), stagingId);
  });

  test('演变链父节点不在当前视图时兄弟分支仍合并成单栈，leads 列表引用缓存生效', () {
    final t = DateTime(2026, 12, 5, 12).millisecondsSinceEpoch;
    ResultImage img(String id, int dt, {String? from}) => ResultImage(
      id: id,
      width: 512,
      height: 512,
      seed: 1,
      createdAt: dt,
      inpaintFrom: from,
    );

    final c1 = img('c1', t + 1000, from: 'deletedParent');
    final c2 = img('c2', t + 2000, from: 'deletedParent');
    final grand = img('grand', t + 3000, from: 'c1');

    final stacks = collapseGalleryStacks([grand, c2, c1], const {});
    expect(stacks, hasLength(1));
    expect(stacks.single.kind, StackKind.lineage);
    expect([for (final r in stacks.single.items) r.id], ['grand', 'c2', 'c1']);

    final days = groupStacksByDay(stacks, DateTime(2026, 12, 5, 18));
    expect(days, hasLength(1));
    expect(identical(days.single.leads, days.single.leads), isTrue);
  });

  test('ProposalService.generate 并发插入他图时仍精确返回本次出图 ID', () async {
    final stores = AppStores.ephemeral();
    final c = _container(
      stores,
      extraOverrides: [
        generationProvider.overrideWith(_ConcurrentGenController.new),
      ],
    );
    final id = await c
        .read(_testProposalProvider)
        .generate(c.read(generateProvider), inline: true);
    final results = c.read(galleryProvider).results;
    expect(results, hasLength(2));
    // 头部最新的是并发插入的 seed=202，但返回值必须是本次出图的 seed=101
    expect(results.first.seed, 202);
    expect(id, results.last.id);
  });

  test('退役超分模型清理仅删白名单及临时残留，不误删无关 .bin 文件', () async {
    final root = _tempRoot('plana_retired_upscale');
    final keepBin = File('${root.path}/custom_user_model.bin')
      ..writeAsStringSync('keep');
    final retiredBin = File('${root.path}/upscayl-lite-4x.bin')
      ..writeAsStringSync('del');
    final retiredParam = File('${root.path}/digital-art-4x.param')
      ..writeAsStringSync('del');
    final retiredTmp = File('${root.path}/upscayl-lite-4x.bin.12345.tmp')
      ..writeAsStringSync('del');

    await clearRetiredUpscaleModels(root: root);

    expect(keepBin.existsSync(), isTrue);
    expect(retiredBin.existsSync(), isFalse);
    expect(retiredParam.existsSync(), isFalse);
    expect(retiredTmp.existsSync(), isFalse);
  });

  testWidgets('按角色单堆展开点全选仅选中当前堆内图片，不误选堆外图', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final stores = AppStores.ephemeral();
    final bytes = File('assets/app_icon.png').readAsBytesSync();
    final now = DateTime.now().millisecondsSinceEpoch;
    stores.gallery.initialResults = [
      for (var i = 0; i < 4; i++)
        ResultImage(
          id: 'g$i',
          width: 64,
          height: 64,
          seed: i,
          createdAt: now - i * 1000,
          bytes: bytes,
        ),
    ];
    stores.gallery.seq = 4;
    await tester.runAsync(() async {
      for (final key in [
        'hint_grid_longpress',
        'hint_save_longpress',
        'hint_strip_swipe',
      ]) {
        await stores.prefs.write(key: key, value: '1');
      }
    });

    final c = _container(
      stores,
      extraOverrides: [
        galleryCharTagsProvider.overrideWith(
          () => _FakeCharTags(const <String, List<GroupTag>>{
            'g0': [(key: 'char_a', label: '角色A')],
            'g1': [(key: 'char_a', label: '角色A')],
            'g2': [(key: 'char_b', label: '角色B')],
            'g3': [(key: 'char_b', label: '角色B')],
          }),
        ),
      ],
    );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: AppTheme.light(),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showGalleryGrid(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部相册'));
    await tester.pumpAndSettle();

    // 切到按角色分组并点进「角色A」单堆
    await tester.tap(find.text('按时间'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('按角色'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('角色A'));
    await tester.pumpAndSettle();

    // 进入多选并点全选：只应选中角色A的 2 张，不应把角色B的 2 张也勾上
    await tester.tap(find.text('多选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选'));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 张'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('快筛页遭遇外部删图与撤销时恢复到原位置不跳过已恢复图', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final stores = AppStores.ephemeral();
    final bytes = File('assets/app_icon.png').readAsBytesSync();
    final now = DateTime.now().millisecondsSinceEpoch;
    stores.gallery.initialResults = [
      for (var i = 0; i < 3; i++)
        ResultImage(
          id: 'c$i',
          width: 64,
          height: 64,
          seed: i,
          createdAt: now - i * 1000,
          staged: true,
          bytes: bytes,
        ),
    ];
    stores.gallery.seq = 3;
    final c = _container(stores);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: AppTheme.light(),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showGalleryCullPage(
                  context,
                  imageIds: const ['c0', 'c1', 'c2'],
                  title: '暂存相册',
                ),
                child: const Text('cull'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('cull'));
    await tester.pumpAndSettle();
    expect(find.text('1/3'), findsOneWidget);

    // 删掉第 1 张（c0）
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    expect(c.read(galleryProvider).trash.map((t) => t.image.id), ['c0']);

    // 外部异步删掉 c1，快筛页自动跳到 c2
    c.read(galleryProvider.notifier).deleteResults(['c1']);
    await tester.pumpAndSettle();

    // 点撤销：应准确恢复 c0 并回到 c0，不再因为 c1 空洞把视图顶回 c2
    await tester.tap(find.byIcon(Icons.undo));
    await tester.pumpAndSettle();
    expect(c.read(galleryProvider).results.map((r) => r.id), contains('c0'));
    expect(find.text('1/3'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('图库引导在 360×640 与 1.3 倍字号下无溢出，中文第 2 页文案指向左下角', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    for (final locale in [const Locale('zh'), const Locale('en')]) {
      final stores = AppStores.ephemeral();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [appStoresProvider.overrideWithValue(stores)],
          child: MaterialApp(
            locale: locale,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            theme: AppTheme.light(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.3)),
              child: child!,
            ),
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () =>
                      showGalleryWorkflowGuide(context, stores.prefs),
                  child: const Text('guide'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('guide'));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 1800));
      await tester.pump(const Duration(milliseconds: 1800));
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const ValueKey('gallery-guide-primary')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 2500));
      if (locale.languageCode == 'zh') {
        expect(find.textContaining('左下角'), findsWidgets);
        expect(find.textContaining('左上角'), findsNothing);
      }
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const ValueKey('gallery-guide-primary')));
      await tester.pumpAndSettle();
      expect(needsGalleryWorkflowGuide(stores.prefs), isFalse);
    }
  });

  testWidgets('调参弹窗小跨度连续参数加减有效、无浮点尾数漂移且非负参数屏蔽负号', (tester) async {
    double? result;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: AppTheme.light(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await showParamInput(
                  context,
                  title: '步幅',
                  value: 0.57,
                  min: 0,
                  max: 0.6,
                );
              },
              child: const Text('param'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('param'));
    await tester.pumpAndSettle();

    // 0.6 / 100 = 0.006 < 0.01，最小显示步长保底为 0.01，点 + 应推进到 0.58（无尾数漂移）
    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    final tf = tester.widget<TextField>(find.byType(TextField));
    expect(tf.controller!.text, '0.58');

    // min >= 0 时输入负号被过滤
    await tester.enterText(find.byType(TextField), '-0.58');
    await tester.pumpAndSettle();
    expect(tf.controller!.text, '0.58');

    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(result, 0.58);
  });
}
