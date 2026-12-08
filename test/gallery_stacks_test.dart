import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/features/gallery/gallery_stacks.dart';
import 'package:plana_app/features/gallery/gallery_store.dart';
import 'package:plana_app/features/gallery/models.dart';

ResultImage _img(
  String id, {
  required int createdAt,
  int seed = 1,
  int batchIndex = -1,
  String? inpaintFrom,
  ResultBadge badge = ResultBadge.none,
}) => ResultImage(
  id: id,
  width: 512,
  height: 768,
  seed: seed,
  batchIndex: batchIndex,
  createdAt: createdAt,
  inpaintFrom: inpaintFrom,
  badge: badge,
);

GallerySearchMeta _meta(String model, String text) => (
  model: model,
  text: text,
  ids: const [],
  cards: const [],
  folds: const [],
);

void main() {
  group('lineageAncestorsOf', () {
    test('沿 inpaintFrom 向上收集存活祖先并防御环路', () {
      final t = DateTime(2026, 12, 2, 12).millisecondsSinceEpoch;
      final a = _img('a', createdAt: t);
      final b = _img('b', createdAt: t + 1000, inpaintFrom: 'a');
      final c = _img('c', createdAt: t + 2000, inpaintFrom: 'b');
      expect(
        lineageAncestorsOf('c', [c, b, a]).map((e) => e.id).toList(),
        ['b', 'a'],
      );
      expect(lineageAncestorsOf('a', [c, b, a]), isEmpty);

      // 环路不死循环
      final cyc1 = _img('x', createdAt: t, inpaintFrom: 'y');
      final cyc2 = _img('y', createdAt: t + 1000, inpaintFrom: 'x');
      expect(
        lineageAncestorsOf('y', [cyc2, cyc1]).map((e) => e.id).toList(),
        ['x'],
      );
    });
  });

  group('collapseGalleryStacks', () {
    test('纵向演变链(重绘/超分/打码)与分支自动合栈，最新稿在前，穿透已删中间节点', () {
      final t = DateTime(2026, 12, 2, 12).millisecondsSinceEpoch;
      final base = _img('base', createdAt: t);
      final deletedMid = _img('mid', createdAt: t + 1000, inpaintFrom: 'base');
      final up = _img(
        'up',
        createdAt: t + 2000,
        inpaintFrom: 'mid',
        badge: ResultBadge.upscaled,
      );
      final branch = _img(
        'branch',
        createdAt: t + 3000,
        inpaintFrom: 'base',
        badge: ResultBadge.inpaint,
      );
      final solo = _img('solo', createdAt: t + 5000);

      // 当前列表里 deletedMid 已删,但 allById 仍含全部记录时仍能穿透连通
      final visible = [solo, branch, up, base];
      final stacks = collapseGalleryStacks(
        visible,
        const {},
        allById: {for (final r in [...visible, deletedMid]) r.id: r},
      );
      expect(stacks, hasLength(2));
      expect(stacks[0].kind, StackKind.single);
      expect(stacks[0].lead.id, 'solo');
      expect(stacks[1].kind, StackKind.lineage);
      expect(stacks[1].items.map((e) => e.id).toList(), [
        'branch',
        'up',
        'base',
      ]);
      expect(stacks[1].lead.id, 'branch');
    });

    test('横向连抽按同批次或 15 分钟内同模型同词聚堆，超时/换词/无元数据老图不误合', () {
      final t = DateTime(2026, 12, 2, 14).millisecondsSinceEpoch;
      // 同批次 2 张(无检索文本也能靠 seed + batchIndex >= 0 合并)
      final b1 = _img('b1', createdAt: t + 2000, seed: 42, batchIndex: 1);
      final b0 = _img('b0', createdAt: t + 1000, seed: 42, batchIndex: 0);

      // 同模型同词 5 分钟内连抽 3 张
      final p2 = _img('p2', createdAt: t - 10000);
      final p1 = _img('p1', createdAt: t - 120000);
      final p0 = _img('p0', createdAt: t - 240000);

      // 超出 15 分钟窗口的同词图不合并
      final lateSame = _img('late', createdAt: t - 240000 - kBurstWindowMs - 1);

      // 不同词不合并
      final diffPrompt = _img('diff', createdAt: t - 250000 - kBurstWindowMs);

      // 无检索元数据的独立老图(间隔 1 分钟)不误合并
      final legacy1 = _img('leg1', createdAt: t - 2000000);
      final legacy0 = _img('leg0', createdAt: t - 2060000);

      final byId = <String, GallerySearchMeta>{
        'p2': _meta('nai-v4', '1girl, blue sky'),
        'p1': _meta('nai-v4', '1girl, blue sky'),
        'p0': _meta('nai-v4', '1girl, blue sky'),
        'late': _meta('nai-v4', '1girl, blue sky'),
        'diff': _meta('nai-v4', '1boy, night city'),
      };

      final stacks = collapseGalleryStacks([
        b1,
        b0,
        p2,
        p1,
        p0,
        lateSame,
        diffPrompt,
        legacy1,
        legacy0,
      ], byId);

      expect(
        [
          for (final s in stacks)
            '${s.kind.name}:${s.items.map((e) => e.id).join(',')}',
        ],
        [
          'burst:b1,b0',
          'burst:p2,p1,p0',
          'single:late',
          'single:diff',
          'single:leg1',
          'single:leg0',
        ],
      );
    });

    test('groupStacksByDay 按终稿日期分段', () {
      final now = DateTime(2026, 12, 2, 18);
      final todayNew = _img(
        'today',
        createdAt: DateTime(2026, 12, 2, 10).millisecondsSinceEpoch,
        inpaintFrom: 'yest',
      );
      final yestBase = _img(
        'yest',
        createdAt: DateTime(2026, 12, 1, 20).millisecondsSinceEpoch,
      );
      final yestSolo = _img(
        'yestSolo',
        createdAt: DateTime(2026, 12, 1, 15).millisecondsSinceEpoch,
      );
      final stacks = collapseGalleryStacks([
        todayNew,
        yestBase,
        yestSolo,
      ], const {});
      final days = groupStacksByDay(stacks, now);
      expect(days, hasLength(2));
      expect(days[0].stacks.single.items.map((e) => e.id).toList(), [
        'today',
        'yest',
      ]);
      expect(days[1].stacks.single.lead.id, 'yestSolo');
    });
  });
}
