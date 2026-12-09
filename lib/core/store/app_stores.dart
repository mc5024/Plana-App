import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../features/assistant/application/session_repository.dart';
import '../../features/editor/data/trans_cache_store.dart';
import '../../features/gallery/albums/album_models.dart'
    show allPhotosBrowseKey;
import '../../features/gallery/gallery_store.dart';
import '../../features/gallery/albums/album_store.dart';
import '../../features/generate/canvas_history.dart';
import '../../features/generate/workspace_store.dart';
import '../../features/stats/key_ledger.dart';
import '../net/remote_image.dart';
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
    this.ledger,
    this.assistant,
    this.prefs,
    this.albums,
    this.history,
    this.transCache,
    this._root, {
    this._fallbackTemp = false,
  });

  final Directory _root;
  final bool _fallbackTemp;

  final BlobStore blobs;
  final WorkspaceStore workspace;
  final GalleryStore gallery;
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

  /// AI 助手规则预设独立文件(`<support>/assistant/rule_presets.json`),不与 settings.json 混存。
  File get rulesFile => File('${_root.path}/assistant/rule_presets.json');

  /// 测试用空档:临时目录、不读盘;写入尽力而为。
  factory AppStores.ephemeral() {
    final root = Directory.systemTemp.createTempSync('plana_stores');
    RemoteImageStore.bind(root);
    final blobs = BlobStore(root);
    final workspace = WorkspaceStore(blobs, root);
    return AppStores._(
      blobs,
      workspace,
      GalleryStore(blobs, root),
      KeyLedgerStore(root),
      SessionRepository(blobs, root),
      PrefsStore.emptyForTest(root),
      AlbumStore(root),
      CanvasHistoryStore(workspace, root),
      TransCacheStore(root),
      root,
    );
  }

  /// [rootOverride]:测试指定根目录(生产走平台 support 目录)。
  static Future<AppStores> open({Directory? rootOverride}) async {
    Directory root;
    var fallbackTemp = false;
    if (rootOverride != null) {
      root = rootOverride;
    } else {
      try {
        root = await getApplicationSupportDirectory();
      } catch (_) {
        root = Directory.systemTemp; // 拿不到目录的极端兜底:本次会话内存态可用
        fallbackTemp = true;
      }
    }
    // 远端图缓存目录:ImageProvider 拿不到 ref,只能挂静态量,这里是唯一
    // 知道 root 的地方(见 RemoteImageStore)。
    RemoteImageStore.bind(root);
    final blobs = BlobStore(root);
    final workspace = WorkspaceStore(blobs, root);
    final gallery = GalleryStore(blobs, root);
    final albums = AlbumStore(root);
    final ledger = KeyLedgerStore(root);
    final assistant = SessionRepository(blobs, root);
    final transCache = TransCacheStore(root);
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
      ledger.load(),
      assistant.load(),
      transCache.load(),
    ]);
    // 已有相册/收藏归属但仍标着 staged 的历史冲突图在启动期归一，防止从相册隐身。
    if (!albums.readOnly) {
      final memberIds = {
        for (final e in albums.data.memberships.entries)
          if (e.value.isNotEmpty) e.key,
      };
      gallery.normalizeStagedOnBoot(memberIds);
    }
    // 存量老用户升级迁移：已有非暂存老图且未显式选过浏览相册时，默认落回「全部相册」。
    if (!prefs.loadFailed && gallery.initialResults.any((r) => !r.staged)) {
      _migrateLegacyBrowseAlbum(prefs);
    }
    return AppStores._(
      blobs,
      workspace,
      gallery,
      ledger,
      assistant,
      prefs,
      albums,
      CanvasHistoryStore(workspace, root),
      transCache,
      root,
      fallbackTemp: fallbackTemp,
    );
  }

  static void _migrateLegacyBrowseAlbum(PrefsStore prefs) {
    const key = 'ui_prefs';
    try {
      final raw = prefs.get(key);
      final Map<String, dynamic> map;
      if (raw == null || raw.isEmpty) {
        map = <String, dynamic>{};
      } else {
        final decoded = jsonDecode(raw);
        if (decoded is! Map<String, dynamic>) return;
        map = Map<String, dynamic>.of(decoded);
      }
      final existing = map['galleryBrowseAlbum'];
      if (existing is String && existing.isNotEmpty) return;
      map['galleryBrowseAlbum'] = allPhotosBrowseKey;
      prefs.write(key: key, value: jsonEncode(map));
    } catch (_) {}
  }

  /// 退后台/失焦即刻把防抖窗口里的挂起状态落盘(进程被杀不丢)。
  void flushNow() {
    workspace.flush();
    gallery.flushIndexFireAndForget();
    ledger.flush();
    assistant.flush();
    transCache.flush();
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

  /// 启动时清理已退役的遗留文件(旧本地超分模型、旧角色库缓存)。
  Future<void> clearRetiredFiles() async {
    if (_fallbackTemp) return;
    await clearRetiredUpscaleModels(root: _root);
    await clearRetiredRoleLexicon(root: _root);
  }

  /// 启动后台维护:开机先清理已退役的遗留文件,延迟几秒后再做缓存清扫、
  /// 清空图库残留回收与 blob GC(隔 [_gcEvery] 才跑一次)。
  void postBootMaintenance() {
    final bootedAt = DateTime.now();
    Future<void>(() async {
      await clearRetiredFiles();
      await Future<void>.delayed(const Duration(seconds: 6));
      await sweepPickerCache();
      await RemoteImageStore.trim();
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
