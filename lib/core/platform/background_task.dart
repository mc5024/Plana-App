import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../util/log.dart';
import 'continued_work.dart';
import 'platform_support.dart';

/// iOS 后台收尾时间。
///
/// iOS 切走 App 后几秒内就把进程挂起,在途的 NAI 流 / 后端 WebSocket 当场断掉 ——
/// 请求多半已经受理扣点,结果却拿不回来。向系统申请一段后台时间(通常几十秒),
/// 够把在跑的这张收完、落盘。**只是收尾,不是保活**:时间到了系统照样挂起
/// (原生侧届时自动交还,见 tool/ios/SceneDelegate.swift 的 BackgroundTaskBridge)。
///
/// 非 iOS 平台全部 no-op:安卓有前台服务(见 LiveProgress)。原生桥没接上时
/// 也静默放过 —— 这只是锦上添花,不能拖垮生成主流程。
class BackgroundTask {
  BackgroundTask._(this._id);

  final Future<int?> _id;
  var _ended = false;

  static const _ch = MethodChannel('plana/background_task');

  /// 申请一段后台时间,在 finally 里 [end]。
  ///
  /// **调用点不必 await**:批下来几乎是即时的,为它多等一拍反而拖慢出图;
  /// 申请与交还都经同一条通道按序送达,不会出现「先交还、后申请」。
  static BackgroundTask begin(String name) {
    if (!isIOSPlatform) return BackgroundTask._(Future.value());
    return BackgroundTask._(
      _ch.invokeMethod<int>('begin', name).catchError((Object e) {
        logd('[bg-task] 申请失败: $e');
        return null;
      }),
    );
  }

  /// 在后台时间里跑完 [body]。
  static Future<T> run<T>(String name, Future<T> Function() body) async {
    final task = begin(name);
    try {
      return await body();
    } finally {
      task.end();
    }
  }

  /// 交还后台时间,可重复调用。
  void end() {
    if (_ended) return;
    _ended = true;
    unawaited(
      _id.then((id) async {
        if (id == null) return;
        try {
          await _ch.invokeMethod<void>('end', id);
        } catch (_) {}
      }),
    );
  }
}

/// iOS:App 不在前台时等它回来再往下走。
///
/// 循环 / 队列 / AI 连出派下一张之前调:后台派出去的新请求活不过系统挂起,白扣一张
/// 的点,失败还会让循环 / 队列就此停掉。在跑的那几张由 [BackgroundTask] 负责收尾,
/// 这里只拦「再开新的」。[cancelled] 返回 true(用户点了停止)就不再等。
///
/// 系统的持续处理任务在担保时(iOS 26+,见 [ContinuedWork])进程不会被挂起,
/// 后台照样放行。
Future<void> untilForeground({bool Function()? cancelled}) async {
  if (!isIOSPlatform) return;
  final binding = WidgetsBinding.instance;
  bool here() {
    if (ContinuedWork.instance.keepsRunning) return true;
    final s = binding.lifecycleState;
    return s == null || s == AppLifecycleState.resumed;
  }

  if (here()) return;
  final back = Completer<void>();
  void wake() {
    if (!back.isCompleted) back.complete();
  }

  final listener = AppLifecycleListener(onResume: wake);
  final poll = cancelled == null
      ? null
      : Timer.periodic(const Duration(seconds: 1), (_) {
          if (cancelled()) wake();
        });
  logi('[bg-task] App 不在前台,下一张等回到前台再派');
  try {
    if (!here()) await back.future;
  } finally {
    listener.dispose();
    poll?.cancel();
  }
}
