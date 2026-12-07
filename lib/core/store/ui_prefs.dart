import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_stores.dart';
import '../../features/gallery/gallery_date_filter.dart';

/// 零散界面偏好的统一出处:那些「选了一次就该一直是那样」、但又不值得各开一份
/// 存储的小状态(页签、时间范围、排序、筛选)。
///
/// 为什么合成一份而不是各存各的:它们的共同点是**每一项都只有一两个字节**,
/// 各开一个 key 就是六次读盘、六个 Notifier、六处同样的样板;凑一起之后加一项
/// 只要动这个类。真正成体系的设置(生成/编辑器/存图/存储)仍各自独立,别往这儿塞。
///
/// **同步取值**(见 [UiPrefsNotifier.build]):PrefsStore 的内存表在
/// `AppStores.open` 时就装满了,所以这里没有「首帧还没读出来」那一档 ——
/// 拿 AsyncNotifier 的 `.value` 在首读期取值会把「还没读出来」当成「没存过」,
/// 界面就会先闪一帧默认值,那是放大面板记忆坏掉的原因,别再来一次。
class UiPrefs {
  const UiPrefs({
    this.statsRange = 'week',
    this.toolsTab = 0,
    this.genSettingsTab = 'nai',
    this.completionByHeat = true,
    this.galleryDaysFilter = 0,
    this.galleryDateFilter,
    this.galleryBrowseAlbum = '',
    this.gallerySaveAlbum = '',
    this.galleryColumns = 3,
    this.galleryWallColumns = 0,
    this.inspirationColumns = const {},
    this.barImport = true,
    this.barLoop = true,
    this.barQueue = true,
    this.cardLibrary = true,
    this.cardFixedTags = true,
    this.cardUnderscore = true,
    this.cardAddSection = true,
    this.inspirationReplace = false,
    this.lastPages = const {},
    this.collapsedAlbumGroups = const {},
  });

  /// 统计页的时间范围(`today` / `week` / `month` / `year`)。**统计页与平台页
  /// 共用一个** —— 两页问的是同一件事:我习惯看多长时间(平台页没有 `year`,
  /// 按本月看)。
  final String statsRange;

  /// 工具页页签下标。
  final int toolsTab;

  /// 生成设置页的通道页签(`GenProvider` 的名字)。
  final String genSettingsTab;

  /// 补全面板排序:true=热度 / false=字母。
  final bool completionByHeat;

  /// 图库网格的时间筛选(0=全部 / 1=今天 / 7=近 7 天 / 30=近 30 天)。
  final int galleryDaysFilter;
  final GalleryDateFilter? galleryDateFilter;
  GalleryDateFilter get dateFilter =>
      galleryDateFilter ?? GalleryDateFilter.legacy(galleryDaysFilter);

  /// 空字符串代表全部相册；浏览与新图保存位置分别记录。
  final String galleryBrowseAlbum;
  final String gallerySaveAlbum;

  /// 图库网格的列数(双指捏合调,2~5)。与分组维度共用一个值 ——
  /// 系统相册也只有一个缩放档,分开记两份只会让人捏完切个分组又变回去。
  final int galleryColumns;

  /// 横屏平板图库页整页瀑布流的列数(双指捏合调);0 = 没捏过,按页宽自动定。
  /// 和全部作品面板的 [galleryColumns] 分开记:一边是整页宽,一边是 640 宽的弹层,
  /// 同一个列数在两边的疏密差得太远。
  final int galleryWallColumns;

  /// 灵感页网格的列数(双指捏合调),**每个分类记各的**,键是 `TagCategory` 的
  /// name,法典是 `codex`;缺键 = 那一类没捏过,用页面的默认列数。
  ///
  /// 与图库只记一份相反:四类卡片形状不一样(角色竖、画风横、其余方),同一个
  /// 列数在各类下的疏密差得很远。各类的上下界跟卡片形状走,由灵感页夹。
  final Map<String, int> inspirationColumns;

  /// 创作页吸底栏「生成」左边那三颗按钮(导入图片 / 循环生成 / 加入队列)
  /// 各自显不显示。藏掉不用的,生成按钮就宽一些。
  ///
  /// 放这儿而不是生成设置:吸底栏是启动第一屏,得同步取值(见类注释),
  /// 不然藏掉的按钮会在启动时先闪出来一帧。
  final bool barImport;
  final bool barLoop;
  final bool barQueue;

  /// 提示词卡头那排圆按钮(灵感库 / 固定词库 / 下划线换空格 / 添加分区)各自
  /// 显不显示。卡头本来就挤,窄屏上标题和 token 读数会被压没,藏掉不用的就宽了。
  /// 「清空」随内容出现、收起箭头是卡片本身的开合,这两样不归这里管。
  final bool cardLibrary;
  final bool cardFixedTags;
  final bool cardUnderscore;
  final bool cardAddSection;

