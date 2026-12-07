import 'dart:async';
import 'dart:math' show min;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/live_progress/live_progress.dart';
import '../../core/platform/background_task.dart';
import '../../core/platform/continued_work.dart';
import '../../core/net/anlas_provider.dart';
import '../shell/shell_state.dart';
import 'cost.dart';
import 'gen_queue.dart';
import 'generate_state.dart';
import '../fixed_tags/fixed_tags.dart';
import 'canvas_state.dart';
import 'gen_modules.dart';
import 'generation_controller.dart';
import 'models.dart' show GenerateState, vibeSupportsModel;
import 'nai_request.dart' show effectiveInpaintStrength;
import 'vibe_encoder.dart' show vibeEncodeFeeKey, vibeEncodeFeeProvider;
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

  Future<int> _snapshotUnitCost(GenerateState snapshot) async {
    final isOpus = ref.read(anlasProvider).asData?.value?.isOpus ?? false;
    final v5Charged = ref.read(v5ChargedProvider);
    final job = snapshot.inpaint;
    final base = job != null
        ? estimateInpaintCost(
            snapshot,
            isOpus: isOpus,
            sendW: job.sendSize?.$1 ?? snapshot.params.width,
            sendH: job.sendSize?.$2 ?? snapshot.params.height,
            strength: effectiveInpaintStrength(
              snapshot.params.model,
              job.strength,
            ),
            v5Charged: v5Charged,
          )
        : estimateCost(snapshot, isOpus: isOpus, v5Charged: v5Charged);
    if (base > 0) return base;
    if (!vibeSupportsModel(snapshot.params.model)) return 0;
    final feeKey = vibeEncodeFeeKey(snapshot);
    if (feeKey.isEmpty) return 0;
    try {
      return await ref.read(vibeEncodeFeeProvider(feeKey).future);
    } catch (_) {
      return (feeKey.split('\n').length - 1) * 2;
    }
  }

  Future<void> start({bool paidConfirmed = false}) async {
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
    state = LoopStatus(active: true, batch: 1, total: total);
    // 手机只在开跑时切一次图库;平板首页已经常驻画布,留在三栏工作台。
    if (!ref.read(tabletWorkspaceProvider)) {
      ref.read(shellIndexProvider.notifier).revealGallery();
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
        // 每张重读来源画布那组内容(切去别的画布改的不串进来);每轮锁定局部副本,
        // 避免并发 worker 在 await 期间互相覆写 origin 内容。
        final roundPrompts =
            ref.read(canvasWorkspaceProvider).find(canvasId)?.prompts ??
            prompts;
        prompts = roundPrompts;
        final snapshot = stripHiddenModules(
          roundPrompts.applyTo(ref.read(generateProvider)),
          ref.read(genModulesProvider).value ?? const GenModuleSettings(),
        );
        if (total == 0 && !paidConfirmed) {
          if (await _snapshotUnitCost(snapshot) > 0) {
            ok = false;
            break;
          }
          if (!ok || state.stopping) break;
        }
        if (total != 0 && dispatched >= total) break;
        dispatched++;
        String? jobId;
        // 非 ok 一律停(含用户取消):挂机连续失败无意义,也不该替用户决定重试
        final GenOutcome outcome;
        try {
          outcome = await gen.generate(
            using: snapshot,
            galleryTarget: galleryTarget,
            fixedTags: fixedTags,
            origin: (canvasId: canvasId, content: roundPrompts),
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
    } catch (_) {
      ok = false;
    } finally {
      final l = l10nNow;
      lease.end(
        success: ok,
        title: ok
            ? l.loopDone
            : (done > 0 ? l.loopAborted : l.generationFailed),
        detail: l.bgImagesDone(done),
      );
      state = const LoopStatus();
    }

    // 循环期间单张不撤/不留通知(见 generation_controller._inLoop),
    // 仅在无其余并行生成且通知由出图持有时统一收尾。
    if (LiveProgress.instance.active &&
        ref.read(generationProvider).jobs.isEmpty) {
      try {
        final l = l10nNow;
        await LiveProgress.instance.finish(
          title: ok
              ? l.loopDone
              : (done > 0 ? l.loopAborted : l.generationFailed),
          text: _appForeground
              ? ''
              : (done > 0 ? l.loopDoneText(done) : l.tapToReturn),
          short: ok ? l.shortDone : l.shortStopped,
          keep: !_appForeground,
        );
      } catch (_) {}
    }
    // 循环收尾后放行排队任务(失败中止时不放行,先让用户处理错误)
    if (ok) {
      unawaited(
        ref.read(genQueueProvider.notifier).maybeStart().catchError((_) {}),
      );
    }
  }

  /// 请求停止:当前张跑完后不再续(不打断进行中的生成)。
  void stop() {
    if (state.active) state = state.copyWith(stopping: true);
  }

  /// 强停循环:停止后续续张并取消池中全部在途任务。
  void forceCancel() {
    stop();
    ref.read(genQueueProvider.notifier).stopAfterCurrent();
    final gen = ref.read(generationProvider.notifier);
    final ids = [for (final j in ref.read(generationProvider).jobs) j.id];
    for (final id in ids) {
      gen.cancelJob(id);
    }
  }
}
