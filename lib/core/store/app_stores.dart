import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../features/assistant/application/session_repository.dart';
import '../../features/editor/data/semantic_cache_store.dart';
import '../../features/editor/data/trans_cache_store.dart';
import '../../features/gallery/gallery_store.dart';
import '../../features/gallery/albums/album_store.dart';
import '../../features/generate/canvas_history.dart';
import '../../features/generate/workspace_store.dart';
import '../../features/local_gallery/local_gallery_store.dart';
import '../../features/stats/key_ledger.dart';
import '../net/remote_image.dart';
import '../util/document_save.dart' show sweepLegacyExportCopies;
import 'atomic_file.dart';
import 'blob_store.dart';
import 'cache_sweep.dart';
import 'prefs_store.dart';
import 'storage_stats.dart';

/// 应用级持久化门面:main() 启动时 [open](读工作台存档 + 图库索引),
/// 经 [appStoresProvider] 注入;各 Notifier 从这里水合初始状态、
/// 往这里排队落盘。任何一环载入失败都按「首启空档」降级,不 brick 启动。
class AppStores {
  AppStores._(
    this.blobs,
    this.workspace,
    this.gallery,
    this.localGallery,
    this.ledger,
    this.assistant,
    this.prefs,
    this.albums,
    this.history,
    this.transCache,
    this.semanticCache,
    this._root,
  );

  final Directory _root;

  /// 应用数据根目录(平台支持目录;测试里是临时目录)。
  Directory get root => _root;

  final BlobStore blobs;
  final WorkspaceStore workspace;
  final GalleryStore gallery;
  final LocalGalleryStore localGallery;
  final AlbumStore albums;
  final KeyLedgerStore ledger;

  /// 画布历史,见 [CanvasHistoryStore]。
  final CanvasHistoryStore history;

  /// AI 助手的对话存档,见 [SessionRepository]。
  final SessionRepository assistant;

  /// 非机密设置(主题/生成参数/编辑器…),见 [PrefsStore]。
  final PrefsStore prefs;

  /// 后端翻回来的译名,见 [TransCacheStore]。
  final TransCacheStore transCache;

  /// 中文在线语义搜索问回来的结果,见 [SemanticCacheStore]。
  final SemanticCacheStore semanticCache;

  /// AI 助手规则预设独立文件(`<support>/assistant/rule_presets.json`),不与 settings.json 混存。
  File get rulesFile => File('${_root.path}/assistant/rule_presets.json');

  /// 测试用空档:临时目录、不读盘;写入尽力而为。
  factory AppStores.ephemeral() {
    final root = Directory.systemTemp.createTempSync('plana_stores');
    RemoteImageStore.bind(root);
    final blobs = BlobStore(root);
    final workspace = WorkspaceStore(blobs, root);
    final gallery = GalleryStore(blobs, root);
    return AppStores._(
      blobs,
      workspace,
      gallery,
      LocalGalleryStore(root, historyStore: gallery),
      KeyLedgerStore(root),
      SessionRepository(blobs, root),
      PrefsStore.emptyForTest(root),
      AlbumStore(root),
      CanvasHistoryStore(workspace, root),
      TransCacheStore(root),
      SemanticCacheStore(root),
      root,
    );
  }

  /// [rootOverride]:测试指定根目录(生产走平台 support 目录)。
  static Future<AppStores> open({Directory? rootOverride}) async {
    Directory root;
    if (rootOverride != null) {
      root = rootOverride;
    } else {
      try {
        root = await getApplicationSupportDirectory();
      } catch (_) {
        root = Directory.systemTemp; // 拿不到目录的极端兜底:本次会话内存态可用
      }
    }
    // 远端图缓存目录:ImageProvider 拿不到 ref,只能挂静态量,这里是唯一
    // 知道 root 的地方(见 RemoteImageStore)。
    //
    // iOS 放 Library/Caches:支持目录会进 iCloud / 电脑备份、系统也从不清理,
    // 最多 512 MB 的在线图缓存放那儿既占用户的 iCloud 空间,也不合 Apple 的
    // 存储规范;Caches 不备份,空间紧张时系统可以回收。
    RemoteImageStore.bind(
      rootOverride == null && Platform.isIOS
          ? await _cacheRootOr(root)
          : root,
    );
    final blobs = BlobStore(root);
    final workspace = WorkspaceStore(blobs, root);
    final gallery = GalleryStore(blobs, root);
    final localGallery = LocalGalleryStore(root, historyStore: gallery);
    final albums = AlbumStore(root);
    final ledger = KeyLedgerStore(root);
    final assistant = SessionRepository(blobs, root);
    final transCache = TransCacheStore(root);
    final semanticCache = SemanticCacheStore(root);
    try {
      await blobs.ensureReady();
    } catch (_) {}
    // 设置先于其余项:主题要在首帧前拿到,且它一次读全,后面各模块都走内存
    final prefs = await PrefsStore.open(root);
    await Future.wait([
      workspace.load(),
      gallery.load().then(
        (_) => albums.load(
          liveImages: {
            for (final r in gallery.initialResults) r.id,
            for (final t in gallery.initialTrash) t.image.id,
          },
        ),
      ),
      // 本地图库目录缺失/不支持时不能卡住启动
      localGallery.load().catchError((_) {}),
      ledger.load(),
      assistant.load(),
      transCache.load(),
      semanticCache.load(),
    ]);
    return AppStores._(
      blobs,
      workspace,
      gallery,
      localGallery,
      ledger,
      assistant,
      prefs,
      albums,
      CanvasHistoryStore(workspace, root),
      transCache,
      semanticCache,
      root,
    );
  }

