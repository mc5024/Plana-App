import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/store/atomic_file.dart';
import '../migrate/web_backup.dart' show decodeDataUrl;
import 'tag_models.dart';

/// 页签顺序 / 隐藏里法典的键(其余是各分类的 webId)。
const kCodexTabKey = 'codex';

/// 能删的内置类别(删了只是不出页签、条目一并清掉;同名新建即恢复)。
const kRemovableBuiltins = {'scene', 'other'};

/// 恢复时把云端预览(哈希)换成条目里存的预览串:本机路径(沿用 [localPaths] 里的同一张,
/// 或下载落盘),取不到时返回补全了后端地址的网址。
typedef PreviewResolver =
    Future<String> Function(
      String sha,
      String entryId,
      int index,
      List<String> localPaths,
    );

/// 灵感页本地库状态:全部条目 + 每分类标签池 + 每分类最近使用 + 自定义类别
/// 与页签的排列。标签池/最近使用对齐 web 的 `tag_pool:<id>` / `usage_order:<id>`
/// (存 50 显 8)。
class TagLibraryState {
  const TagLibraryState({
    this.entries = const [],
    this.pools = const {},
    this.usage = const {},
    this.customDefs = const [],
    this.order = const [],
    this.hidden = const {},
    this.labels = const {},
  });

  final List<TagEntry> entries;
  final Map<TagCategory, List<String>> pools;
  final Map<TagCategory, List<String>> usage;

  /// 自定义类别,按创建先后。
  final List<TagCategoryDef> customDefs;

  /// 页签顺序(webId / [kCodexTabKey]);没列到的按默认顺序排在后面。
  final List<String> order;

  /// 删掉的内置类别(只认 [kRemovableBuiltins] 里的)。
  final Set<String> hidden;

  /// 内置类别(含法典)改过的名字:webId / [kCodexTabKey] → 新名字。
  final Map<String, String> labels;

  bool isRemoved(String key) =>
      kRemovableBuiltins.contains(key) && hidden.contains(key);

  /// 全部页签,含藏起来的:角色 / 画风 / 场景 → 法典 → 自定义 → 其他 的默认顺序,
  /// 再按 [order] 重排。
  List<String> get tabKeys {
    final all = [
      for (final d in kTagCategoryDefs)
        if (d.webId != 'other') d.webId,
      kCodexTabKey,
      for (final d in customDefs) d.webId,
      'other',
    ];
    return [
      for (final k in order)
        if (all.contains(k)) k,
      for (final k in all)
        if (!order.contains(k)) k,
    ];
  }

  /// 顶栏上要显示的页签(删掉的内置类别不出)。
  List<String> get visibleTabKeys => [
    for (final k in tabKeys)
      if (!isRemoved(k)) k,
  ];

  List<TagEntry> of(TagCategory c) => [
    for (final e in entries)
      if (e.category == c) e,
  ];

  List<String> poolOf(TagCategory c) => pools[c] ?? const [];

  /// 筛选行可用标签 = 标签池 ∪ 条目在用标签(对齐 web CompactPanel 并集)。
  /// 池里的按池的顺序,只挂在条目上、不在池里的按字母序排在后面。
  List<String> knownTags(TagCategory c) {
    final pool = <String>{...poolOf(c)};
    final extra = <String>{};
    for (final e in entries) {
      if (e.category != c) continue;
      for (final t in e.tags) {
        if (!pool.contains(t)) extra.add(t);
      }
    }
    return [...pool, ...(extra.toList()..sort())];
  }

  TagLibraryState copyWith({
    List<TagEntry>? entries,
    Map<TagCategory, List<String>>? pools,
    Map<TagCategory, List<String>>? usage,
    List<TagCategoryDef>? customDefs,
    List<String>? order,
    Set<String>? hidden,
    Map<String, String>? labels,
  }) => TagLibraryState(
    entries: entries ?? this.entries,
    pools: pools ?? this.pools,
    usage: usage ?? this.usage,
    customDefs: customDefs ?? this.customDefs,
    order: order ?? this.order,
    hidden: hidden ?? this.hidden,
    labels: labels ?? this.labels,
  );

