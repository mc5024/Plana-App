import 'gallery_dates.dart';
import 'gallery_store.dart' show GallerySearchMeta;
import 'models.dart';

/// 网格叠栈类型:单图 / 纵向演变链(重绘、超分、打码) / 横向连抽堆(同批或短时同词)。
enum StackKind { single, lineage, burst }

/// 网格里的一个视觉单元。[items] 新→旧排列,[lead] 即展示在网格里的终稿/代表图。
class GalleryItemStack {
  const GalleryItemStack({required this.kind, required this.items});

  final StackKind kind;
  final List<ResultImage> items;

  ResultImage get lead => items.first;
  int get count => items.length;
  bool get isStacked => items.length > 1;
  String get key => '${kind.name}:${lead.id}';
}

/// 按天分段的叠栈组。[leads] 与 [stacks] 一一对应且不可变，避免网格每帧重建。
typedef GalleryStackDayGroup = ({
  String key,
  String label,
  List<GalleryItemStack> stacks,
  List<ResultImage> leads,
});

/// 连抽聚堆允许的相邻最大时间间隔(15 分钟)。
const kBurstWindowMs = 15 * 60 * 1000;

/// 沿 [ResultImage.inpaintFrom] 向上找出 [imageId] 在 [pool] 中仍然存活的所有祖先旧版。
/// 传入 [allById]（如含回收站条目）时可穿透已删中间节点继续上溯。
List<ResultImage> lineageAncestorsOf(
  String imageId,
  Iterable<ResultImage> pool, {
  Map<String, ResultImage>? allById,
}) {
  final liveById = {for (final r in pool) r.id: r};
  final lookup = allById ?? liveById;
  final cur = liveById[imageId] ?? lookup[imageId];
  if (cur == null) return const [];
  final out = <ResultImage>[];
  final seen = <String>{imageId};
  var parentId = cur.inpaintFrom;
  while (parentId != null && seen.add(parentId)) {
    final live = liveById[parentId];
    if (live != null) {
      out.add(live);
      parentId = live.inpaintFrom;
      continue;
    }
    final ghost = lookup[parentId];
    if (ghost == null) break;
    parentId = ghost.inpaintFrom;
  }
  return out;
}

/// 将结果列表(新→旧)折叠为纵向演变链 + 横向连抽堆。
///
/// 1. 演变链优先:通过 `inpaintFrom` 连通同一衍生族(穿透过已删中间节点),组内保持
///    新→旧,首张即终稿。
/// 2. 连抽聚堆:剩余独立图按序扫描,相邻两张时间间隔 <= [kBurstWindowMs] 且同批次
///    (`seed` 相同且 `batchIndex >= 0`)或同模型 + 同非空提示词指纹时聚为连抽堆。
List<GalleryItemStack> collapseGalleryStacks(
  List<ResultImage> items,
  Map<String, GallerySearchMeta> byId, {
  Map<String, ResultImage>? allById,
}) {
  if (items.isEmpty) return const [];
  final indexOf = <String, int>{
    for (var i = 0; i < items.length; i++) items[i].id: i,
  };
  final lookup = allById ?? {for (final r in items) r.id: r};

  // 并查集连通演变链
  final parent = List<int>.generate(items.length, (i) => i);
  int find(int x) {
    while (parent[x] != x) {
      parent[x] = parent[parent[x]];
      x = parent[x];
    }
    return x;
  }

  void union(int a, int b) {
    final ra = find(a), rb = find(b);
    if (ra == rb) return;
    if (ra < rb) {
      parent[rb] = ra;
    } else {
      parent[ra] = rb;
    }
  }

  // 记录非当前视图祖先节点的归属下标：同时解决兄弟分支合并与外部长链 O(N²) 退化
  final ancestorOwner = <String, int>{};
  for (var i = 0; i < items.length; i++) {
    var src = items[i].inpaintFrom;
    final seen = <String>{items[i].id};
    final trail = <String>[];
    var owner = i;
    while (src != null && seen.add(src)) {
      final hit = indexOf[src];
      if (hit != null) {
        union(i, hit);
        owner = find(i);
        break;
      }
      final prevOwner = ancestorOwner[src];
      if (prevOwner != null) {
        union(i, prevOwner);
        owner = find(i);
        break;
      }
      trail.add(src);
      src = lookup[src]?.inpaintFrom;
    }
    if (trail.isNotEmpty) {
      final root = find(owner);
      for (final id in trail) {
        ancestorOwner[id] = root;
      }
    }
  }

  final comps = <int, List<int>>{};
  for (var i = 0; i < items.length; i++) {
    comps.putIfAbsent(find(i), () => []).add(i);
  }

  // 多图演变链先定型,单图进入连抽聚堆判定
  final placed = <({int order, GalleryItemStack stack})>[];
  final singles = <int>[];
  for (final e in comps.entries) {
    final idxs = e.value;
    if (idxs.length > 1) {
      placed.add((
        order: idxs.first,
        stack: GalleryItemStack(
          kind: StackKind.lineage,
          items: [for (final k in idxs) items[k]],
        ),
      ));
    } else {
      singles.add(idxs.single);
    }
  }
  singles.sort();

  bool sameBurst(ResultImage a, ResultImage b) {
    if (a.createdAt <= 0 || b.createdAt <= 0) return false;
    if ((a.createdAt - b.createdAt).abs() > kBurstWindowMs) return false;
    if (a.batchIndex >= 0 && b.batchIndex >= 0 && a.seed == b.seed) {
      return true;
    }
    final ma = byId[a.id];
    final mb = byId[b.id];
    if (ma == null || mb == null || ma.text.isEmpty) return false;
    return ma.model == mb.model && ma.text == mb.text;
  }

  var i = 0;
  while (i < singles.length) {
    final run = <int>[singles[i]];
    var j = i + 1;
    while (j < singles.length &&
        sameBurst(items[run.last], items[singles[j]])) {
      run.add(singles[j]);
      j++;
    }
    placed.add((
      order: run.first,
      stack: GalleryItemStack(
        kind: run.length > 1 ? StackKind.burst : StackKind.single,
        items: [for (final k in run) items[k]],
      ),
    ));
    i = j;
  }

  placed.sort((a, b) => a.order.compareTo(b.order));
  return [for (final p in placed) p.stack];
}

/// 按 [GalleryItemStack.lead] 的时间将叠栈列表按天分段。
List<GalleryStackDayGroup> groupStacksByDay(
  List<GalleryItemStack> stacks,
  DateTime now, {
  int Function(ResultImage r)? at,
}) {
  final by = <int, List<GalleryItemStack>>{};
  var lo = 0, hi = 0, day = 0;
  for (final s in stacks) {
    final t = at?.call(s.lead) ?? s.lead.createdAt;
    if (t <= 0) {
      by.putIfAbsent(0, () => []).add(s);
      continue;
    }
    if (t < lo || t >= hi) {
      final d = DateTime.fromMillisecondsSinceEpoch(t);
      day = galleryDayKey(t);
      lo = DateTime(d.year, d.month, d.day).millisecondsSinceEpoch;
      hi = DateTime(d.year, d.month, d.day + 1).millisecondsSinceEpoch;
    }
    by.putIfAbsent(day, () => []).add(s);
  }
  return [
    for (final e in by.entries)
      (
        key: '${e.key}',
        label: galleryDayLabel(e.key, now),
        stacks: e.value,
        leads: List<ResultImage>.unmodifiable([
          for (final s in e.value) s.lead,
        ]),
      ),
  ];
}
