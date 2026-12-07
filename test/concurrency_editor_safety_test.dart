import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/live_progress/live_progress.dart';
import 'package:plana_app/core/net/backend_client.dart';
import 'package:plana_app/core/net/nai_client.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/core/util/friendly_error.dart';
import 'package:plana_app/features/editor/data/suggestions.dart'
    show OfflineTagMeta, offlineTagMeta;
import 'package:plana_app/features/editor/editor_models.dart';
import 'package:plana_app/features/editor/widgets/annotated_field.dart';
import 'package:plana_app/features/editor/widgets/rich_tag_controller.dart';
import 'package:plana_app/features/gallery/gallery_search.dart';
import 'package:plana_app/features/generate/canvas_models.dart';
import 'package:plana_app/features/generate/models.dart';
import 'package:plana_app/features/inpaint/censor_detect.dart';
import 'package:plana_app/features/inpaint/inpaint_ops.dart';
import 'package:plana_app/features/lora/lora_install_queue.dart';

Directory _tempRoot(String prefix) {
  final root = Directory.systemTemp.createTempSync(prefix);
  addTearDown(() async {
    for (var i = 0; i < 10; i++) {
      try {
        root.deleteSync(recursive: true);
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });
  return root;
}

void _writeSnapshot(Directory root, String id, String prompt, String ref) {
  File('${root.path}/gallery/inputs/$id.json')
    ..createSync(recursive: true)
    ..writeAsStringSync(
      jsonEncode({
        'v': 1,
        'refs': [ref],
        'state': {
          'prompt': prompt,
          'params': {'model': 'nai-diffusion-4-5-full'},
        },
      }),
    );
}

Future<void> _until(bool Function() done) async {
  for (var i = 0; i < 120 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

class _NonLinearScaler extends TextScaler {
  const _NonLinearScaler(this.factor);

  final double factor;

  @override
  double scale(double fontSize) => fontSize >= 100 ? 100.0 : fontSize * factor;

  @override
  double get textScaleFactor => factor;

  @override
  bool operator ==(Object other) =>
      other is _NonLinearScaler && other.factor == factor;

  @override
  int get hashCode => factor.hashCode;
}

class _MapMeta implements OfflineTagMeta {
  _MapMeta(this._map);

  final Map<String, String> _map;

  @override
  String? transOf(String key) => _map[key];

  @override
  int? countOf(String key) => null;
}

class _SeededLoraQueue extends LoraInstallQueue {
  _SeededLoraQueue(this._initial);

  final List<LoraInstallJob> _initial;

  @override
  List<LoraInstallJob> build() => _initial;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('1. 检索回填并发、画布历史容错与 LoRA 队列精准清理', () {
    test('GallerySearchNotifier 回填期间 put 新图不被陈旧快照抹除，removeAll 不复活', () async {
      final root = _tempRoot('plana_search_race_');
      for (var i = 0; i < 220; i++) {
        _writeSnapshot(root, 'old$i', 'old_tag_$i', 'b$i');
      }
      final stores = await AppStores.open(rootOverride: root);
      final c = ProviderContainer(
        overrides: [appStoresProvider.overrideWithValue(stores)],
      );
      addTearDown(c.dispose);
      c.listen(gallerySearchProvider, (_, _) {});

      final notifier = c.read(gallerySearchProvider.notifier);
      // 回填开始前/进行中立即插入新图并移除旧图
      notifier.put(
        'fresh_new',
        GenerateState.initial().copyWith(prompt: 'brand_new_cat'),
      );
      notifier.removeAll(['old210', 'old215']);

      await _until(() {
        final s = c.read(gallerySearchProvider);
        return !s.building && s.byId.containsKey('old0');
      });

      final byId = c.read(gallerySearchProvider).byId;
      expect(byId.containsKey('fresh_new'), isTrue);
      expect(byId['fresh_new']!.text, 'brand new cat');
      expect(byId.containsKey('old210'), isFalse);
      expect(byId.containsKey('old215'), isFalse);
    });

    test('GallerySearchNotifier.clear() 即使内存为空也中止回填并清盘', () async {
      final root = _tempRoot('plana_search_clear_');
      for (var i = 0; i < 60; i++) {
        _writeSnapshot(root, 'k$i', 'tag_$i', 'r$i');
      }
      final stores = await AppStores.open(rootOverride: root);
      final c = ProviderContainer(
        overrides: [appStoresProvider.overrideWithValue(stores)],
      );
      addTearDown(c.dispose);
      c.listen(gallerySearchProvider, (_, _) {});

      // 内存尚空时立刻 clear()，回填结果不得写回
      c.read(gallerySearchProvider.notifier).clear();
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(c.read(gallerySearchProvider).byId, isEmpty);
      expect(await stores.gallery.readSearchIndex(), isEmpty);
    });

    test('CanvasHistoryStore 损坏/不可读文件存在时不缓存空列表也不覆写原文件', () async {
      final root = _tempRoot('plana_hist_corrupt_');
      final stores = await AppStores.open(rootOverride: root);
      final histFile = File('${root.path}/workspace/history/c1.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{corrupted_json');

      final loaded = await stores.history.load('c1');
      expect(loaded, isEmpty);

      // 尝试记录新出图时因磁盘已有损坏文件读取失败，不得覆盖原文件
      await stores.history.record(
        'c1',
        const CanvasPrompts(prompt: 'new_prompt'),
        ['r1'],
      );
      expect(histFile.readAsStringSync(), '{corrupted_json');
    });

    test('LoraInstallQueueNotifier.removeFinished 仅摘除指定已完成任务', () {
      final c = ProviderContainer(
        overrides: [
          loraInstallQueueProvider.overrideWith(
            () => _SeededLoraQueue(const [
              LoraInstallJob(
                versionId: 101,
                name: 'A',
                status: LoraInstallStatus.done,
                lrId: 'lr_a',
              ),
              LoraInstallJob(
                versionId: 102,
                name: 'B',
                status: LoraInstallStatus.done,
                lrId: 'lr_b',
              ),
              LoraInstallJob(
                versionId: 103,
                name: 'C',
                status: LoraInstallStatus.installing,
              ),
            ]),
          ),
        ],
      );
      addTearDown(c.dispose);

      c.read(loraInstallQueueProvider.notifier).removeFinished(101);
      final ids = [for (final j in c.read(loraInstallQueueProvider)) j.versionId];
      expect(ids, [102, 103]);
      // 对进行中任务调用 removeFinished 不得摘除
      c.read(loraInstallQueueProvider.notifier).removeFinished(103);
      expect(
        [for (final j in c.read(loraInstallQueueProvider)) j.versionId],
        [102, 103],
      );
    });

    test('LiveProgress 终态后 update/重复 finish 均被拦截', () async {
      expect(LiveProgress.instance.active, isFalse);
      await LiveProgress.instance.finish();
      await LiveProgress.instance.update(step: 1, total: 10);
      expect(LiveProgress.instance.active, isFalse);
    });
  });

  group('2. 自动打码 NMS 排序与 MaskGrid 计数归一化', () {
    test('nms 对跨分块未全局排序的框保留高置信度框而非先出现的低分框', () {
      const lowFull = CensorBox(
        x0: 100,
        y0: 100,
        x1: 200,
        y1: 200,
        cls: CensorClass.nippleF,
        score: 0.21,
      );
      const highTile = CensorBox(
        x0: 102,
        y0: 102,
        x1: 198,
        y1: 198,
        cls: CensorClass.nippleF,
        score: 0.95,
      );
      final out = nms([lowFull, highTile]);
      expect(out, hasLength(1));
      expect(out.single.score, closeTo(0.95, 1e-6));
    });

    test('MaskGrid 面对非 0/1 字节归一化计数，擦空后 isEmpty 为 true', () {
      final grid = MaskGrid(64, 64);
      final raw = Uint8List(8 + grid.cells.length);
      ByteData.sublistView(raw)
        ..setUint32(0, 64)
        ..setUint32(4, 64);
      raw[8] = 255;
      raw[9] = 7;

      expect(grid.decodeInto(raw), isTrue);
      expect(grid.isEmpty, isFalse);
      expect(grid.cells[0], 1);
      expect(grid.cells[1], 1);

      // 重复写 1 不得再次加计数
      expect(grid.setCell(0, 1), isFalse);
      grid.paintDot(4, 4, 8);
      // 擦除两格后必须归零
      expect(grid.setCell(0, 0), isTrue);
      expect(grid.setCell(1, 0), isTrue);
      expect(grid.isEmpty, isTrue);
    });
  });

  group('3. 编辑器排版/注音池、数值组输出与友好异常', () {
    test('outputOf 整组删除未闭合数值组时不残留孤立 ::', () {
      expect(outputOf('1.2::~a~, 0.8::~b~::'), '');
      expect(outputOf('1.2::~a~, 0.8::~b~::, c'), 'c');
      // 仍存活的未闭合数值组仍应正常收口
      expect(outputOf('1.2::keep, ~a~, 0.8::~b~::'), '1.2::keep::');
    });

    test('RichTagController 宽度缓存区分非线性 TextScaler，spacingFor 忽略颜色差异', () {
      final prevMeta = offlineTagMeta;
      offlineTagMeta = _MapMeta(const {
        'xcat': '超长测试译文用于验证非线性字体缩放宽度补偿',
      });
      final ctl = RichTagController(text: 'xcat');
      addTearDown(() {
        offlineTagMeta = prevMeta;
        ctl.dispose();
      });

      const s1 = _NonLinearScaler(1.0);
      const s2 = _NonLinearScaler(1.8);
      final sp1 = ctl.spacingFor(
        ctl.text,
        s1,
        base: kEditorBaseStyle.copyWith(fontSize: 16),
        enabled: true,
      );
      final sp2 = ctl.spacingFor(
        ctl.text,
        s2,
        base: kEditorBaseStyle.copyWith(fontSize: 16),
        enabled: true,
      );
      // 1.8x 与 1.0x 在 100sp 上均映射 100.0，但实际字号缩放结果不同，不得碰撞
      expect(sp1.values.single, isNot(closeTo(sp2.values.single, 0.5)));

      // 仅 color 不同时 spacingFor 必须命中同一缓存 Map 引用
      final spColor = ctl.spacingFor(
        ctl.text,
        s2,
        base: kEditorBaseStyle.copyWith(fontSize: 16, color: Colors.red),
        enabled: true,
      );
      expect(identical(sp2, spColor), isTrue);
    });

    testWidgets('AnnotatedField 单帧超过 400 个不同译文绘制不触发 Use-After-Dispose', (
      tester,
    ) async {
      final prevMeta = offlineTagMeta;
      final tags = <String>[];
      final map = <String, String>{};
      for (var i = 0; i < 420; i++) {
        final name = 'utag_$i';
        tags.add(name);
        map['utag $i'] = '译文$i';
      }
      offlineTagMeta = _MapMeta(map);
      final ctl = RichTagController(text: tags.join(', '));
      final focus = FocusNode();
      addTearDown(() {
        offlineTagMeta = prevMeta;
        ctl.dispose();
        focus.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: SizedBox(
              width: 360,
              height: 600,
              child: AnnotatedField(
                controller: ctl,
                focusNode: focus,
                hint: 'prompt',
                showTrans: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    test('friendlyError 隐藏内部路径与原始 Dart 异常，保留业务异常文案', () {
      expect(friendlyError(NaiException('点数不足')), '点数不足');
      expect(friendlyError(BackendException('会话失效')), '会话失效');
      final fsMsg = friendlyError(
        const FileSystemException('Cannot open file', '/data/user/0/secret.db'),
      );
      expect(fsMsg.contains('/data/user/0'), isFalse);
      expect(
        friendlyError(const SocketException('Failed host lookup')),
        isNot(contains('SocketException')),
      );
      expect(
        friendlyError(TimeoutException('timed out')),
        isNot(contains('TimeoutException')),
      );
      expect(
        friendlyError(PlatformException(code: 'ERR', message: '系统拒绝访问')),
        '系统拒绝访问',
      );
      expect(
        friendlyError(RangeError('bad index')),
        isNot(contains('RangeError')),
      );
    });
  });
}
