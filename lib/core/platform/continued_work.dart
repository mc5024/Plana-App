import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../l10n/l10n.dart';
import '../util/log.dart';
import 'platform_support.dart';

/// 一项活此刻的进度:[fraction] 0–1;[detail] 是系统进度条的副标题(「第 3/10 张」)。
typedef ContinuedProgress = ({double fraction, String detail});

/// 用户点了开始的一串活(循环出图、队列、AI 连出、本地超分),切到后台也接着跑完。
///
/// **iOS 26 起**走系统的持续处理任务(BGContinuedProcessingTask,原生侧见
/// tool/ios/SceneDelegate.swift 的 `ContinuedProcessing`):活开跑时在前台提交一条,
/// 系统就让进程在后台继续跑,并在锁屏 / 灵动岛上用一条实时活动显示标题、副标题和
/// 进度,用户随时可以在那里停。这条任务只是「担保」,活本身照常在 Dart 里跑:
/// 担保在的时候 [keepsRunning] 为 true,[untilForeground] 就不再拦着派新单。
///
/// **旧系统 / 系统不给**(排不上、重签改了包名)时什么都不做,退回原来的办法:
/// 在跑的那张有收尾时间([BackgroundTask]),下一张等回到前台再派。
///
/// 几样活同时在跑时合成**一条**系统任务:用户看到的是一根总进度条,停一次全停。
/// 每样活各拿一张 [ContinuedLease],跑完 [ContinuedLease.end] 交回;最后一张交回后
/// 再留 [_lingerFor] 把完成态亮一下 —— 也给接力留个口子(循环收尾时放行排队任务,
/// 这时多半已经在后台,提交不了新的,沿用这一条正好)。
///
/// 进度是拉取式的:有担保时每 [_tickEvery] 问一遍各张租约、合起来推给系统。系统按进度
/// 判断活卡没卡住,长时间不动的会被收回,所以出图的逐步进度也算进去。
///
/// 非 iOS 平台全部 no-op:安卓有前台服务(见 LiveProgress)。
class ContinuedWork {
  ContinuedWork._(this._host);

  static ContinuedWork _instance = ContinuedWork._(_ChannelHost());
  static ContinuedWork get instance => _instance;

  /// 测试里换成接着假原生侧的实例;传 null 还原。
  @visibleForTesting
  static set debugInstance(ContinuedWork? w) =>
      _instance = w ?? ContinuedWork._(_ChannelHost());

  @visibleForTesting
  static ContinuedWork debugCreate(ContinuedHost host) => ContinuedWork._(host);

  static const _tickEvery = Duration(seconds: 1);
  static const _lingerFor = Duration(milliseconds: 1500);

  /// 张数不定(无限循环)时的进度:跑得越多越接近满格,但永远不满 ——
  /// 10 张一半,30 张 3/4。真满格只在停下时给。
  static double unbounded(double done) => done <= 0 ? 0 : done / (done + 10);

  final ContinuedHost _host;

  /// 这一轮的全部租约(交回了的也留着,按满格算,总进度才不会往回退)。
  final _leases = <ContinuedLease>[];
  int? _task;
  var _starting = false;

  /// 这一轮系统叫停过:同一轮里不再重新提交(用户刚在系统界面点了停止)。
  var _expired = false;
  var _ok = true;
  String? _doneTitle;
  String _doneDetail = '';
  Timer? _tick;
  Timer? _linger;
  AppLifecycleListener? _life;
  Future<bool>? _supported;
  ({int completed, int total, String title, String subtitle})? _pushed;

  /// 系统正在担保:切到后台也能接着派新单。
  bool get keepsRunning => _task != null;

  /// 这台设备能不能后台接着跑(iOS 26+ 且 Info.plist 登记了标识符)。
  Future<bool> supported() {
    if (!_host.available) return Future.value(false);
    return _supported ??= _host.supported().catchError((Object _) => false);
  }

