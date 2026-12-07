import 'package:flutter/foundation.dart'
    show LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import 'core/app_info.dart';
import 'core/auth/auth_mode.dart';
import 'core/auth/credential_store.dart';
import 'core/auth/secure_storage.dart';
import 'core/live_progress/live_progress.dart';
import 'core/net/url_session.dart';
import 'core/platform/drop_import.dart';
import 'core/platform/platform_support.dart';
import 'core/store/app_stores.dart';
import 'core/store/gen_settings.dart';
import 'core/theme/app_theme.dart';
import 'core/theme/theme_settings.dart';
import 'core/ui/ime_shift_select.dart';
import 'core/ui/input_focus_guard.dart';
import 'core/ui/nav_bar_guard.dart';
import 'core/util/haptics.dart';
import 'core/util/image_scramble.dart' show registerPngPkgLicense;
import 'features/generate/widgets/common.dart' show hintSnack, sharedAxisRoute;
import 'features/import/import_panel.dart';
import 'features/onboarding/welcome_page.dart';
import 'features/profile/account_page.dart';
import 'features/shell/app_shell.dart';
import 'features/editor/data/local_tag_db.dart';
import 'features/cloud_gallery/cloud_gallery_state.dart';
import 'features/cloud_sync/cloud_sync_state.dart';
import 'features/online_gallery/online_gallery_credentials.dart';
import 'l10n/l10n.dart';

final _inputFocusGuard = InputFocusGuard();

Future<void> main() async {
  // iOS:整个 App 的默认 HTTP 客户端换成 URLSession(见 url_session.dart),各处
  // `http.Client()` / `http.get` 不用改。binding 初始化也得包在里面 —— 手势、
  // 平台消息的回调跟着初始化时所在的 zone 走,包在外面的话那些回调里发的请求
  // 又会落回 dart:io。
  if (useUrlSession) return http.runWithClient(_boot, newUrlSessionClient);
  return _boot();
}

Future<void> _boot() async {
  WidgetsFlutterBinding.ensureInitialized();
  registerPngPkgLicense();
  _registerBundledLicenses();
  // 离线词库索引与存档并行读:它不压缩存、引擎直接 mmap,几毫秒就好。装好后
  // 注音 / 热度反查从第一帧起就是同步可用的,不再有开机「灌注」这一步。
  final tagDb = LocalTagDb();
  final tagDbReady = tagDb.install();
  // 启动装载持久化状态(工作台存档 + 图库索引 + 设置;失败按首启空档降级)。
  // 外观预读(首帧不闪色)现在直接取内存态 —— 设置已随 AppStores 一次读全,
  // 不再需要第二笔 I/O,也不必再解一次 Keystore。
  // iOS:老版本存下的 Keychain 条目改成「首次解锁后可读」。要赶在设置迁移
  // (AppStores 里的 PrefsStore)之前 —— 级别不同的条目它读不到。
  await migrateAppleKeychainAccessibility();
  final stores = await AppStores.open();
  // 凭据出口:平时走 Keystore 加密存储,这台机留不住时改存文件。要排在 AppStores
  // 之后 —— 判定用得上它刚从加密存储迁出来的接入方式。
  final creds = await CredentialStore.open(stores.prefs);
  await tagDbReady;
  final themeInit = loadThemeSettings(stores.prefs);
  runApp(
    ProviderScope(
      overrides: [
        appStoresProvider.overrideWithValue(stores),
        secureStorageProvider.overrideWithValue(creds),
        themeInitProvider.overrideWithValue(themeInit),
        localTagDbProvider.overrideWithValue(tagDb),
      ],
      child: const PlanaApp(),
    ),
  );
  // 注册即挂到 binding 观察者列表(强引用,不会被 GC):
  // 退后台/失焦即刻把防抖窗口里的工作台/图库索引落盘,进程被杀不丢。
  AppLifecycleListener(
    onStateChange: (s) {
      if (s == AppLifecycleState.inactive || s == AppLifecycleState.paused) {
        stores.flushNow();
      }
    },
  );
  stores.postBootMaintenance(); // 选图器缓存清扫 + blob GC(延迟后台跑)
}

