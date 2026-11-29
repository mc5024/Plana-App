// 循环接上持续处理(iOS 26):系统担保时后台照样派下一张,系统界面点停止 = 循环的停止;
// 系统不给时还是老规矩 —— 在后台不派新单,回到前台再续。
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/platform/continued_work.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/features/fixed_tags/fixed_tags.dart';
import 'package:plana_app/features/gallery/albums/album_models.dart';
import 'package:plana_app/features/generate/canvas_models.dart';
import 'package:plana_app/features/generate/gen_jobs.dart';
import 'package:plana_app/features/generate/generate_state.dart';
import 'package:plana_app/features/generate/generation_controller.dart';
import 'package:plana_app/features/generate/loop_controller.dart';
import 'package:plana_app/features/generate/models.dart';

class _ControlledGeneration extends GenerationNotifier {
  final replies = <Completer<GenOutcome>>[];
  final jobs = <String>[];

  @override
  GenPool build() => const GenPool(jobs: [], selectedId: null);

  @override
  Future<int> concurrency() async => 1;

  @override
  Future<GenOutcome> generate({
    GallerySaveTarget? galleryTarget,
    GenerateState? using,
    FixedTagsState? fixedTags,
    bool stay = false,
    void Function(String)? onJob,
    CanvasOrigin? origin,
  }) {
    final id = 'job${replies.length}';
    jobs.add(id);
    onJob?.call(id);
    final reply = Completer<GenOutcome>();
    replies.add(reply);
    return reply.future;
  }
}

class _FakeHost implements ContinuedHost {
  _FakeHost({required this.grant});

  final bool grant;
  final begins = <String>[];
  final ends = <bool>[];
  String subtitle = '';

  @override
  bool get available => true;

  @override
  Future<bool> supported() async => grant;

  @override
  Future<int?> begin(String title, String subtitle) async {
    begins.add(title);
    return grant ? 1 : null;
  }

  @override
  void update(
    int id, {
    required int completed,
    required int total,
    required String title,
    required String subtitle,
  }) => this.subtitle = subtitle;

  @override
  void end(int id, {required bool success}) => ends.add(success);
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late AppStores stores;
  late ProviderContainer c;
  late _ControlledGeneration gen;

  void goBackground() {
    for (final s in const [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      binding.handleAppLifecycleStateChanged(s);
    }
  }

  void goForeground() {
    for (final s in const [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      binding.handleAppLifecycleStateChanged(s);
    }
  }

  _FakeHost useHost({required bool grant}) {
    final host = _FakeHost(grant: grant);
    ContinuedWork.debugInstance = ContinuedWork.debugCreate(host);
    return host;
  }

  setUp(() {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    stores = AppStores.ephemeral();
    gen = _ControlledGeneration();
    c = ProviderContainer(
      overrides: [
        appStoresProvider.overrideWithValue(stores),
        generationProvider.overrideWith(() => gen),
      ],
    );
    c.read(generateProvider.notifier).setLoop(LoopCount.x4);
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    ContinuedWork.debugInstance = null;
    if (binding.lifecycleState != AppLifecycleState.resumed) goForeground();
    stores.flushNow();
    await stores.gallery.idle;
    c.dispose();
  });

  Future<void> dispatched(int count) async {
    for (var i = 0; i < 100 && gen.replies.length < count; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(gen.replies.length, count);
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 30));

  test('系统担保时切到后台照样一张接一张出完,收尾交回', () async {
    final host = useHost(grant: true);
    final loop = c.read(loopStatusProvider.notifier).start();
    await dispatched(1);
    expect(host.begins, ['循环出图']);
    goBackground();
    for (var i = 0; i < 4; i++) {
      gen.replies[i].complete(GenOutcome.ok);
      if (i < 3) await dispatched(i + 2);
    }
    await loop;
    expect(gen.replies, hasLength(4));
    // 完成态亮一下再交回
    await Future<void>.delayed(const Duration(milliseconds: 1700));
    expect(host.ends, [true]);
    expect(host.subtitle, '已出 4 张');
  });

  test('在系统界面点停止:手上这张跑完就不再续', () async {
    useHost(grant: true);
    final loop = c.read(loopStatusProvider.notifier).start();
    await dispatched(1);
    goBackground();
    debugContinuedExpired(ContinuedWork.instance, 1);
    expect(c.read(loopStatusProvider).stopping, isTrue);
    gen.replies[0].complete(GenOutcome.ok);
    await loop;
    await settle();
    expect(gen.replies, hasLength(1));
    expect(c.read(loopStatusProvider).active, isFalse);
  });

  test('系统不给(旧系统):在后台不派下一张,回到前台再续', () async {
    final host = useHost(grant: false);
    final loop = c.read(loopStatusProvider.notifier).start();
    await dispatched(1);
    goBackground();
    gen.replies[0].complete(GenOutcome.ok);
    await settle();
    expect(gen.replies, hasLength(1), reason: '后台派出去的新单活不过挂起');

    goForeground();
    await dispatched(2);
    expect(host.begins, hasLength(2), reason: '回到前台补提交一次(还是不给)');
    c.read(loopStatusProvider.notifier).stop();
    gen.replies[1].complete(GenOutcome.ok);
    await loop;
    expect(host.ends, isEmpty);
  });
}