  /// 云备份 / 落盘里的 `custom` 块(条目另算)。
  Map<String, dynamic> layoutJson() => {
    'defs': [
      for (final d in customDefs) d.toJson(),
      // 内置类别的改名也放这儿(id 是内置的 webId),后端原样存
      for (final e in labels.entries) {'id': e.key, 'label': e.value},
    ],
    'order': order,
    'hidden': hidden.toList(),
  };
}

final tagLibraryProvider = AsyncNotifierProvider<TagLibrary, TagLibraryState>(
  TagLibrary.new,
);

/// 本地库:单文件 `<support>/tag_library.json`(条目轻量纯文本,整文件
/// 读写;损坏时回空库)。所有变更先改状态再尽力落盘。
class TagLibrary extends AsyncNotifier<TagLibraryState> {
  late File _file;

  @override
  Future<TagLibraryState> build() async {
    final sup = await getApplicationSupportDirectory();
    _file = File('${sup.path}/tag_library.json');
    try {
      if (await _file.exists()) {
        final j = jsonDecode(await _file.readAsString());
        if (j is Map<String, dynamic>) {
          final s = _decode(j);
          syncCustomTagCategories(s.customDefs, labels: s.labels);
          unawaited(
            Future<void>.delayed(
              const Duration(seconds: 10),
              _sweepOrphanPreviews,
            ),
          );
          return s;
        }
      }
    } catch (_) {
      // 损坏 → 空库(条目无二进制本体,无从重建)。坏文件留一份,别让下一次
      // 保存把它覆盖掉
      try {
        await _file.copy(
          '${_file.path}.bad-${DateTime.now().millisecondsSinceEpoch}',
        );
      } catch (_) {}
    }
    return const TagLibraryState();
  }

  static List<String> _strs(Object? v) => [
    if (v is List)
      for (final x in v)
        if (x is String) x,
  ];

  /// 内置类别(含法典)的改名:defs 里 id 不是 `c_` 开头的那些。
  static Map<String, String> _labelsOf(Object? v) => {
    if (v is List)
      for (final x in v)
        if (x is Map &&
            x['id'] is String &&
            x['label'] is String &&
            (x['id'] == kCodexTabKey ||
                kTagCategoryDefs.any((d) => d.webId == x['id'])))
          x['id'] as String: x['label'] as String,
  };

  static List<TagCategoryDef> _defs(Object? v) => [
    if (v is List)
      for (final x in v)
        if (TagCategoryDef.fromJson(x) case final TagCategoryDef d) d,
  ];

  static TagLibraryState _decode(Map<String, dynamic> j) {
    final entries = <TagEntry>[];
    if (j['entries'] is List) {
      for (final e in j['entries'] as List) {
        if (e is Map<String, dynamic>) {
          if (TagEntry.fromJson(e) case final TagEntry t) entries.add(t);
        }
      }
    }
    Map<TagCategory, List<String>> byCat(Object? m) => {
      if (m is Map)
        for (final en in m.entries)
          if (tagCategoryByWebId(en.key.toString()) case final TagCategory c)
            c: [
              for (final t in (en.value is List ? en.value as List : const []))
                if (t is String) t,
            ],
    };
    final layout = j['categories'] is Map ? j['categories'] as Map : const {};
    return TagLibraryState(
      entries: entries,
      pools: byCat(j['pools']),
      usage: byCat(j['usage']),
      customDefs: _defs(layout['defs']),
      order: _strs(layout['order']),
      hidden: _strs(layout['hidden']).toSet(),
      labels: _labelsOf(layout['defs']),
    );
  }

  TagLibraryState get _s => state.value ?? const TagLibraryState();

  Future<void> _set(TagLibraryState next) {
    syncCustomTagCategories(next.customDefs, labels: next.labels);
    state = AsyncData(next);
    _pending = next;
    return _writing = _writing.then((_) => _flush());
  }

  // 落盘排队:一次写一份;排队期间又改了几次的,只写最新那份
  Future<void> _writing = Future.value();
  TagLibraryState? _pending;

  Future<void> _flush() async {
    final next = _pending;
    if (next == null) return;
    _pending = null;
    try {
      await writeStringAtomic(
        _file,
        jsonEncode({
          'version': 1,
          'entries': [for (final e in next.entries) e.toJson()],
          'pools': {
            for (final en in next.pools.entries)
              tagCategoryDef(en.key).webId: en.value,
          },
          'usage': {
            for (final en in next.usage.entries)
              tagCategoryDef(en.key).webId: en.value,
          },
          'categories': next.layoutJson(),
        }),
      );
    } catch (_) {}
  }

