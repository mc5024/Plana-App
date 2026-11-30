import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/auth/secure_storage.dart';
import '../../core/net/s3_client.dart';
import '../../core/platform/background_task.dart';
import '../../core/store/app_stores.dart';
import '../../core/util/log.dart';
import '../gallery/gallery_state.dart';
import '../gallery/gallery_store.dart' show GalleryRestoreFiles;
import '../gallery/models.dart';
import 'cloud_gallery_config.dart';
import 'cloud_gallery_engine.dart';

const Object _unset = Object();
const _settingsKey = 'cloud_gallery_settings';

/// 连接参数整份进钥匙串(含 Secret),不进普通设置。
const _configKey = 'cloud_gallery_config_v1';

class CloudGalleryState {
  const CloudGalleryState({
    this.loaded = false,
    this.config,
    this.settings = const CloudGallerySettings(),
    this.running = false,
    this.phase = CloudGalleryPhase.checking,
    this.done = 0,
    this.total = 0,
    this.lastSyncAt = 0,
    this.lastReport,
    this.error,
    this.remoteOnly = const {},
    this.usage,
    this.cacheBytes = 0,
  });

  /// 钥匙串读完了(没读完时页面别急着显示「未连接」)。
  final bool loaded;

  /// 连着的桶;null = 没连。
  final CloudGalleryConfig? config;
  final CloudGallerySettings settings;
  final bool running;

  /// 只在 [running] 时有意义;[done] / [total] 是这一阶段内的计数。
  final CloudGalleryPhase phase;
  final int done;
  final int total;
  final int lastSyncAt;
  final CloudGalleryReport? lastReport;
  final String? error;

  /// 原图只在云端的作品 id(图库点开时先垫缩略图)。
  final Set<String> remoteOnly;

  /// 云端占用;null = 还没查过。
  final CloudUsage? usage;

  /// 本机原图缓存的占用。
  final int cacheBytes;

  bool get connected => config != null;

  CloudGalleryState copyWith({
    bool? loaded,
    Object? config = _unset,
    CloudGallerySettings? settings,
    bool? running,
    CloudGalleryPhase? phase,
    int? done,
    int? total,
    int? lastSyncAt,
    Object? lastReport = _unset,
    Object? error = _unset,
    Set<String>? remoteOnly,
    Object? usage = _unset,
    int? cacheBytes,
  }) => CloudGalleryState(
    loaded: loaded ?? this.loaded,
    config: config == _unset ? this.config : config as CloudGalleryConfig?,
    settings: settings ?? this.settings,
    running: running ?? this.running,
    phase: phase ?? this.phase,
    done: done ?? this.done,
    total: total ?? this.total,
    lastSyncAt: lastSyncAt ?? this.lastSyncAt,
    lastReport: lastReport == _unset
        ? this.lastReport
        : lastReport as CloudGalleryReport?,
    error: error == _unset ? this.error : error as String?,
    remoteOnly: remoteOnly ?? this.remoteOnly,
    usage: usage == _unset ? this.usage : usage as CloudUsage?,
    cacheBytes: cacheBytes ?? this.cacheBytes,
  );
}

final cloudGalleryProvider =
    NotifierProvider<CloudGalleryNotifier, CloudGalleryState>(
      CloudGalleryNotifier.new,
    );

/// 这张的原图是不是只在云端(图库大图据此先垫缩略图、显示「从云端加载」)。
final cloudRemoteOnlyProvider = Provider.family<bool, String>(
  (ref, id) =>
      ref.watch(cloudGalleryProvider.select((s) => s.remoteOnly.contains(id))),
);

class CloudGalleryNotifier extends Notifier<CloudGalleryState> {
  CloudGalleryEngine? _engine;
  Timer? _autoTimer;
  bool _again = false;

  /// 正在把云端拉回的记录插进图库:那几张不是新出的图,别为它们再排一轮同步。
  bool _restoring = false;

  FlutterSecureStorage get _secure => ref.read(secureStorageProvider);

