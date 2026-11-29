import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 底部 tab 索引常量(跨页跳转统一引用,别再写裸数字)。
const kTabCreate = 0;
const kTabGallery = 1;
const kTabAssistant = 2;
const kTabInspiration = 3;
const kTabProfile = 4;

/// 当前底部 tab 索引。
/// 独立成 Provider,好让「生成完成跳图库」「缺 token 跳我的」等跨页切换。
final shellIndexProvider = NotifierProvider<ShellIndexNotifier, int>(
  ShellIndexNotifier.new,
);

/// 当前是否启用横屏平板工作台。生成控制器据此决定是否还需要自动跳图库:
/// 平板首页已经常驻画布,再跳走反而会把左侧设置从眼前撤掉。
final tabletWorkspaceProvider = NotifierProvider<TabletWorkspaceNotifier, bool>(
  TabletWorkspaceNotifier.new,
);

/// 有没有一次「带着要看的东西跳图库」还没被接走。横屏平板的图库页默认是整页
/// 瀑布流,看到它就切到大图并接走(见 TabletGalleryTab);手机 / 竖屏没有瀑布流
/// 那一层,跳过去本来就是大图,没人接也无妨 —— 离开图库时一并作废。
///
/// 用「待接走」而不是计数:图库页可能是被这一跳**第一次建出来**的,那时还没有
/// 监听者,只有读得到的状态才不会漏。
final galleryRevealProvider = NotifierProvider<GalleryRevealNotifier, bool>(
  GalleryRevealNotifier.new,
);

class ShellIndexNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void select(int i) {
    if (i != kTabGallery) ref.read(galleryRevealProvider.notifier).consume();
    state = i;
  }

  /// 跳到图库并直接看大图。调用前把要看的那张选好(或打开重绘面板、
  /// 把要跟随的任务入池)—— 这里只负责「别停在瀑布流」和切 tab。
  void revealGallery() {
    ref.read(galleryRevealProvider.notifier).request();
    state = kTabGallery;
  }
}

class GalleryRevealNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void request() => state = true;

  void consume() {
    if (state) state = false;
  }
}

class TabletWorkspaceNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool value) {
    if (state != value) state = value;
  }
}