  static String newId(TagCategory c) {
    final ts = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    final r = Random().nextInt(36 * 36 * 36).toRadixString(36).padLeft(3, '0');
    return '${tagCategoryDef(c).webId}_${ts}_$r';
  }

  /// 新增或按 id 覆盖(新建/编辑共用,对齐 web saveCustomTag 的 upsert);
  /// 被替换掉的本机预览文件顺带清理。
  Future<void> upsert(TagEntry e) async {
    final list = [..._s.entries];
    final i = list.indexWhere((x) => x.id == e.id);
    if (i >= 0) {
      unawaited(_gcPreviewFiles(list[i].previews, keep: e.previews));
      list[i] = e;
    } else {
      list.add(e);
    }
    await _set(_s.copyWith(entries: list));
  }

  Future<void> remove(String id) async {
    for (final e in _s.entries) {
      if (e.id == id) unawaited(_gcPreviewFiles(e.previews));
    }
    await _set(
      _s.copyWith(
        entries: [
          for (final e in _s.entries)
            if (e.id != id) e,
        ],
      ),
    );
  }

  /// 编辑器把内存里的预览字节落成文件,返回路径(存进 entry.previews)。
  static Future<String> savePreviewBytes(
    String entryId,
    int index,
    List<int> bytes,
  ) async {
    final sup = await getApplicationSupportDirectory();
    final dir = Directory('${sup.path}/tag_previews');
    await dir.create(recursive: true);
    final safe = entryId.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final f = File(
      '${dir.path}/${safe}_${index}_${DateTime.now().millisecondsSinceEpoch}.jpg',
    );
    await writeBytesAtomic(f, bytes);
    return f.path;
  }

  /// 清空本机预览图(存储管理用):删文件的同时把路径从条目上摘掉 ——
  /// 只删文件会留下一堆指向不存在文件的 previews,卡片永远显示占位块。
  /// 收藏公共条目带来的远端 URL(http 开头)不动,那不是本机产物。
  Future<void> clearLocalPreviews() async {
    final next = <TagEntry>[];
    final doomed = <String>[];
    for (final e in _s.entries) {
      final remote = [
        for (final p in e.previews)
          if (p.startsWith('http')) p,
      ];
      if (remote.length == e.previews.length) {
        next.add(e);
        continue;
      }
      doomed.addAll(e.previews);
      next.add(e.copyWith(previews: remote));
    }
    if (doomed.isEmpty) return;
    await _set(_s.copyWith(entries: next));
    await _gcPreviewFiles(doomed);
  }

  Future<void> _gcPreviewFiles(
    List<String> old, {
    List<String> keep = const [],
  }) async {
    final doomed = [
      for (final p in old)
        if (!p.startsWith('http') && !keep.contains(p)) p,
    ];
    if (doomed.isNotEmpty) await _deleteFilesInIsolate(doomed);
  }

  /// 没有条目引用、放了一天以上的预览文件(恢复到一半被杀的残留)删掉。
  /// 一天内的不动:编辑器里刚生成、条目还没保存的也在这个目录。
  Future<void> _sweepOrphanPreviews() async {
    if (!ref.mounted) return;
    try {
      final sup = await getApplicationSupportDirectory();
      final dir = Directory('${sup.path}/tag_previews');
      if (!await dir.exists()) return;
      final used = localPreviewFiles();
      final cutoff = DateTime.now().subtract(const Duration(days: 1));
      final doomed = <String>[];
      await for (final ent in dir.list()) {
        if (ent is! File || used.contains(ent.path)) continue;
        if ((await ent.stat()).modified.isBefore(cutoff)) doomed.add(ent.path);
      }
      if (doomed.isNotEmpty) await _deleteFilesInIsolate(doomed);
    } catch (_) {}
  }

  /// 分类内唯一名:重名依次试「x (副本)」「x (副本 2)」…(对齐 web fork)。
  String uniqueName(TagCategory c, String base) {
    final names = {
      for (final e in _s.entries)
        if (e.category == c) e.name,
    };
    if (!names.contains(base)) return base;
    for (var n = 1; ; n++) {
      final candidate = n == 1 ? '$base (副本)' : '$base (副本 $n)';
      if (!names.contains(candidate)) return candidate;
    }
  }