  /// 灵感页把条目写进主提示词时**先清空再加**(false = 追加在后面,原来的行为)。
  /// 清的范围同提示词卡头「清空」:主体正向 + 分区;负面照旧追加。
  final bool inspirationReplace;

  /// 分页面板上次停在哪一页:键是哪个面板(灵感页 / 灵感库面板 / 选角色),
  /// 值是那一页的键(分类 webId,法典是 `codex`)。
  final Map<String, String> lastPages;

  /// 相册首页处于折叠状态的分组 id(空串代表未分组段)。
  final Set<String> collapsedAlbumGroups;

  UiPrefs copyWith({
    String? statsRange,
    int? toolsTab,
    String? genSettingsTab,
    bool? completionByHeat,
    int? galleryDaysFilter,
    GalleryDateFilter? galleryDateFilter,
    String? galleryBrowseAlbum,
    String? gallerySaveAlbum,
    int? galleryColumns,
    int? galleryWallColumns,
    Map<String, int>? inspirationColumns,
    bool? barImport,
    bool? barLoop,
    bool? barQueue,
    bool? cardLibrary,
    bool? cardFixedTags,
    bool? cardUnderscore,
    bool? cardAddSection,
    bool? inspirationReplace,
    Map<String, String>? lastPages,
    Set<String>? collapsedAlbumGroups,
  }) => UiPrefs(
    statsRange: statsRange ?? this.statsRange,
    toolsTab: toolsTab ?? this.toolsTab,
    genSettingsTab: genSettingsTab ?? this.genSettingsTab,
    completionByHeat: completionByHeat ?? this.completionByHeat,
    galleryDaysFilter: galleryDaysFilter ?? this.galleryDaysFilter,
    galleryDateFilter:
        galleryDateFilter ??
        (galleryDaysFilter != null
            ? GalleryDateFilter.legacy(galleryDaysFilter)
            : this.galleryDateFilter),
    galleryBrowseAlbum: galleryBrowseAlbum ?? this.galleryBrowseAlbum,
    gallerySaveAlbum: gallerySaveAlbum ?? this.gallerySaveAlbum,
    galleryColumns: galleryColumns ?? this.galleryColumns,
    galleryWallColumns: galleryWallColumns ?? this.galleryWallColumns,
    inspirationColumns: inspirationColumns ?? this.inspirationColumns,
    barImport: barImport ?? this.barImport,
    barLoop: barLoop ?? this.barLoop,
    barQueue: barQueue ?? this.barQueue,
    cardLibrary: cardLibrary ?? this.cardLibrary,
    cardFixedTags: cardFixedTags ?? this.cardFixedTags,
    cardUnderscore: cardUnderscore ?? this.cardUnderscore,
    cardAddSection: cardAddSection ?? this.cardAddSection,
    inspirationReplace: inspirationReplace ?? this.inspirationReplace,
    lastPages: lastPages ?? this.lastPages,
    collapsedAlbumGroups: collapsedAlbumGroups ?? this.collapsedAlbumGroups,
  );

  Map<String, dynamic> toJson() => {
    'statsRange': statsRange,
    'toolsTab': toolsTab,
    'genSettingsTab': genSettingsTab,
    'completionByHeat': completionByHeat,
    'galleryDaysFilter': galleryDaysFilter,
    'galleryDateFilter': dateFilter.toJson(),
    'galleryBrowseAlbum': galleryBrowseAlbum,
    'gallerySaveAlbum': gallerySaveAlbum,
    'galleryColumns': galleryColumns,
    'galleryWallColumns': galleryWallColumns,
    'inspirationColumns': inspirationColumns,
    'barImport': barImport,
    'barLoop': barLoop,
    'barQueue': barQueue,
    'cardLibrary': cardLibrary,
    'cardFixedTags': cardFixedTags,
    'cardUnderscore': cardUnderscore,
    'cardAddSection': cardAddSection,
    'inspirationReplace': inspirationReplace,
    'lastPages': lastPages,
    'collapsedAlbumGroups': collapsedAlbumGroups.toList(),
  };