void _registerBundledLicenses() {
  LicenseRegistry.addLicense(() async* {
    yield const LicenseEntryWithLineBreaks(
      ['anime_censor_detection (censor_n.mlpackage)'],
      'MIT License\n\n'
      'Source: https://huggingface.co/deepghs/anime_censor_detection (censor_detect_v1.0_n)\n'
      'Converted to Core ML for local on-device inference only.',
    );
    yield const LicenseEntryWithLineBreaks(
      ['Auto-NovelAI-Refactor (danbooru.tagidx)'],
      'GNU General Public License v3.0\n\n'
      'Source: https://github.com/zhulinyv/Auto-NovelAI-Refactor',
    );
    yield const LicenseEntryWithLineBreaks(
      ['nai5-prompting (comic sections)'],
      'GNU General Public License v3.0\n\n'
      'Source: https://github.com/Miint-Sunny/nai5-prompting',
    );
    yield const LicenseEntryWithLineBreaks(
      ['t5_tokenizer.json'],
      'Copyright Anlatan. Bundled solely for client-side NovelAI token counting.',
    );
  });
}

class PlanaApp extends ConsumerStatefulWidget {
  const PlanaApp({super.key});

  @override
  ConsumerState<PlanaApp> createState() => _PlanaAppState();
}

class _PlanaAppState extends ConsumerState<PlanaApp> {
  final _navigatorKey = GlobalKey<NavigatorState>();
  late final DropImportBridge _dropBridge;
  bool _dropPanelOpen = false;
  DropImportState _dropState = DropImportState.idle;

  @override
  void initState() {
    super.initState();
    _dropBridge = DropImportBridge();
    _dropBridge.attach(_openDroppedImage, onStateChanged: _setDropState);
    // 自动同步要常驻:出新图、回前台都由它自己盯着,不等用户打开同步页。
    if (isIOSPlatform) ref.read(cloudSyncProvider);
    // 云端图库同理:连着的话出新图就传,本机没原图时图库靠它从云端取
    ref.read(cloudGalleryProvider);
    // Danbooru 的 UA 要带账号 ID(见 user_agent.dart):凭据先读进来,补全面板的
    // wiki 图、图库缩略图从第一张起就带上,不必等打开在线画廊
    ref.read(onlineGalleryCredentialsProvider);
  }

  @override
  void dispose() {
    _dropBridge.detach();
    super.dispose();
  }

  Future<void> _openDroppedImage(DroppedImage image) async {
    _setDropState(DropImportState.idle);
    if (_dropPanelOpen || !mounted) return;
    var navigator = _navigatorKey.currentState;
    if (navigator == null) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      navigator = _navigatorKey.currentState;
    }
    if (navigator == null) return;