  /// 公共条目是否已收藏(同分类下 publicId 或同名任一命中)。
  bool isCollected(TagCategory c, {String? publicId, required String name}) {
    for (final e in _s.entries) {
      if (e.category != c) continue;
      if (publicId != null && e.publicId == publicId) return true;
      if (e.name == name) return true;
    }
    return false;
  }

  static int _idSeq = 0;

  static String _favId() {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final seq = (_idSeq++).toRadixString(36);
    final r = Random().nextInt(36 * 36 * 36).toRadixString(36).padLeft(3, '0');
    return 'fav_${ts}_${seq}_$r';
  }

  static int _findLocalIndex(List<TagEntry> list, TagEntry item) {
    final byId = list.indexWhere((e) => e.id == item.id);
    if (byId >= 0) return byId;
    if (item.publicId != null) {
      final byPub = list.indexWhere(
        (e) => e.category == item.category && e.publicId == item.publicId,
      );
      if (byPub >= 0) return byPub;
    }
    return list.indexWhere(
      (e) => e.category == item.category && e.name == item.name,
    );
  }

  /// 收藏公共条目为本地副本;重复收藏返回 false。
  /// 老数据(同名但没记 publicId)顺手补上归属信息——「按机会迁移」,
  /// 对齐 web,否则去重与「收藏副本只读」判定会漏。
  Future<bool> collect(TagEntry publicEntry) async {
    for (final e in _s.entries) {
      if (e.category != publicEntry.category) continue;
      final hit =
          (publicEntry.publicId != null &&
              e.publicId == publicEntry.publicId) ||
          e.name == publicEntry.name;
      if (!hit) continue;
      if (e.publicId == null && publicEntry.publicId != null) {
        await upsert(
          e.copyWith(
            publicId: publicEntry.publicId,
            origin: TagOrigin.favorited,
          ),
        );
      }
      return false;
    }
    await upsert(
      TagEntry(
        id: _favId(),
        category: publicEntry.category,
        name: publicEntry.name,
        positive: publicEntry.positive,
        negative: publicEntry.negative,
        aliases: publicEntry.aliases,
        models: publicEntry.models,
        recipe: publicEntry.recipe,
        origin: TagOrigin.favorited,
        publicId: publicEntry.publicId,
        previews: publicEntry.previews,
        createdAt: DateTime.now().millisecondsSinceEpoch,
        createdBy: publicEntry.createdBy,
      ),
    );
    return true;
  }

  /// 批量收藏公共条目(或已存在的本地条目)并加入指定标签,一次落盘。
  /// 已在本地的条目保留原数据并补上 [tag];未在本地的先收为副本再带上 [tag]。
  /// 标签同步写入该分类标签池。返回 (新增到本地数, 本次新打上该标签数)。
  Future<({int collected, int tagged})> collectWithTag(
    TagCategory cat,
    Iterable<TagEntry> entries,
    String tag, {
    String? myUserId,
  }) async {
    final t = tag.trim();
    if (t.isEmpty) return (collected: 0, tagged: 0);

    final list = [..._s.entries];
    final nextPools = _s.knownTags(cat).contains(t)
        ? _s.pools
        : {
            ..._s.pools,
            cat: [..._s.poolOf(cat), t],
          };

    var collected = 0;
    var tagged = 0;
    var dirty = !identical(nextPools, _s.pools);

    for (final item in entries) {
      if (item.category != cat) continue;
      final isMine =
          myUserId != null &&
          myUserId.isNotEmpty &&
          item.createdBy == myUserId;
      final idx = _findLocalIndex(list, item);
      if (idx >= 0) {
        var existing = list[idx];
        var changed = false;
        if (existing.publicId == null && item.publicId != null) {
          existing = existing.copyWith(
            publicId: item.publicId,
            origin: isMine ? TagOrigin.created : TagOrigin.favorited,
          );
          changed = true;
        }
        if (!existing.tags.contains(t)) {
          existing = existing.copyWith(tags: [...existing.tags, t]..sort());
          changed = true;
          tagged++;
        }
        if (changed) {
          list[idx] = existing;
          dirty = true;
        }
      } else {
        final now = DateTime.now().millisecondsSinceEpoch;
        list.add(
          TagEntry(
            id: isMine ? newId(cat) : _favId(),
            category: item.category,
            name: item.name,
            positive: item.positive,
            negative: item.negative,
            aliases: item.aliases,
            tags: [t],
            models: item.models,
            recipe: item.recipe,
            origin: isMine ? TagOrigin.created : TagOrigin.favorited,
            publicId: item.publicId,
            previews: item.previews,
            createdAt: isMine && item.createdAt > 0 ? item.createdAt : now,
            createdBy: item.createdBy,
          ),
        );
        collected++;
        tagged++;
        dirty = true;
      }
    }

    if (dirty) {
      await _set(_s.copyWith(entries: list, pools: nextPools));
    }
    return (collected: collected, tagged: tagged);
  }