  @override
  CloudGalleryState build() {
    ref.listen<GalleryState>(galleryProvider, (prev, next) {
      if (prev == null || _restoring || !state.connected) return;
      final before = {for (final r in prev.results) r.id};
      if (next.results.any((r) => !before.contains(r.id))) {
        // 连续出图时攒一攒,不必每张都单独过一遍云端
        _scheduleAuto(const Duration(seconds: 4));
      }
    });
    final lifecycle = AppLifecycleListener(
      onResume: () {
        final since = DateTime.now().millisecondsSinceEpoch - state.lastSyncAt;
        if (since > 60 * 1000) _scheduleAuto(const Duration(seconds: 2));
      },
    );
    ref.onDispose(() {
      _autoTimer?.cancel();
      lifecycle.dispose();
      _engine?.onChanged = null;
    });
    // 连上之前,图库读不在本机的图先等这一步(见 GalleryStore.remoteReady):
    // 否则启动那一刻只在云端的图都被当成「没有」,画布、历史栏要等重读才出来
    final gallery = ref.read(appStoresProvider).gallery;
    final ready = Future.microtask(_init).catchError((Object e) {
      logd('[cloud-gallery] 启动连接失败: $e');
    });
    gallery.remoteReady = ready;
    unawaited(
      ready.whenComplete(() {
        if (identical(gallery.remoteReady, ready)) gallery.remoteReady = null;
      }),
    );
    return CloudGalleryState(settings: _readSettings());
  }

  CloudGallerySettings _readSettings() {
    try {
      final raw = ref.read(prefsStoreProvider).get(_settingsKey);
      if (raw == null || raw.isEmpty) return const CloudGallerySettings();
      return CloudGallerySettings.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
    } catch (_) {
      return const CloudGallerySettings();
    }
  }

  Future<void> _patchSettings(
    CloudGallerySettings Function(CloudGallerySettings) change,
  ) async {
    final next = change(state.settings);
    state = state.copyWith(settings: next);
    _engine?.cloudOnly = next.cloudOnly;
    try {
      await ref
          .read(prefsStoreProvider)
          .write(key: _settingsKey, value: jsonEncode(next.toJson()));
    } catch (_) {}
  }

  Future<void> _init() async {
    CloudGalleryConfig? config;
    try {
      final raw = await _secure.read(key: _configKey);
      if (raw != null && raw.isNotEmpty) {
        final c = CloudGalleryConfig.fromJson(jsonDecode(raw));
        if (c.complete) config = c;
      }
    } catch (e) {
      logd('[cloud-gallery] 读取连接参数失败: $e');
    }
    if (!ref.mounted) return;
    if (config == null) {
      state = state.copyWith(loaded: true);
      return;
    }
    try {
      final engine = await _attach(config);
      if (!ref.mounted) return;
      state = state.copyWith(
        loaded: true,
        config: config,
        lastSyncAt: engine.lastSyncAt,
        remoteOnly: engine.remoteOnlyIds,
      );
      // 避开启动高峰:图库水合、blob GC 都在头几秒
      _scheduleAuto(const Duration(seconds: 10));
    } catch (e) {
      if (ref.mounted) {
        state = state.copyWith(loaded: true, config: config, error: '$e');
      }
    }
  }

  Future<CloudGalleryEngine> _engineFor() async {
    final existing = _engine;
    if (existing != null) return existing;
    final stores = ref.read(appStoresProvider);
    Directory cacheRoot;
    try {
      cacheRoot = await getApplicationCacheDirectory();
    } catch (_) {
      cacheRoot = Directory('${stores.root.path}/cache');
    }
    final engine = CloudGalleryEngine(
      gallery: stores.gallery,
      blobs: stores.blobs,
      supportRoot: stores.root,
      cacheRoot: cacheRoot,
    )..cloudOnly = state.settings.cloudOnly;
    await engine.load();
    engine.onChanged = () {
      if (ref.mounted) state = state.copyWith(remoteOnly: engine.remoteOnlyIds);
    };
    return _engine ??= engine;
  }