  /// 开始一项活。[title] 是系统进度条的主行(「循环出图」);[progress] 随时报
  /// 这项活走到哪了;[onCancel] 在用户从系统界面停下(或系统收回)时调,
  /// 各自按自己的语义收手 —— 循环跑完手上这张就停,超分当场取消。
  ContinuedLease begin({
    required String title,
    required ContinuedProgress Function() progress,
    VoidCallback? onCancel,
  }) {
    final lease = ContinuedLease._(this, title, progress, onCancel);
    if (!_host.available) {
      lease._ended = true; // 非 iOS:一张空租约,交不交回都无所谓
      return lease;
    }
    _linger?.cancel();
    _linger = null;
    _leases.add(lease);
    _listenLifecycle();
    if (_task != null) {
      _push();
    } else {
      unawaited(_submit());
    }
    return lease;
  }

  bool get _foreground {
    final s = WidgetsBinding.instance.lifecycleState;
    return s == null || s == AppLifecycleState.resumed;
  }

  Iterable<ContinuedLease> get _active => _leases.where((l) => !l._ended);

  /// 后台起的活(比如 AI 回复落地后自动开始的连出)提交不了,回到前台时补一条:
  /// 活还是用户刚才那件,只是开头没赶上前台。
  void _listenLifecycle() {
    if (_life != null) return;
    _life = AppLifecycleListener(
      onResume: () {
        if (_task == null && _active.isNotEmpty) unawaited(_submit());
      },
    );
  }

  Future<void> _submit() async {
    if (_task != null || _starting || _expired || !_foreground) return;
    final s = _snapshot();
    if (s == null) return;
    _starting = true;
    int? id;
    try {
      id = await _host.begin(s.title, s.subtitle);
    } catch (e) {
      logd('[continued] 提交失败: $e');
    } finally {
      _starting = false;
    }
    if (id == null) {
      logi('[continued] 系统没给持续处理,在跑的照旧收尾、下一张等回到前台');
      return;
    }
    if (_active.isEmpty) {
      // 等系统回话这会儿活已经全跑完了
      _host.end(id, success: _ok);
      return;
    }
    logi('[continued] 系统接手:切到后台也接着跑');
    _task = id;
    _pushed = null;
    _push();
    _tick?.cancel();
    _tick = Timer.periodic(_tickEvery, (_) => _push());
  }

  /// 各张租约合成一根进度条。总量按张数算(每张 1000 份),交回了的按满格。
  ({int completed, int total, String title, String subtitle})? _snapshot() {
    if (_leases.isEmpty) return null;
    final active = _active.toList();
    var sum = 0.0;
    final details = <(String, String)>[];
    for (final l in _leases) {
      if (l._ended) {
        sum += 1;
        continue;
      }
      final p = l._read();
      sum += p.fraction.isFinite ? p.fraction.clamp(0.0, 1.0) : 0.0;
      details.add((l.title, p.detail));
    }
    final total = _leases.length * 1000;
    final l = l10nNow;
    return (
      total: total,
      completed: active.isEmpty ? total : (sum * 1000).round().clamp(0, total),
      title: switch (active.length) {
        0 => _doneTitle ?? l.bgWorkDone,
        1 => active.first.title,
        final n => l.bgTasksRunning(n),
      },
      subtitle: switch (details.length) {
        0 => _doneDetail,
        1 => details.first.$2,
        _ => details.map((d) => '${d.$1} ${d.$2}'.trim()).join(' · '),
      },
    );
  }

  void _push() {
    final id = _task;
    if (id == null) return;
    final s = _snapshot();
    if (s == null || s == _pushed) return;
    _pushed = s;
    _host.update(
      id,
      completed: s.completed,
      total: s.total,
      title: s.title,
      subtitle: s.subtitle,
    );
  }

  void _ended(
    ContinuedLease lease,
    bool success,
    String? title,
    String? detail,
  ) {
    _ok &= success;
    if (_active.isNotEmpty) {
      _push();
      return;
    }
    _doneTitle = title ?? lease.title;
    _doneDetail = detail ?? '';
    if (_task == null) {
      _reset();
      return;
    }
    _push(); // 满格 + 完成态
    _linger?.cancel();
    _linger = Timer(_lingerFor, _complete);
  }

  void _complete() {
    final id = _task;
    if (id != null) _host.end(id, success: _ok);
    _reset();
  }