  /// 每一项各自兜底:某一项是垃圾值不该连累其余项(整份丢掉的话,用户会看到
  /// 「所有偏好一起被重置」,比单项回默认难查得多)。
  factory UiPrefs.fromJson(Map<String, dynamic> j) => UiPrefs(
    statsRange:
        const {'today', 'week', 'month', 'year'}.contains(j['statsRange'])
        ? j['statsRange'] as String
        : 'week',
    // `as num?` 会在存档里是字符串时**抛异常** —— 而 fromJson 整体被 try 包着,
    // 抛了就是「所有偏好一起被重置」,恰恰是上面那句注释要避免的。用 is 判型。
    toolsTab: j['toolsTab'] is num
        ? (j['toolsTab'] as num).toInt().clamp(0, 9)
        : 0,
    genSettingsTab: j['genSettingsTab'] is String
        ? j['genSettingsTab'] as String
        : 'nai',
    completionByHeat: j['completionByHeat'] is bool
        ? j['completionByHeat'] as bool
        : true,
    galleryDaysFilter: const {0, 1, 7, 30}.contains(j['galleryDaysFilter'])
        ? j['galleryDaysFilter'] as int
        : 0,
    // 指定日期 / 日期范围只在本次运行内有效,见 GalleryDateFilter.restored
    galleryDateFilter: GalleryDateFilter.fromJson(
      j['galleryDateFilter'],
      legacyDays: j['galleryDaysFilter'] is int
          ? j['galleryDaysFilter'] as int
          : 0,
    ).restored,
    galleryBrowseAlbum: j['galleryBrowseAlbum'] is String
        ? j['galleryBrowseAlbum'] as String
        : '',
    gallerySaveAlbum: j['gallerySaveAlbum'] is String
        ? j['gallerySaveAlbum'] as String
        : '',
    galleryColumns: j['galleryColumns'] is num
        ? (j['galleryColumns'] as num).toInt().clamp(
            kGalleryMinColumns,
            kGalleryMaxColumns,
          )
        : 3,
    // 0 / 负数 = 没捏过(自动);其余夹进上下界
    galleryWallColumns:
        j['galleryWallColumns'] is num && (j['galleryWallColumns'] as num) > 0
        ? (j['galleryWallColumns'] as num).toInt().clamp(
            kGalleryWallMinColumns,
            kGalleryWallMaxColumns,
          )
        : 0,
    // 逐键判型:某一类存坏了只丢那一类
    inspirationColumns: {
      if (j['inspirationColumns'] case final Map m)
        for (final e in m.entries)
          if (e.key is String && e.value is num)
            e.key as String: (e.value as num).toInt(),
    },
    barImport: j['barImport'] is bool ? j['barImport'] as bool : true,
    barLoop: j['barLoop'] is bool ? j['barLoop'] as bool : true,
    barQueue: j['barQueue'] is bool ? j['barQueue'] as bool : true,
    cardLibrary: j['cardLibrary'] is bool ? j['cardLibrary'] as bool : true,
    cardFixedTags: j['cardFixedTags'] is bool
        ? j['cardFixedTags'] as bool
        : true,
    cardUnderscore: j['cardUnderscore'] is bool
        ? j['cardUnderscore'] as bool
        : true,
    cardAddSection: j['cardAddSection'] is bool
        ? j['cardAddSection'] as bool
        : true,
    inspirationReplace: j['inspirationReplace'] == true,
    lastPages: {
      if (j['lastPages'] case final Map m)
        for (final e in m.entries)
          if (e.key is String && e.value is String)
            e.key as String: e.value as String,
    },
    collapsedAlbumGroups: {
      if (j['collapsedAlbumGroups'] case final List l)
        for (final v in l)
          if (v is String) v,
    },
  );
}

/// 图库网格的列数上下界。1 列在 82% 高的弹层里没意义,6 列名字全是省略号。
const kGalleryMinColumns = 2;
const kGalleryMaxColumns = 5;

/// 横屏平板图库页瀑布流的列数上下界(整页宽,比弹层能多放几列)。
const kGalleryWallMinColumns = 2;
const kGalleryWallMaxColumns = 8;

const _key = 'ui_prefs';

final uiPrefsProvider = NotifierProvider<UiPrefsNotifier, UiPrefs>(
  UiPrefsNotifier.new,
);

class UiPrefsNotifier extends Notifier<UiPrefs> {
  @override
  UiPrefs build() {
    try {
      final raw = ref.read(prefsStoreProvider).get(_key);
      if (raw == null || raw.isEmpty) return const UiPrefs();
      return UiPrefs.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return const UiPrefs(); // 损坏 / 无 AppStores(测试)按默认
    }
  }

  /// 改一项并落盘。这些都是**点一下变一次**的离散选择(页签、档位、排序),
  /// 不是滑杆,所以每次都写没有性能问题。
  void patch(UiPrefs Function(UiPrefs) change) {
    final next = change(state);
    state = next;
    try {
      ref
          .read(prefsStoreProvider)
          .write(key: _key, value: jsonEncode(next.toJson()));
    } catch (_) {} // 写失败只影响下次恢复
  }

  /// 记下分页面板 [panel] 停在了哪一页。
  void setLastPage(String panel, String page) {
    if (state.lastPages[panel] == page) return;
    patch((p) => p.copyWith(lastPages: {...p.lastPages, panel: page}));
  }
}
