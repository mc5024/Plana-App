import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/auth/auth_mode.dart';
import '../../core/auth/bot_session_store.dart';
import '../../core/auth/nai_credential_login.dart';
import '../../core/auth/token_store.dart';
import '../../core/net/backend_config.dart';
import '../../core/net/bot_socket.dart';
import '../../core/net/nai_status.dart';
import '../../core/platform/platform_support.dart';
import '../../core/store/app_stores.dart';
import '../../core/store/prefs_store.dart';
import '../../core/theme/app_skin.dart';
import '../../core/theme/app_theme.dart';
import '../../core/ui/press_scale.dart';
import '../assistant/assistant_page.dart';
import '../cloud_sync/cloud_sync_progress.dart' show CloudSyncTabIcon;
import '../gallery/gallery_page.dart';
import '../gallery/gallery_state.dart';
import '../gallery/tablet_gallery_tab.dart';
import '../gallery/albums/album_models.dart';
import '../gallery/albums/album_state.dart';
import '../generate/generate_page.dart';
import '../generate/generate_state.dart';
import '../generate/generation_controller.dart';
import '../generate/models.dart' as m;
import '../generate/widgets/common.dart' show hintSnack;
import '../inspiration/inspiration_page.dart';
import '../inpaint/inpaint_overlay.dart' show inpaintSessionProvider;
import '../profile/profile_page.dart';
import '../update/update_service.dart';
import '../update/update_sheet.dart' show showUpdateSheet;
import 'float_theme_intro.dart';
import 'shell_state.dart';
import '../../l10n/l10n.dart';