  /// 系统叫停了这条任务(原生侧已经交还)。在前台时什么都不用停 —— 人就在眼前,
  /// 活照常跑,只是切走之后又回到「下一张等回前台」;在后台时多半是用户在系统界面
  /// 点了停止,各项活各自收手。
  void _onExpired(int id) {
    if (id != _task) return;
    _task = null;
    _tick?.cancel();
    _tick = null;
    _expired = true;
    if (_active.isEmpty) {
      _reset();
      return;
    }
    if (_foreground) {
      logi('[continued] 系统收回了持续处理(应用在前台,活照常跑)');
      return;
    }
    logi('[continued] 系统界面里停下了,通知各项活收手');
    for (final l in _active.toList()) {
      try {
        l._onCancel?.call();
      } catch (e) {
        logd('[continued] 收手出错: $e');
      }
    }
  }

  void _reset() {
    _tick?.cancel();
    _tick = null;
    _linger?.cancel();
    _linger = null;
    _task = null;
    _leases.clear();
    _ok = true;
    _expired = false;
    _doneTitle = null;
    _doneDetail = '';
    _pushed = null;
  }
}

/// 一项活在 [ContinuedWork] 里的那一份。跑完(成功、失败、被停)都要 [end]。
class ContinuedLease {
  ContinuedLease._(this._owner, this.title, this._progress, this._onCancel);

  final ContinuedWork _owner;

  /// 系统进度条的主行。
  final String title;
  final ContinuedProgress Function() _progress;
  final VoidCallback? _onCancel;
  var _ended = false;

  ContinuedProgress _read() {
    try {
      return _progress();
    } catch (e) {
      logd('[continued] 读进度出错: $e');
      return (fraction: 0, detail: '');
    }
  }

  /// 交回。最后一张交回时系统进度条换成 [title] / [detail](默认是这项活的标题),
  /// 亮一下完成态再收起。[success] 为 false(出错停下)时系统那边记为没做完。
  /// 可重复调用。
  void end({bool success = true, String? title, String? detail}) {
    if (_ended) return;
    _ended = true;
    _owner._ended(this, success, title, detail);
  }
}

/// 原生侧。测试里换成假的。
@visibleForTesting
abstract interface class ContinuedHost {
  /// 平台上有没有这条桥(只有 iOS 有)。
  bool get available;

  Future<bool> supported();

  /// 提交一条持续处理任务,返回编号;系统不给返回 null。
  Future<int?> begin(String title, String subtitle);

  void update(
    int id, {
    required int completed,
    required int total,
    required String title,
    required String subtitle,
  });

  void end(int id, {required bool success});
}

class _ChannelHost implements ContinuedHost {
  static const _ch = MethodChannel('plana/background_task');
  var _listening = false;

  @override
  bool get available => isIOSPlatform;

  void _listen() {
    if (_listening) return;
    _listening = true;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'continuedExpired') {
        final id = call.arguments;
        if (id is int) ContinuedWork.instance._onExpired(id);
      }
    });
  }

  @override
  Future<bool> supported() async {
    try {
      return await _ch.invokeMethod<bool>('continuedSupported') ?? false;
    } catch (_) {
      return false; // 原生桥没接上(旧包)= 不支持
    }
  }

  @override
  Future<int?> begin(String title, String subtitle) async {
    _listen();
    try {
      return await _ch.invokeMethod<int>('continuedBegin', {
        'title': title,
        'subtitle': subtitle,
      });
    } catch (e) {
      logd('[continued] 原生桥不可用: $e');
      return null;
    }
  }

  @override
  void update(
    int id, {
    required int completed,
    required int total,
    required String title,
    required String subtitle,
  }) => _quiet('continuedUpdate', {
    'id': id,
    'completed': completed,
    'total': total,
    'title': title,
    'subtitle': subtitle,
  });

  @override
  void end(int id, {required bool success}) =>
      _quiet('continuedEnd', {'id': id, 'success': success});

  void _quiet(String method, Object args) {
    unawaited(_ch.invokeMethod<void>(method, args).catchError((Object _) {}));
  }
}

/// 测试用:把系统叫停直接打进来,不经原生桥。
@visibleForTesting
void debugContinuedExpired(ContinuedWork work, int id) => work._onExpired(id);