    _dropPanelOpen = true;
    try {
      await navigator.push<void>(
        sharedAxisRoute(
          ImportImagePanel(
            bytes: image.bytes,
            fileName: image.fileName,
            displayName: image.displayName,
          ),
        ),
      );
    } finally {
      _dropPanelOpen = false;
    }
  }

  void _setDropState(DropImportState state) {
    if (mounted && state != _dropState) setState(() => _dropState = state);
  }

  Object? _themeKey;
  (ThemeData, ThemeData)? _themes;

  /// 两套主题按「种子 + 配色风格」缓存:切触感、版式这类偏好不必重算 ThemeData。
  (ThemeData, ThemeData) _themesFor(Object key, ThemeSettings ts) {
    if (_themeKey == key && _themes != null) return _themes!;
    _themeKey = key;
    return _themes = (
      switch (ts.floatAccent) {
        final a? => AppTheme.float(Brightness.light, a),
        null => AppTheme.light(ts.seed.color, ts.variant),
      },
      switch (ts.floatAccent) {
        final a? => AppTheme.float(Brightness.dark, a),
        null => AppTheme.dark(ts.seed.color, ts.variant),
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    // 触感开关同步到全局出口(调用点在手势/绘制层,拿不到 ref,只能这样递)。
    // 单独监听,切触感时不重建整个 MaterialApp。
    Haptics.enabled = ref.read(themeSettingsProvider).haptics;
    ref.listen<bool>(
      themeSettingsProvider.select((s) => s.haptics),
      (_, v) => Haptics.enabled = v,
    );
    final (mode, language, themeKey) = ref.watch(
      themeSettingsProvider.select(
        (s) => (s.mode, s.language, (s.seedKey, s.variant)),
      ),
    );
    final (lightTheme, darkTheme) = _themesFor(
      themeKey,
      ref.read(themeSettingsProvider),
    );
    return MaterialApp(
      navigatorKey: _navigatorKey,
      title: kAppName,
      debugShowCheckedModeBanner: false,
      theme: lightTheme,
      darkTheme: darkTheme,
      themeMode: mode,
      locale: language.isEmpty ? null : Locale(language),
      supportedLocales: kSupportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      navigatorObservers: [_inputFocusGuard],
      // 一层 builder 里办三件事:输入法选择模式下方向键扩选(见
      // [ImeShiftSelect])、三键导航机上整个应用让出系统导航栏(见
      // [NavBarGuard]),以及在最上层盖拖放导入浮层(桌面端拖文件进来时)。
      builder: (context, child) {
        syncL10nNow(context);
        LiveProgress.instance.syncChannelNames(context.l10n);
        return ImeShiftSelect(
          child: NavBarGuard(
            child: Stack(
              fit: StackFit.expand,
              children: [
                child ?? const SizedBox.shrink(),
                if (_dropState != DropImportState.idle)
                  _DropImportOverlay(state: _dropState),
              ],
            ),
          ),
        );
      },
      home: const _AuthGate(),
    );
  }
}

class _DropImportOverlay extends StatelessWidget {
  const _DropImportOverlay({required this.state});

  final DropImportState state;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final loading = state == DropImportState.loading;
    return IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.scrim.withValues(alpha: .18),
          border: Border.all(color: scheme.primary, width: 3),
        ),
        child: Center(
          child: Material(
            color: scheme.surface,
            elevation: 4,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (loading)
                    SizedBox.square(
                      dimension: 22,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.5,
                        color: scheme.primary,
                      ),
                    )
                  else
                    Icon(
                      Icons.add_photo_alternate_outlined,
                      color: scheme.primary,
                    ),
                  const SizedBox(width: 10),
                  Text(
                    loading ? '正在读取图片…' : '松开以导入图片',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 启动 gate:欢迎流程没走完(没过通知那步)或没选接入方式 → 欢迎页;
/// 否则主界面。首帧 loading 时垫占位,避免闪主界面。
class _AuthGate extends ConsumerWidget {
  const _AuthGate();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(authModeProvider);
    final gs = ref.watch(genSettingsProvider);
    if (mode.isLoading || gs.isLoading) return const _SplashHold();
    // 读失败一律按首启处理:宁可多走一次欢迎,也不让人卡在空界面
    final primed = gs.value?.notifyPrimed ?? false;
    if (!primed || mode.value == null) return const WelcomePage();
    return const _CredentialLostHint(child: AppShell());
  }
}

/// 加密存储这次启动被系统清过(见 [CredentialStore])时,进主界面提示一次。
class _CredentialLostHint extends ConsumerStatefulWidget {
  const _CredentialLostHint({required this.child});

  final Widget child;

  @override
  ConsumerState<_CredentialLostHint> createState() =>
      _CredentialLostHintState();
}

class _CredentialLostHintState extends ConsumerState<_CredentialLostHint> {
  @override
  void initState() {
    super.initState();
    final creds = ref.read(secureStorageProvider);
    if (creds is! CredentialStore || !creds.takeLostNotice()) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      hintSnack(
        context,
        context.l10n.keyWiped,
        icon: Icons.key_off_outlined,
        actionLabel: context.l10n.goToAdd,
        onAction: () {
          if (mounted) {
            Navigator.of(context).push(sharedAxisRoute(const AccountPage()));
          }
        },
      );
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _SplashHold extends StatelessWidget {
  const _SplashHold();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Icon(
          Icons.auto_awesome,
          size: 40,
          color: Theme.of(context).colorScheme.primary,
        ),
      ),
    );
  }
}