/// 全局骨架:5 tab 底部导航 + PageView 切页。
///
/// **横滑翻 tab 已关掉**(physics 恒为 NeverScrollable),切页只认底部导航点按与
/// 程序跳转(生成完跳图库、缺 token 跳我的)。关掉的理由:页内本来就需要横向手势
/// (图库大图翻页、缩放平移),tab 级横滑与它们长期抢竞技场 —— 以前靠「碰一下图
/// 就锁 shell」的补丁压着,页内一有正经翻页需求就压不住了。整个横向手势层交给
/// 页面自己,shell 不再参与。
///
/// 切页也不再横推:iOS 的标签栏切页是原地换内容,横推从创作滑到我的要途经三页。
/// 现在直接跳到目标页,新页快速淡入(见 [_tabFade])。PageView 留着管各页的懒建
/// 与保活。
class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key});

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell>
    with SingleTickerProviderStateMixin {
  late final PageController _pc = PageController(
    initialPage: ref.read(shellIndexProvider),
  );

  /// 切页后新页从透明淡入。从 1 起步:冷启动的首页不淡。
  late final AnimationController _tabFade = AnimationController(
    vsync: this,
    duration: Motion.quick,
    value: 1,
  );
  late final Animation<double> _tabOpacity = _tabFade.drive(
    CurveTween(curve: Curves.easeOut),
  );

  static const _phonePages = [
    GeneratePage(),
    GalleryPage(),
    AssistantPage(),
    InspirationPage(),
    ProfilePage(),
  ];

  static const _tabletPages = [
    _TabletWorkspace(),
    // 图库页默认整页瀑布流,点一张进大图(大图就是工作台右边那份画布)
    TabletGalleryTab(),
    AssistantPage(),
    InspirationPage(),
    ProfilePage(),
  ];

  Timer? _promptTimer;
  bool? _reportedTabletMode;

  void _reportTabletMode(bool value) {
    if (_reportedTabletMode == value) return;
    _reportedTabletMode = value;
    // provider 不能在 widget build 中同步改;首帧后登记即可,用户产生生成操作
    // 前它已经就绪。旋转屏幕时同样只延后一帧。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(tabletWorkspaceProvider.notifier).set(value);
    });
  }

  @override
  void initState() {
    super.initState();
    // 预热鉴权/后端配置(懒加载 AsyncNotifier 的 storage 首读在此触发,
    // 否则冷启动后立刻点「生成」会在 loading 态被误判成未授权/没 token)。
    ref.read(tokenProvider);
    ref.read(botSessionProvider);
    ref.read(backendBaseProvider);
    // 账号密码登录的 JWT 临期静默换新(非该来源的令牌自动跳过)。
    ref.read(naiTokenAutoRefreshProvider);
    unawaited(_syncBotSocket());
    ref.listenManual(authModeProvider, (_, _) => _syncBotSocket());
    ref.listenManual(botSessionProvider, (_, _) => _syncBotSocket());
    ref.listenManual(backendBaseProvider, (_, _) => _syncBotSocket());
    final naiStatus = ref.read(naiStatusProvider.notifier)..setForeground(true);
    _life = AppLifecycleListener(
      onResume: () {
        BotSocket.instance.setForeground(true);
        unawaited(_syncBotSocket());
      },
      onShow: () => naiStatus.setForeground(true),
      onHide: () {
        BotSocket.instance.setForeground(false);
        naiStatus.setForeground(false);
      },
    );
    _schedulePrompts();
  }

  /// 出图失败提示正在等状态刷新,这期间不弹新事故提示。
  bool _genErrorPending = false;

  bool get _naiModel =>
      !m.isModalModel(ref.read(generateProvider).params.model);

  /// 新出现的图像生成异常弹一次顶部提示;当前是 Anima / Krea 时不弹。
  void _remindNaiStatus() {
    if (!mounted || _genErrorPending || !_naiModel) return;
    final status = ref.read(naiStatusProvider.notifier);
    final alert = status.unseenAlert();
    if (alert == null) return;
    status.markSeen(alert);
    final line = naiStatusLine(context.l10n, alert);
    hintSnack(
      context,
      alert.title == null ? line : '$line\n${alert.title}',
      icon: Icons.warning_amber_rounded,
      actionLabel: context.l10n.naiStatusDetails,
      onAction: () => _openUrl(alert.url),
    );
  }

  /// 出图失败提示;NovelAI 图像生成异常时附上状态和详情入口。
  Future<void> _showGenError(String err) async {
    final status = ref.read(naiStatusProvider.notifier);
    final nai = _naiModel;
    if (nai) {
      _genErrorPending = true;
      try {
        await status
            .refresh(maxAge: const Duration(minutes: 1))
            .timeout(const Duration(seconds: 3));
      } catch (_) {
      } finally {
        _genErrorPending = false;
      }
    }
    if (!mounted) return;
    final alert = nai ? naiStatusAlert(ref.read(naiStatusProvider)) : null;
    if (alert == null) {
      hintSnack(context, err, icon: Icons.error_outline);
      return;
    }
    status.markSeen(alert);
    hintSnack(
      context,
      '$err\n${naiStatusLine(context.l10n, alert)}',
      icon: Icons.error_outline,
      actionLabel: context.l10n.naiStatusDetails,
      onAction: () => _openUrl(alert.url),
    );
  }

  Future<void> _openUrl(String url) async {
    final ok = await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    );
    if (!ok && mounted) {
      hintSnack(
        context,
        context.l10n.cantOpenBrowserShort,
        icon: Icons.link_off,
      );
    }
  }

  late final AppLifecycleListener _life;

  /// bot 模式下 `/ws/bot` 前台常驻;不是 bot 模式或没会话就停掉。
  Future<void> _syncBotSocket() async {
    try {
      final mode = await ref.read(authModeProvider.future);
      final session = await ref.read(botSessionProvider.future);
      final base = await ref.read(backendBaseProvider.future);
      if (!mounted) return;
      if (mode == AuthMode.bot && session != null && base.isNotEmpty) {
        BotSocket.instance.warm(base, session.sessionId, resident: true);
      } else {
        BotSocket.instance.stop();
      }
    } catch (_) {}
  }

  /// 冷启动的两个弹窗:浮卡介绍(只弹一次)、静默查更新(24h 节流),
  /// 前一个关掉再弹下一个。
  ///
  /// 延后 3 秒:启动那几帧要留给首页和鉴权预热,弹窗不是急事。计时器**必须
  /// 存下来并在 dispose 取消** —— 裸 `Future.delayed` 在页面提前销毁后照样会醒,
  /// 属于真实泄漏(widget 冒烟测试会直接报 pending timer)。
  void _schedulePrompts() {
    final prefs = ref.read(prefsStoreProvider);
    final intro = needsFloatThemeIntro(prefs);
    final check = supportsGithubReleaseUpdate && shouldAutoCheck(prefs);
    if (!intro && !check) return;
    _promptTimer = Timer(const Duration(seconds: 3), () async {
      if (intro && mounted) await showFloatThemeIntro(context, ref);
      if (check) await _autoCheckUpdate(prefs);
    });
  }

  /// **只在真有新版时弹**,查不到/网络不通一律无声吞掉 —— 用户没主动要求检查,
  /// 不该为此看到任何失败提示。点过「跳过这个版本」的那一版也不弹。
  Future<void> _autoCheckUpdate(PrefsStore prefs) async {
    if (!mounted) return;
    try {
      final installed = await installedInfo();
      if (!installed.isKnown) return; // 非 Android / 通道缺失
      final release = await fetchLatestRelease(installed.versionName);
      await markUpdateChecked(prefs);
      // 用户点过「跳过这个版本」的不再自动弹;出了更新的版本照常弹
      if (release == null || isReleaseSkipped(prefs, release) || !mounted) {
        return;
      }
      await showUpdateSheet(
        context,
        UpdateCheck(installed: installed, release: release),
      );
    } catch (_) {
      // 静默:后台检查失败不打扰
    }
  }

  @override
  void dispose() {
    _promptTimer?.cancel();
    _life.dispose();
    _tabFade.dispose();
    _pc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final index = ref.watch(shellIndexProvider);
    final size = MediaQuery.sizeOf(context);
    // 只在真正的横屏平板启用三栏。竖屏平板继续走手机布局,否则左设置 +
    // 中画布 + 右历史会同时被压成三条窄缝。
    final tabletMode =
        size.shortestSide >= 600 &&
        size.width >= 1000 &&
        size.width > size.height;
    _reportTabletMode(tabletMode);
    final pages = tabletMode ? _tabletPages : _phonePages;

    // 索引变化(导航点按 / 生成后跳图库)→ 跳到对应页,新页淡入。
    ref.listen<int>(shellIndexProvider, (prev, next) {
      if (!_pc.hasClients) return;
      final current = _pc.page ?? _pc.initialPage.toDouble();
      if (current != next.toDouble()) {
        // 切页先收焦点。PageView 是保活的,离开时焦点还留在原页的输入框上
        // (灵感页搜索框最容易中招),之后**在任何一页**切页都会把软键盘重新
        // 顶出来一下。放在切页之前,不是切完再收 —— 否则新页淡入时照样闪一下。
        FocusManager.instance.primaryFocus?.unfocus();
        // 直接跳:途经页不建、不 tick,_TabTickerMode 也是一步翻到位。
        // 淡入途中又点别的格,从透明重新起步,不会两页叠着。
        _pc.jumpToPage(next);
        _tabFade.forward(from: 0);
      }
    });

    // 生成错误全局提示(常驻:切 tab 也不漏)
    ref.listen<GenStatus>(genStatusProvider, (prev, next) {
      final err = next.error;
      if (err == null) return;
      if (next.noToken) {
        hintSnack(
          context,
          context.l10n.setTokenFirst,
          icon: Icons.key_off_outlined,
          actionLabel: context.l10n.goToSettings,
          onAction: () =>
              ref.read(shellIndexProvider.notifier).select(kTabProfile),
        );
      } else {
        unawaited(_showGenError(err));
      }
      ref.read(generationProvider.notifier).clearError();
    });

    ref.listen(naiStatusProvider, (_, _) => _remindNaiStatus());

    // 生成侧非致命提醒(LoRA 超上限被丢弃等):图照常出,但得说一声,
    // 否则用户对着一个根本没生效的 LoRA 查半天。
    ref.listen<String?>(genNoticeProvider, (prev, next) {
      if (next == null || next.isEmpty) return;
      hintSnack(context, next, icon: Icons.info_outline);
      ref.read(genNoticeProvider.notifier).clear();
    });

    // 保存完成提示:告诉用户新图落进了哪个相册,并给一条直达的「查看」。
    ref.listen<GalleryResultPreview?>(gallerySavedNoticeProvider, (_, next) {
      if (next == null) return;
      final name = ref.read(albumsProvider).name(next.target.albumId);
      hintSnack(
        context,
        context.l10n.savedToAlbum(name),
        icon: Icons.photo_library_outlined,
        actionLabel: context.l10n.view,
        onAction: () {
          if (!mounted) return;
          if (ref.read(inpaintSessionProvider) != null) {
            hintSnack(context, context.l10n.viewAfterEditing);
            return;
          }
          if (!ref
              .read(galleryProvider)
              .results
              .any((r) => r.id == next.imageId)) {
            hintSnack(context, context.l10n.imageDeleted);
            return;
          }
          final target = ref.read(albumsProvider).exists(next.target.albumId)
              ? next.target
              : const GallerySaveTarget.all();
          ref.read(generationProvider.notifier).select(null);
          ref
              .read(galleryResultPreviewProvider.notifier)
              .show(next.imageId, target);
          ref.read(shellIndexProvider.notifier).revealGallery();
        },
      );
      ref.read(gallerySavedNoticeProvider.notifier).clear();
    });

    final pageView = FadeTransition(
      opacity: _tabOpacity,
      child: PageView(
        controller: _pc,
        // 只让程序跳页驱动;用户横滑一律不吃
        physics: const NeverScrollableScrollPhysics(),
        // **不接 onPageChanged**:页面只跟着索引走,索引只有一个来源。以前横推时
        // 途经的每一页都会上报一次,写回索引会把创作 → 灵感在半路拨成 AI 页 ——
        // 现在虽然是直接跳,也别再让页码反过来改索引。
        children: [
          for (var i = 0; i < pages.length; i++)
            _TabTickerMode(
              controller: _pc,
              index: i,
              current: index,
              child: pages[i],
            ),
        ],
      ),
    );

    if (tabletMode) {
      return Scaffold(
        body: SafeArea(
          bottom: false,
          child: Row(
            children: [
              NavigationRail(
                selectedIndex: index,
                labelType: NavigationRailLabelType.all,
                groupAlignment: -.75,
                onDestinationSelected: (i) =>
                    ref.read(shellIndexProvider.notifier).select(i),
                destinations: [
                  NavigationRailDestination(
                    icon: _NavIcon(Icons.draw_outlined, Symbols.draw_rounded),
                    selectedIcon: _NavIcon(
                      Icons.draw,
                      Symbols.draw_rounded,
                      selected: true,
                    ),
                    label: Text(context.l10n.tabCreate),
                  ),
                  NavigationRailDestination(
                    icon: _NavIcon(
                      Icons.photo_library_outlined,
                      Symbols.photo_library_rounded,
                    ),
                    selectedIcon: _NavIcon(
                      Icons.photo_library,
                      Symbols.photo_library_rounded,
                      selected: true,
                    ),
                    label: Text(context.l10n.gallery),
                  ),
                  NavigationRailDestination(
                    icon: _NavIcon(
                      Icons.auto_awesome_outlined,
                      Symbols.auto_awesome_rounded,
                    ),
                    selectedIcon: _NavIcon(
                      Icons.auto_awesome,
                      Symbols.auto_awesome_rounded,
                      selected: true,
                    ),
                    label: Text('AI'),
                  ),
                  NavigationRailDestination(
                    icon: _NavIcon(
                      Icons.lightbulb_outline,
                      Symbols.lightbulb_rounded,
                    ),
                    selectedIcon: _NavIcon(
                      Icons.lightbulb,
                      Symbols.lightbulb_rounded,
                      selected: true,
                    ),
                    label: Text(context.l10n.tabInspiration),
                  ),
                  NavigationRailDestination(
                    icon: CloudSyncTabIcon(
                      child: _NavIcon(
                        Icons.person_outline,
                        Symbols.person_rounded,
                      ),
                    ),
                    selectedIcon: CloudSyncTabIcon(
                      child: _NavIcon(
                        Icons.person,
                        Symbols.person_rounded,
                        selected: true,
                      ),
                    ),
                    label: Text(context.l10n.tabProfile),
                  ),
                ],
              ),
              VerticalDivider(
                width: 1,
                thickness: 1,
                color: context.scheme.outlineVariant,
              ),
              Expanded(child: pageView),
            ],
          ),
        ),
      );
    }

    return Scaffold(
      body: SafeArea(bottom: false, child: pageView),
      bottomNavigationBar: _NavDock(
        // 创作页的吸底栏、图库的胶片条、AI 页的输入区自带顶边,和底栏连成一块
        plain:
            index == kTabCreate ||
            index == kTabGallery ||
            index == kTabAssistant,
        child: NavigationBar(
          selectedIndex: index,
          // 重绘编辑中也允许点按切页(图库页 keep-alive,回来面板还在);
          // 仅横滑仍锁(防抢涂抹手势)。
          onDestinationSelected: (i) =>
              ref.read(shellIndexProvider.notifier).select(i),
          destinations: _pressable([
            NavigationDestination(
              icon: const _NavIcon(Icons.draw_outlined, Symbols.draw_rounded),
              selectedIcon: const _NavIcon(
                Icons.draw,
                Symbols.draw_rounded,
                selected: true,
              ),
              label: context.l10n.tabCreate,
            ),
            NavigationDestination(
              icon: const _NavIcon(
                Icons.photo_library_outlined,
                Symbols.photo_library_rounded,
              ),
              selectedIcon: const _NavIcon(
                Icons.photo_library,
                Symbols.photo_library_rounded,
                selected: true,
              ),
              label: context.l10n.gallery,
            ),
            const NavigationDestination(
              icon: _NavIcon(
                Icons.auto_awesome_outlined,
                Symbols.auto_awesome_rounded,
              ),
              selectedIcon: _NavIcon(
                Icons.auto_awesome,
                Symbols.auto_awesome_rounded,
                selected: true,
              ),
              label: 'AI',
            ),
            NavigationDestination(
              icon: const _NavIcon(
                Icons.lightbulb_outline,
                Symbols.lightbulb_rounded,
              ),
              selectedIcon: const _NavIcon(
                Icons.lightbulb,
                Symbols.lightbulb_rounded,
                selected: true,
              ),
              label: context.l10n.tabInspiration,
            ),
            NavigationDestination(
              icon: const CloudSyncTabIcon(
                child: _NavIcon(Icons.person_outline, Symbols.person_rounded),
              ),
              selectedIcon: const CloudSyncTabIcon(
                child: _NavIcon(
                  Icons.person,
                  Symbols.person_rounded,
                  selected: true,
                ),
              ),
              label: context.l10n.tabProfile,
            ),
          ]),
        ),
      ),
    );
  }
}