  // ---- 自定义类别 / 页签排列 ----

  /// 新建类别,返回它。
  Future<TagCategoryDef> addCategory({
    required String label,
    required String iconName,
    required TagCardLayout layout,
  }) async {
    final ts = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    final r = Random().nextInt(36 * 36 * 36).toRadixString(36).padLeft(3, '0');
    final def = TagCategoryDef.custom(
      id: '${TagCategory.customPrefix}${ts}_$r',
      label: label,
      iconName: iconName,
      layout: layout,
    );
    await _set(_s.copyWith(customDefs: [..._s.customDefs, def]));
    return def;
  }

  Future<void> updateCategory(TagCategoryDef def) async {
    await _set(
      _s.copyWith(
        customDefs: [
          for (final d in _s.customDefs) d.webId == def.webId ? def : d,
        ],
      ),
    );
  }

  /// 删类别,连同它的条目、标签池与最近使用。
  Future<void> removeCategory(TagCategory c) async {
    for (final e in _s.entries) {
      if (e.category == c) unawaited(_gcPreviewFiles(e.previews));
    }
    await _set(
      _s.copyWith(
        customDefs: [
          for (final d in _s.customDefs)
            if (d.key != c) d,
        ],
        entries: [
          for (final e in _s.entries)
            if (e.category != c) e,
        ],
        pools: {..._s.pools}..remove(c),
        usage: {..._s.usage}..remove(c),
        order: [
          for (final k in _s.order)
            if (k != c.name) k,
        ],
        hidden: {..._s.hidden}..remove(c.name),
      ),
    );
  }

  /// 内置类别(含法典)改名;[label] 为空或等于原名 = 改回原名。
  Future<void> renameBuiltin(String key, String label) async {
    final orig = key == kCodexTabKey
        ? '法典'
        : kTagCategoryDefs.firstWhere((d) => d.webId == key).label;
    final next = {..._s.labels};
    if (label.trim().isEmpty ||
        label.trim() == orig ||
        label.trim() == builtinCategoryLabel(key)) {
      next.remove(key);
    } else {
      next[key] = label.trim();
    }
    await _set(_s.copyWith(labels: next));
  }

  /// 删掉场景 / 其他:不出页签,条目、标签池、最近使用与改名一并清掉。
  Future<void> removeBuiltin(TagCategory c) async {
    final key = tagCategoryDef(c).webId;
    if (!kRemovableBuiltins.contains(key)) return;
    for (final e in _s.entries) {
      if (e.category == c) unawaited(_gcPreviewFiles(e.previews));
    }
    await _set(
      _s.copyWith(
        entries: [
          for (final e in _s.entries)
            if (e.category != c) e,
        ],
        pools: {..._s.pools}..remove(c),
        usage: {..._s.usage}..remove(c),
        hidden: {..._s.hidden, key},
        labels: {..._s.labels}..remove(key),
      ),
    );
  }

  /// 把删掉的场景 / 其他加回来(空的)。
  Future<void> restoreBuiltin(String key) async {
    await _set(_s.copyWith(hidden: {..._s.hidden}..remove(key)));
  }

  /// 调整页签顺序([from] / [to] 是 [TagLibraryState.visibleTabKeys] 里的下标,
  /// [to] 已按移走 [from] 后的列表算)。
  Future<void> moveTab(int from, int to) async {
    final list = _s.visibleTabKeys;
    list.insert(to, list.removeAt(from));
    await _set(
      _s.copyWith(
        order: [
          ...list,
          for (final k in _s.tabKeys)
            if (_s.isRemoved(k)) k,
        ],
      ),
    );
  }