  Future<CloudGalleryEngine> _attach(CloudGalleryConfig config) async {
    final engine = await _engineFor();
    await engine.attach(
      S3Client(config.toS3()!),
      prefix: config.cleanPrefix,
      fingerprint: config.fingerprint,
    );
    ref.read(appStoresProvider).gallery.remote = engine;
    return engine;
  }

  /// 先试连(列目录 + 写读删一个小文件),通过了才存进钥匙串、开始同步。
  /// 返回出错原因;成功返回 null。
  Future<String?> connect(CloudGalleryConfig config) async {
    if (state.running) return '正在同步，等这一轮结束再改';
    final s3 = config.toS3();
    if (s3 == null) return '还没填全：地址、桶名、Access Key ID、Secret 都要填';
    final probe = S3Client(s3);
    try {
      await CloudGalleryEngine.probe(probe, config.cleanPrefix);
    } on S3Exception catch (e) {
      return e.message;
    } catch (e) {
      return '连不上：$e';
    } finally {
      probe.close();
    }
    try {
      await _secure.write(key: _configKey, value: jsonEncode(config.toJson()));
    } catch (e) {
      return '密钥存不进钥匙串：$e';
    }
    if (!ref.mounted) return null;
    final CloudGalleryEngine engine;
    try {
      engine = await _attach(config);
    } catch (e) {
      return '$e';
    }
    if (!ref.mounted) return null;
    state = state.copyWith(
      config: config,
      lastSyncAt: engine.lastSyncAt,
      lastReport: null,
      error: null,
      usage: null,
      remoteOnly: engine.remoteOnlyIds,
    );
    unawaited(sync().then((_) => refreshUsage()));
    return null;
  }

  /// 断开:不再同步、不再从云端取图。云端的图原样留着;本机账本也留着,
  /// 之后连回同一个桶接着用。[forget] 连账本和原图缓存一起清。
  Future<void> disconnect({bool forget = false}) async {
    if (state.running) return;
    _autoTimer?.cancel();
    ref.read(appStoresProvider).gallery.remote = null;
    final engine = _engine;
    if (engine != null) {
      if (forget) {
        await engine.forget();
      } else {
        engine.detach();
      }
    }
    try {
      await _secure.delete(key: _configKey);
    } catch (_) {}
    if (!ref.mounted) return;
    state = state.copyWith(
      config: null,
      lastReport: null,
      error: null,
      usage: null,
      remoteOnly: forget ? const <String>{} : state.remoteOnly,
    );
  }

  Future<void> setAuto(bool value) =>
      _patchSettings((s) => s.copyWith(auto: value));

  /// 切「只留云端」。打开后马上跑一轮,把传好的原图从本机挪走。
  Future<void> setCloudOnly(bool value) async {
    await _patchSettings((s) => s.copyWith(cloudOnly: value));
    if (value && state.connected) unawaited(sync());
  }

  void _scheduleAuto(Duration delay) {
    if (!state.connected || !state.settings.auto) return;
    _autoTimer?.cancel();
    _autoTimer = Timer(delay, () => unawaited(sync(auto: true)));
  }

  List<ResultImage> _live() => ref.read(galleryProvider).results;

  List<ResultImage> _trashed() => [
    for (final t in ref.read(galleryProvider).trash) t.image,
  ];

  Future<List<String>> _restore(
    List<({ResultImage image, GalleryRestoreFiles files})> items,
  ) async {
    _restoring = true;
    try {
      return await ref.read(galleryProvider.notifier).addFromCloud(items);
    } finally {
      _restoring = false;
    }
  }