/// 底栏各格按下整格微缩、松手弹回:底栏是最常按的地方,按下去得有手感。
/// NavigationBar 把每格包在自己的布局里,包一层不影响它认格子、算选中。
List<Widget> _pressable(List<Widget> destinations) => [
  for (final d in destinations) PressScale(scale: .94, child: d),
];

/// 平板首页工作台:设置、结果画布、历史记录同时可见。生成设置继续复用手机端
/// 的完整组件,因此模型切换、模块排序、吸底生成按钮和持久化状态完全同源。
class _TabletWorkspace extends ConsumerStatefulWidget {
  const _TabletWorkspace();

  @override
  ConsumerState<_TabletWorkspace> createState() => _TabletWorkspaceState();
}

class _TabletWorkspaceState extends ConsumerState<_TabletWorkspace> {
  static const _prefsKey = 'tablet_settings_width';
  double? _settingsWidth;
  double _dragWidth = 0;

  @override
  void initState() {
    super.initState();
    _settingsWidth = double.tryParse(
      ref.read(prefsStoreProvider).get(_prefsKey) ?? '',
    );
  }

  void _saveWidth() {
    final width = _settingsWidth;
    if (width == null) return;
    ref
        .read(prefsStoreProvider)
        .write(key: _prefsKey, value: width.toStringAsFixed(1));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final defaultWidth = (constraints.maxWidth * .31)
            .clamp(340.0, 420.0)
            .toDouble();
        const minWidth = 300.0;
        final maxWidth = (constraints.maxWidth - 500)
            .clamp(minWidth, 560.0)
            .toDouble();
        final settingsWidth = (_settingsWidth ?? defaultWidth)
            .clamp(minWidth, maxWidth)
            .toDouble();
        return Row(
          children: [
            SizedBox(
              key: const ValueKey('tablet-settings-panel'),
              width: settingsWidth,
              child: ColoredBox(
                color: scheme.surface,
                child: const GeneratePage(),
              ),
            ),
            MouseRegion(
              cursor: SystemMouseCursors.resizeColumn,
              child: GestureDetector(
                key: const ValueKey('tablet-settings-resizer'),
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: (_) => _dragWidth = settingsWidth,
                onHorizontalDragUpdate: (details) {
                  _dragWidth = (_dragWidth + details.delta.dx)
                      .clamp(minWidth, maxWidth)
                      .toDouble();
                  setState(() => _settingsWidth = _dragWidth);
                },
                onHorizontalDragEnd: (_) => _saveWidth(),
                onHorizontalDragCancel: _saveWidth,
                child: SizedBox(
                  width: 12,
                  child: Center(
                    child: Container(
                      width: 3,
                      height: 42,
                      decoration: BoxDecoration(
                        color: scheme.outlineVariant,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const Expanded(child: GalleryPage(tabletMode: true)),
          ],
        );
      },
    );
  }
}

/// 只让露在屏幕上的那页跑动画(切页是直接跳,同一时刻只有一页露着)。
///
/// 页都保活,离屏页上的转圈、进度流光、骨架呼吸照样每帧 tick —— 停在别的 tab
/// 时引擎也一直在出帧。按 PageController 的实时页码判这一页露没露出来,露出来
/// 才开 TickerMode;只在开关翻转时 setState。
class _TabTickerMode extends StatefulWidget {
  const _TabTickerMode({
    required this.controller,
    required this.index,
    required this.current,
    required this.child,
  });

  final PageController controller;
  final int index;

  /// 底栏选中的那页。页码还量不出来(首帧布局完成前)时按它判。
  final int current;
  final Widget child;

  @override
  State<_TabTickerMode> createState() => _TabTickerModeState();
}

class _TabTickerModeState extends State<_TabTickerMode> {
  late bool _on = _visible();

  bool _visible() {
    final c = widget.controller;
    final page = c.hasClients && c.positions.length == 1 ? c.page : null;
    if (page == null) return widget.index == widget.current;
    return (page - widget.index).abs() < 1;
  }

  void _sync() {
    final on = _visible();
    if (on != _on) setState(() => _on = on);
  }

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_sync);
  }

  @override
  void didUpdateWidget(_TabTickerMode old) {
    super.didUpdateWidget(old);
    if (!identical(old.controller, widget.controller)) {
      old.controller.removeListener(_sync);
      widget.controller.addListener(_sync);
    }
    _on = _visible();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_sync);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      TickerMode(enabled: _on, child: widget.child);
}

/// 底栏图标。浮卡样式用 Material Symbols 圆角图标:未选中描线、选中填充。
class _NavIcon extends StatelessWidget {
  const _NavIcon(this.standard, this.symbol, {this.selected = false});

  final IconData standard;
  final IconData symbol;
  final bool selected;

  @override
  Widget build(BuildContext context) => context.skin.float
      ? Icon(symbol, fill: selected ? 1 : 0, weight: 500)
      : Icon(standard);
}

/// 浮卡样式下底栏顶边的细边;其余主题原样返回。
class _NavDock extends StatelessWidget {
  const _NavDock({required this.plain, required this.child});

  final bool plain;
  final Widget child;

  @override
  Widget build(BuildContext context) => plain ? child : Docked(child: child);
}