  // ---- 标签池 ----

  Future<bool> addPoolTag(TagCategory c, String tag) async {
    final t = tag.trim();
    if (t.isEmpty || _s.knownTags(c).contains(t)) return false;
    await _set(
      _s.copyWith(
        pools: {
          ..._s.pools,
          c: [..._s.poolOf(c), t],
        },
      ),
    );
    return true;
  }

  /// 调整标签顺序([from] / [to] 是 [TagLibraryState.knownTags] 里的下标,
  /// [to] 已按移走 [from] 后的列表算)。不在池里的标签一并按新顺序写进池。
  Future<void> movePoolTag(TagCategory c, int from, int to) async {
    final list = _s.knownTags(c);
    list.insert(to, list.removeAt(from));
    await _set(_s.copyWith(pools: {..._s.pools, c: list}));
  }

  /// 删池中标签,并从该分类所有条目上剥离(对齐 web handleSavePool)。
  Future<void> removePoolTag(TagCategory c, String tag) async {
    await _set(
      _s.copyWith(
        pools: {
          ..._s.pools,
          c: [
            for (final t in _s.poolOf(c))
              if (t != tag) t,
          ],
        },
        entries: [
          for (final e in _s.entries)
            e.category == c && e.tags.contains(tag)
                ? e.copyWith(
                    tags: [
                      for (final t in e.tags)
                        if (t != tag) t,
                    ],
                  )
                : e,
        ],
      ),
    );
  }

  int poolTagUsage(TagCategory c, String tag) {
    var n = 0;
    for (final e in _s.entries) {
      if (e.category == c && e.tags.contains(tag)) n++;
    }
    return n;
  }

  // ---- 最近使用(确认插入时记,前插去重截 50,对齐 web) ----

  Future<void> markUsed(TagCategory c, List<String> ids) async {
    final old = _s.usage[c] ?? const <String>[];
    final next = [
      ...ids,
      for (final id in old)
        if (!ids.contains(id)) id,
    ];
    await _set(_s.copyWith(usage: {..._s.usage, c: next.take(50).toList()}));
  }

  // ---- 云备份 ----

  /// 打包四类条目(web /api/user-tag-backup 的 categories 形状)。[refs] 见 [portablePreviews]。
  static Map<String, List<Map<String, dynamic>>> encodeBackupState(
    TagLibraryState s, {
    Map<String, String> refs = const {},
  }) => {
    for (final d in kTagCategoryDefs)
      d.webId: encodeCategoryState(s, d.key, refs: refs),
  };

  /// 自定义类别那一块(云备份的 `custom`):定义、页签排列 + 各类条目。
  static Map<String, dynamic> encodeCustomState(
    TagLibraryState s, {
    Map<String, String> refs = const {},
  }) => {
    ...s.layoutJson(),
    'items': {
      for (final d in s.customDefs)
        d.webId: encodeCategoryState(s, d.key, refs: refs),
    },
  };

  /// 单分类条目打包。
  static List<Map<String, dynamic>> encodeCategoryState(
    TagLibraryState s,
    TagCategory c, {
    Map<String, String> refs = const {},
  }) => [
    for (final e in s.entries)
      if (e.category == c) encodeBackupEntry(e, refs: refs),
  ];

  /// 各分类的标签池(云备份的 `pools`:webId → 标签)。
  static Map<String, List<String>> encodePoolsState(TagLibraryState s) => {
    for (final en in s.pools.entries) tagCategoryDef(en.key).webId: en.value,
  };

  /// 指定快照中用到的本机预览文件。
  static Set<String> localPreviewFilesOf(TagLibraryState s) => {
    for (final e in s.entries)
      for (final p in e.previews)
        if (!p.startsWith('http') && previewRefSha(p) == null) p,
  };

  /// 打包四类条目(web /api/user-tag-backup 的 categories 形状)。[refs] 见 [portablePreviews]。
  Map<String, List<Map<String, dynamic>>> encodeBackup({
    Map<String, String> refs = const {},
  }) => encodeBackupState(_s, refs: refs);

