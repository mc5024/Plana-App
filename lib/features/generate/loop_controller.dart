import 'dart:async';
import 'dart:math' show min;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/live_progress/live_progress.dart';
import '../../core/platform/background_task.dart';
import '../../core/platform/continued_work.dart';
import '../shell/shell_state.dart';
import 'gen_queue.dart';
import 'generate_state.dart';
import '../fixed_tags/fixed_tags.dart';
import 'canvas_state.dart';
import 'gen_modules.dart';
import 'generation_controller.dart';
import '../gallery/albums/album_state.dart';
import '../../l10n/l10n.dart';

/// 循环生成状态。batch 为当前第几张(1-based);total 0 表示无限;
/// stopping 表示已请求停止,本张跑完后不再续。
class LoopStatus {
  const LoopStatus({
    this.active = false,
    this.batch = 0,
    this.total = 0,
    this.stopping = false,
  });

  final bool active;
  final int batch;
  final int total;
  final bool stopping;

  LoopStatus copyWith({bool? active, int? batch, int? total, bool? stopping}) =>
      LoopStatus(
        active: active ?? this.active,
        batch: batch ?? this.batch,
        total: total ?? this.total,
        stopping: stopping ?? this.stopping,
      );
}

final loopStatusProvider = NotifierProvider<LoopNotifier, LoopStatus>(
  LoopNotifier.new,
);

/// 循环控制器:顺序连跑 N 张(每轮重读来源画布的词与出图参数和当前全局设置,seed 留空
/// 则每轮随机、停止让当前张跑完)。与 web 不同:单张失败即停(移动端挂机
/// 连续失败无意义),错误由单张生成流程弹出。
class LoopNotifier extends Notifier<LoopStatus> {
  @override
  LoopStatus build() => const LoopStatus();

  bool get _appForeground =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  Future<void> start() async {
    // 手动生成中不再让位:并行之后手动那条只是池子里的一员,循环照常投。
    if (state.active || ref.read(genQueueProvider).active) return;
    final total = ref.read(generateProvider).params.loop.count; // 开跑时锁档位
    // Treat reusable prompt fragments like the other loop settings: edits made
    // while the loop is running affect the next loop, not the current one.
    final fixedTags = ref.read(fixedTagsProvider);
    final canvasId = ref.read(canvasWorkspaceProvider).activeId;
    // 来源画布被删了就接着用它最后那组词和参数跑完,不半路改用别的画布的
    var prompts = CanvasPrompts.of(ref.read(generateProvider));
    final galleryTarget = ref.read(gallerySaveTargetProvider);
    state = LoopStatus(active: true, total: total);
    // 手机只在开跑时切一次图库;平板首页已经常驻画布,留在三栏工作台。
    if (!ref.read(tabletWorkspaceProvider)) {
      ref.read(shellIndexProvider.notifier).select(kTabGallery);
    }

    final gen = ref.read(generationProvider.notifier);
    var dispatched = 0; // 已投出的张数(含在跑的)
    var done = 0; // 成功张数
    var ok = true;
    final running = <String>{}; // 在跑的那几单,后台进度条按它们的步数走

    // iOS 26 起切到后台也接着出(见 ContinuedWork):锁屏 / 灵动岛上一根总进度条,
    // 在那里点停止 = 这里的「停止」,手上那张跑完就不再续。
    final lease = ContinuedWork.instance.begin(
      title: l10nNow.bgLoopTitle,
      progress: () {
        var f = 0.0;
        for (final id in running) {
          f += gen.jobFraction(id);
        }
        final l = l10nNow;
        return total > 0
            ? (
                fraction: (done + f) / total,
                detail: l.bgImageOf(min(done + 1, total), total),
              )
            : (
                fraction: ContinuedWork.unbounded(done + f),
                detail: l.bgImagesDone(done),
              );
      },
      onCancel: stop,
    );

    // 一个 worker 就是一个并发槽:同时最多投这么多条,每条跑完立刻补下一条。
    // 不是「一次性把 N 张全塞进池子」—— 那样「失败即停」就没意义了(全投出去
    // 才发现第一张就挂了),而且会把 20 条的池子上限一次撑满。
    Future<void> worker() async {
      while (ok && !state.stopping && (total == 0 || dispatched < total)) {
        // iOS 在后台时先不派:新请求活不过挂起,白扣点还会因失败把循环停掉
        await untilForeground(cancelled: () => state.stopping);
        // 等的这段别的 worker 可能已经投满或失败了
        if (!ok || state.stopping || (total != 0 && dispatched >= total)) break;
        // 每张重读来源画布那组内容(切去别的画布改的不串进来);张数等全局
        // 设置取当前的。
        prompts =
            ref.read(canvasWorkspaceProvider).find(canvasId)?.prompts ??
            prompts;
        final snapshot = stripHiddenModules(
          prompts.applyTo(ref.read(generateProvider)),
          ref.read(genModulesProvider).value ?? const GenModuleSettings(),
        );
        dispatched++;
        String? jobId;
        // 非 ok 一律停(含用户取消):挂机连续失败无意义,也不该替用户决定重试
        final GenOutcome outcome;
        try {
          outcome = await gen.generate(
            using: snapshot,
            galleryTarget: galleryTarget,
            fixedTags: fixedTags,
            origin: (canvasId: canvasId, content: prompts),
            onJob: (id) => running.add(jobId = id),
          );
        } finally {
          running.remove(jobId);
        }
        if (outcome != GenOutcome.ok) {
          ok = false;
          break;
        }
        done++;
        state = state.copyWith(batch: done + 1);
      }
    }

    try {
      final workers = await gen.concurrency();
      await Future.wait([for (var i = 0; i < workers; i++) worker()]);
    } finally {
      final l = l10nNow;
      lease.end(
        success: ok,
        title: ok
            ? l.loopDone
            : (done > 0 ? l.loopAborted : l.generationFailed),
        detail: l.bgImagesDone(done),
      );
    }
    state = const LoopStatus();

    // 循环期间单张不撤/不留通知(见 generation_controller._inLoop),
    // 统一在此收尾:岛上先显示完成态;前台不留通知,后台留一条汇总可点回应用。
    final l = l10nNow;
    await LiveProgress.instance.finish(
      title: ok ? l.loopDone : (done > 0 ? l.loopAborted : l.generationFailed),
      text: _appForeground
          ? ''
          : (done > 0 ? l.loopDoneText(done) : l.tapToReturn),
      short: ok ? l.shortDone : l.shortStopped,
      keep: !_appForeground,
    );
    // 循环收尾后放行排队任务(失败中止时不放行,先让用户处理错误)
    if (ok) unawaited(ref.read(genQueueProvider.notifier).maybeStart());
  }

  /// 请求停止:当前张跑完后不再续(不打断进行中的生成)。
  void stop() {
    if (state.active) state = state.copyWith(stopping: true);
  }
}