  /// 跑一轮同步。正在跑时再要一轮会排到这轮后面,不并发。
  /// [auto] 那轮出错不打扰,等用户进页面再看。
  Future<CloudGalleryReport?> sync({
    bool restoreAll = false,
    bool auto = false,
  }) async {
    final engine = _engine;
    if (!state.connected || engine == null || !engine.attached) return null;
    if (state.running) {
      _again = true;
      return null;
    }
    _autoTimer?.cancel();
    state = state.copyWith(
      running: true,
      phase: CloudGalleryPhase.checking,
      done: 0,
      total: 0,
      error: null,
    );
    try {
      // 出完图紧接着切走是常事:要一段后台时间把这轮传完
      final report = await BackgroundTask.run(
        'cloud_gallery',
        () => engine.sync(
          live: _live,
          trashed: _trashed,
          restore: _restore,
          vanish: (ids) =>
              ref.read(galleryProvider.notifier).removeVanished(ids),
          restoreAll: restoreAll,
          onProgress: _progress,
        ),
      );
      if (!ref.mounted) return report;
      state = state.copyWith(
        running: false,
        lastSyncAt: engine.lastSyncAt,
        lastReport: report,
        remoteOnly: engine.remoteOnlyIds,
        error: report.failed > 0
            ? '${report.failed} 张没同步成功：${report.firstError}'
            : null,
      );
      if (!report.idle && state.usage != null) unawaited(refreshUsage());
      return report;
    } catch (e) {
      if (ref.mounted) {
        state = state.copyWith(
          running: false,
          error: auto && e is S3Exception && e.transient ? null : '$e',
        );
      }
      return null;
    } finally {
      if (_again && ref.mounted) {
        _again = false;
        _scheduleAuto(const Duration(seconds: 1));
      }
    }
  }

  void _progress(CloudGalleryPhase phase, int done, int total) {
    if (ref.mounted) {
      state = state.copyWith(phase: phase, done: done, total: total);
    }
  }

  /// 把只在云端的原图全部下载回本机。返回下载成功的张数;失败原因在 error。
  Future<int?> downloadAll() async {
    final engine = _engine;
    if (!state.connected || engine == null || state.running) return null;
    state = state.copyWith(
      running: true,
      phase: CloudGalleryPhase.downloading,
      done: 0,
      total: 0,
      error: null,
    );
    try {
      final r = await BackgroundTask.run(
        'cloud_gallery_download',
        () => engine.downloadAll(onProgress: _progress),
      );
      if (!ref.mounted) return r.done;
      state = state.copyWith(
        running: false,
        remoteOnly: engine.remoteOnlyIds,
        error: r.failed > 0 ? '${r.failed} 张没下载下来，稍后再试' : null,
      );
      unawaited(refreshCache());
      return r.done;
    } catch (e) {
      if (ref.mounted) state = state.copyWith(running: false, error: '$e');
      return null;
    }
  }

  /// 查云端占用和本机缓存占用。
  Future<void> refreshUsage() async {
    final engine = _engine;
    if (engine == null || !engine.attached) return;
    unawaited(refreshCache());
    try {
      final usage = await engine.usage();
      if (ref.mounted) state = state.copyWith(usage: usage);
    } catch (e) {
      logd('[cloud-gallery] 查占用失败: $e');
    }
  }

  Future<void> refreshCache() async {
    final engine = _engine;
    if (engine == null) return;
    final bytes = await engine.cache.sizeBytes();
    if (ref.mounted) state = state.copyWith(cacheBytes: bytes);
  }

  /// 清掉本机原图缓存(只留云端时最近看过的原图),之后点开再从云端拉。
  Future<void> clearCache() async {
    final engine = _engine ?? await _engineFor();
    await engine.cache.clear();
    if (ref.mounted) state = state.copyWith(cacheBytes: 0);
  }

  /// 存储页用:原图缓存的目录(没连过云端也可能有残留)。
  Future<Directory> cacheDir() async => (await _engineFor()).cache.dir;

  /// 只在云端的张数与大小。
  ({int count, int bytes}) get remoteOnlyTotal =>
      _engine?.remoteOnlyTotal ?? (count: 0, bytes: 0);
}