  /// 自定义类别那一块(云备份的 `custom`):定义、页签排列 + 各类条目。
  Map<String, dynamic> encodeCustom({Map<String, String> refs = const {}}) =>
      encodeCustomState(_s, refs: refs);

  /// 单分类条目打包(本地 JSON 导出用)。
  List<Map<String, dynamic>> encodeCategory(
    TagCategory c, {
    Map<String, String> refs = const {},
  }) => encodeCategoryState(_s, c, refs: refs);

  /// 各分类的标签池(云备份的 `pools`:webId → 标签)。
  Map<String, List<String>> encodePools() => encodePoolsState(_s);

  /// 用到的本机预览文件(备份前要上传的那些)。
  Set<String> localPreviewFiles() => localPreviewFilesOf(_s);

  /// 四类 + 自定义类别的条目摊成一张 webId → 原始条目表。[categories] 里也可以
  /// 直接放自定义类别的键(单类 JSON 导入)。
  static Map<String, dynamic> _flat(
    Map<String, dynamic> categories,
    Map<String, dynamic>? custom,
  ) => {
    for (final d in kTagCategoryDefs)
      if (categories[d.webId] case final List l) d.webId: l,
    for (final e in categories.entries)
      if (e.key.startsWith(TagCategory.customPrefix) && e.value is List)
        e.key: e.value,
    if (custom?['items'] case final Map items)
      for (final e in items.entries)
        if (e.key is String &&
            (e.key as String).startsWith(TagCategory.customPrefix) &&
            e.value is List)
          e.key as String: e.value,
  };

  /// 备份里的云端预览引用张数(恢复进度的分母)。
  static int previewRefCount(
    Map<String, dynamic> categories, {
    Map<String, dynamic>? custom,
  }) {
    var n = 0;
    for (final raw in _flat(categories, custom).values) {
      for (final item in raw as List) {
        if (item is! Map) continue;
        n += {
          for (final p in [
            item['preview'],
            if (item['previews'] case final List l) ...l,
          ])
            if (p is String) ?previewRefSha(p),
        }.length;
      }
    }
    return n;
  }

  /// 恢复前预检:按 id 数出「覆盖 / 新增」(与 web 的冲突提示一致)。
  ({int overwrite, int add}) previewMerge(
    Map<String, dynamic> categories, {
    Map<String, dynamic>? custom,
  }) {
    final localIds = {for (final e in _s.entries) e.id};
    var overwrite = 0, add = 0;
    for (final raw in _flat(categories, custom).values) {
      for (final item in raw as List) {
        if (item is! Map || item['id'] is! String) continue;
        localIds.contains(item['id']) ? overwrite++ : add++;
      }
    }
    return (overwrite: overwrite, add: add);
  }