  /// 退后台/失焦即刻把防抖窗口里的挂起状态落盘(进程被杀不丢)。
  void flushNow() {
    workspace.flush();
    gallery.flushIndex();
    localGallery.flushIndex();
    ledger.flush();
    assistant.flush();
    transCache.flush();
    semanticCache.flush();
  }

  /// 核心索引是否存在启动损坏；为真时应跳过依赖引用全集的清理。
  bool get hasCorruptCoreIndex => workspace.loadFailed || assistant.loadFailed;

  /// 聚合工作台、图库、助手与画布历史的全部活 blob 引用。
  Future<Set<String>> liveBlobRefs({bool waitIdle = true}) async {
    if (waitIdle) {
      flushNow();
      await Future.wait([
        workspace.idle,
        gallery.idle,
        assistant.idle,
        history.idle,
      ]);
    }
    return <String>{
      ...await workspace.liveRefs(),
      ...await gallery.liveRefs(),
      ...await assistant.liveRefs(),
      ...await history.liveRefs(),
    };
  }

  /// 启动后台维护(避开首帧,延迟几秒):清选图器缓存垃圾 + 远端图缓存裁剪
  /// + 清空图库的残留 + blob GC(隔 [_gcEvery] 才跑一次)。
  static Future<Directory> _cacheRootOr(Directory fallback) async {
    try {
      return await getApplicationCacheDirectory();
    } catch (_) {
      return fallback;
    }
  }

  /// iOS 老版本放在支持目录里的远端图缓存(已改放 Library/Caches),整个删掉。
  Future<void> _dropLegacyImageCache() async {
    final cur = RemoteImageStore.dir?.path;
    final old = Directory('${_root.path}/img_cache');
    if (!Platform.isIOS || cur == old.path) return;
    try {
      if (await old.exists()) await old.delete(recursive: true);
    } catch (_) {}
  }

  void postBootMaintenance() {
    final bootedAt = DateTime.now();
    Future<void>(() async {
      await Future<void>.delayed(const Duration(seconds: 6));
      await sweepPickerCache();
      await _dropLegacyImageCache();
      await sweepLegacyExportCopies();
      await RemoteImageStore.trim();
      await clearRetiredRoleLexicon();
      await gallery.sweepCleared();
      await runBlobMaintenance(bootedAt: bootedAt);
    });
  }

  /// 清理孤儿画布历史与未引用 blob；核心索引损坏时直接跳过。
  Future<void> runBlobMaintenance({DateTime? bootedAt}) async {
    if (hasCorruptCoreIndex) return;
    final now = bootedAt ?? DateTime.now();
    try {
      final canvases = workspace.initialCanvases?.canvases ?? const [];
      await history.removeOrphans({for (final c in canvases) c.id}, now);
      if (!await _gcDue(now)) return;
      final live = await liveBlobRefs();
      await blobs.gc(live);
      await writeStringAtomic(_gcStamp, '${now.millisecondsSinceEpoch}');
    } catch (_) {}
  }

  static const _gcEvery = Duration(days: 3);

  File get _gcStamp => File('${_root.path}/blob_gc_at');

  Future<bool> _gcDue(DateTime now) async {
    try {
      if (!await _gcStamp.exists()) return true;
      final at = int.tryParse((await _gcStamp.readAsString()).trim()) ?? 0;
      return now.millisecondsSinceEpoch - at >= _gcEvery.inMilliseconds;
    } catch (_) {
      return true;
    }
  }
}

final appStoresProvider = Provider<AppStores>(
  (_) => throw StateError('AppStores 未注入:main() 需 overrideWithValue'),
);

/// 非机密设置的读写出口。**新设置项一律用这个,不要再往 secure storage 塞**
/// —— 那里的 `resetOnError` 默认会在 Keystore 故障时把所有条目一起清空。
/// 见 [PrefsStore]。
final prefsStoreProvider = Provider<PrefsStore>(
  (ref) => ref.read(appStoresProvider).prefs,
);