  /// 恢复:按 id 合并(同 id 覆盖、新 id 追加,本地独有保留)。自定义类别的
  /// 定义同 id 以云端为准、本地独有的保留;页签排列用云端的;标签池本地在前、
  /// 云端多出的接在后面。预览见 [_restorePreviews]。
  /// 返回每类的 (新增, 覆盖) 明细,供结果文案与日志使用。
  Future<Map<TagCategory, ({int added, int updated})>> mergeBackup(
    Map<String, dynamic> categories, {
    Map<String, dynamic>? custom,
    Map<String, dynamic>? pools,
    PreviewResolver? resolvePreview,
    void Function()? beforeCommit,
  }) async {
    await future;
    final incoming = <String, ({TagCategory cat, TagEntry entry})>{};
    final created = <String>[];
    try {
      for (final en in _flat(categories, custom).entries) {
        final cat = tagCategoryByWebId(en.key);
        if (cat == null) continue;
        for (final item in en.value as List) {
          if (item is! Map<String, dynamic>) continue;
          final e = decodeBackupEntry(cat, item);
          if (e == null) continue;
          TagEntry? local = incoming[e.id]?.entry;
          if (local == null) {
            for (final cur in _s.entries) {
              if (cur.id == e.id) {
                local = cur;
                break;
              }
            }
          }
          final previews = await _restorePreviews(
            item,
            e.id,
            local,
            created,
            resolvePreview,
          );
          incoming[e.id] = (cat: cat, entry: e.copyWith(previews: previews));
        }
      }
      if (!ref.mounted) return const {};
      beforeCommit?.call();
    } catch (_) {
      unawaited(
        _gcPreviewFiles(
          created,
          keep: [for (final e in _s.entries) ...e.previews],
        ),
      );
      rethrow;
    }

    // 基于当前最新状态在单一同步临界区内合并。
    final cur = _s;
    final byId = {for (final e in cur.entries) e.id: e};
    final localIds = {...byId.keys};
    final replaced = <String>[...created];
    final stat = <TagCategory, ({int added, int updated})>{};
    for (final rec in incoming.values) {
      final e = rec.entry;
      final prevStat = stat[rec.cat] ?? (added: 0, updated: 0);
      stat[rec.cat] = localIds.contains(e.id)
          ? (added: prevStat.added, updated: prevStat.updated + 1)
          : (added: prevStat.added + 1, updated: prevStat.updated);
      final old = byId[e.id];
      if (old != null) replaced.addAll(old.previews);
      byId[e.id] = e;
    }

    var next = cur.copyWith(entries: byId.values.toList());
    if (custom != null) {
      final cloud = _defs(custom['defs']);
      final cloudIds = {for (final d in cloud) d.webId};
      next = next.copyWith(
        customDefs: [
          ...cloud,
          for (final d in cur.customDefs)
            if (!cloudIds.contains(d.webId)) d,
        ],
        order: custom.containsKey('order') ? _strs(custom['order']) : cur.order,
        hidden: custom.containsKey('hidden')
            ? _strs(custom['hidden']).toSet()
            : cur.hidden,
        labels: {...cur.labels, ..._labelsOf(custom['defs'])},
      );
    }
    if (pools != null) {
      final merged = {...cur.pools};
      for (final en in pools.entries) {
        final cat = tagCategoryByWebId(en.key);
        if (cat == null) continue;
        final mine = merged[cat] ?? const <String>[];
        merged[cat] = [
          ...mine,
          for (final t in _strs(en.value))
            if (!mine.contains(t)) t,
        ];
      }
      next = next.copyWith(pools: merged);
    }
    final write = _set(next);
    await write;
    if (ref.mounted) {
      unawaited(
        _gcPreviewFiles(
          replaced,
          keep: [for (final e in _s.entries) ...e.previews],
        ),
      );
    }
    return stat;
  }

  /// 备份条目的预览 → 本机可用的列表。base64 预览落成本机文件,云端预览交给
  /// [resolve];一张本机图都没落成、而本地同条目有本机预览时,保留本机预览
  /// (按本地顺序),并入备份里新增的 http 预览、去掉备份里已没有的。
  static Future<List<String>> _restorePreviews(
    Map<String, dynamic> item,
    String id,
    TagEntry? local,
    List<String> created,
    PreviewResolver? resolve,
  ) async {
    final out = <String>[];
    final seen = <String>{};
    var embedded = false;
    final existing = local?.previews ?? const <String>[];
    for (final p in [
      item['preview'],
      if (item['previews'] case final List l) ...l,
    ]) {
      if (p is! String || p.isEmpty || !seen.add(p)) continue;
      if (previewRefSha(p) case final String sha when resolve != null) {
        final r = await resolve(sha, id, out.length, existing);
        if (out.contains(r)) continue;
        if (!r.startsWith('http') && !existing.contains(r)) created.add(r);
        out.add(r);
        if (!r.startsWith('http')) embedded = true;
        continue;
      }
      if (!p.startsWith('data:')) {
        out.add(p);
        continue;
      }
      final bytes = decodeDataUrl(p);
      if (bytes == null) continue;
      try {
        final path = await savePreviewBytes(id, out.length, bytes);
        created.add(path);
        out.add(path);
        embedded = true;
      } catch (_) {}
    }
    if (embedded || local == null) return out;
    if (local.previews.every((p) => p.startsWith('http'))) return out;
    return [
      for (final p in local.previews)
        if (!p.startsWith('http') || out.contains(p)) p,
      for (final p in out)
        if (!local.previews.contains(p)) p,
    ];
  }
}

/// 后台删一批文件(预览图),删不掉的跳过。
Future<void> _deleteFilesInIsolate(List<String> paths) => Isolate.run(() {
  for (final p in paths) {
    try {
      File(p).deleteSync();
    } catch (_) {}
  }
});
