// 持续处理(iOS 26 BGContinuedProcessingTask):几样活合成一条系统任务、进度不倒退、
// 接力沿用、系统叫停时按前后台决定收不收手、系统不给时什么都不做。
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/platform/background_task.dart';
import 'package:plana_app/core/platform/continued_work.dart';

typedef _Update = ({
  int id,
  int completed,
  int total,
  String title,
  String subtitle,
});

class _FakeHost implements ContinuedHost {
  _FakeHost({this.grant = true});

  bool grant;
  final begins = <String>[];
  final updates = <_Update>[];
  final ends = <({int id, bool success})>[];
  var _seq = 0;

  _Update get last => updates.last;

  @override
  bool get available => true;

  @override
  Future<bool> supported() async => grant;

  @override
  Future<int?> begin(String title, String subtitle) async {
    begins.add(title);
    return grant ? ++_seq : null;
  }

  @override
  void update(
    int id, {
    required int completed,
    required int total,
    required String title,
    required String subtitle,
  }) => updates.add((
    id: id,
    completed: completed,
    total: total,
    title: title,
    subtitle: subtitle,
  ));

  @override
  void end(int id, {required bool success}) =>
      ends.add((id: id, success: success));
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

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

  setUp(
    () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
  );
  tearDown(() {
    ContinuedWork.debugInstance = null;
    debugDefaultTargetPlatformOverride = null;
    if (binding.lifecycleState != AppLifecycleState.resumed) goForeground();
  });

  testWidgets('一项活:提交一条,进度跟着走,交回后亮完成态再结束', (tester) async {
    final host = _FakeHost();
    final work = ContinuedWork.debugCreate(host);
    var f = 0.0;
    final lease = work.begin(
      title: '循环出图',
      progress: () => (fraction: f, detail: '第 1/4 张'),
    );
    await tester.pump();
    expect(host.begins, ['循环出图']);
    expect(work.keepsRunning, isTrue);
    expect(host.last.title, '循环出图');
    expect(host.last.subtitle, '第 1/4 张');
    expect((host.last.completed, host.last.total), (0, 1000));

    f = 0.5;
    await tester.pump(const Duration(seconds: 1));
    expect(host.last.completed, 500);

    lease.end(title: '循环完成', detail: '已出 4 张');
    expect(host.last.completed, host.last.total);
    expect(host.last.title, '循环完成');
    expect(host.last.subtitle, '已出 4 张');
    expect(host.ends, isEmpty, reason: '完成态先亮一下');

    await tester.pump(const Duration(seconds: 2));
    expect(host.ends, [(id: 1, success: true)]);
    expect(work.keepsRunning, isFalse);
  });

  testWidgets('两样活合成一条;先完的那样按满格,进度不往回退', (tester) async {
    final host = _FakeHost();
    final work = ContinuedWork.debugCreate(host);
    var a = 0.5, b = 0.0;
    final loop = work.begin(
      title: '循环出图',
      progress: () => (fraction: a, detail: '第 2/4 张'),
    );
    await tester.pump();
    final up = work.begin(
      title: '超分',
      progress: () => (fraction: b, detail: '已完成 0%'),
    );
    expect(host.begins, hasLength(1), reason: '只要一条系统任务');
    expect(host.last.title, '2 项任务进行中');
    expect(host.last.subtitle, '循环出图 第 2/4 张 · 超分 已完成 0%');
    expect((host.last.completed, host.last.total), (500, 2000));

    b = 0.9;
    up.end();
    expect(host.last.title, '循环出图');
    expect(host.last.completed, 1500, reason: '交回的那样按满格算');

    a = 1;
    loop.end(success: false);
    await tester.pump(const Duration(seconds: 2));
    expect(host.ends, [(id: 1, success: false)]);
  });

  testWidgets('交回后紧接着来的活沿用同一条(循环收尾放行队列)', (tester) async {
    final host = _FakeHost();
    final work = ContinuedWork.debugCreate(host);
    work.begin(title: '循环出图', progress: () => (fraction: 1, detail: '')).end();
    await tester.pump();
    // 循环那条在提交路上就收完了:提交回来时直接交还
    expect(host.ends, [(id: 1, success: true)]);

    final loop = work.begin(
      title: '循环出图',
      progress: () => (fraction: 0, detail: ''),
    );
    await tester.pump();
    loop.end();
    await tester.pump(const Duration(milliseconds: 500));
    goBackground(); // 放行队列时已经在后台,提交不了新的
    final queue = work.begin(
      title: '生成队列',
      progress: () => (fraction: 0, detail: '第 1/3 张'),
    );
    await tester.pump(const Duration(seconds: 3));
    expect(host.begins, hasLength(2));
    expect(host.ends, hasLength(1), reason: '第二条还在替队列担保');
    expect(work.keepsRunning, isTrue);
    expect(host.last.title, '生成队列');

    queue.end();
    await tester.pump(const Duration(seconds: 2));
    expect(host.ends.last, (id: 2, success: true));
  });

  testWidgets('系统不给:不担保,交回时也不碰原生', (tester) async {
    final host = _FakeHost(grant: false);
    final work = ContinuedWork.debugCreate(host);
    final lease = work.begin(
      title: '循环出图',
      progress: () => (fraction: 0, detail: ''),
    );
    await tester.pump();
    expect(work.keepsRunning, isFalse);
    expect(await work.supported(), isFalse);
    lease.end();
    await tester.pump(const Duration(seconds: 2));
    expect(host.updates, isEmpty);
    expect(host.ends, isEmpty);
  });

  testWidgets('后台时系统叫停:各项活收手;同一轮不再重新提交', (tester) async {
    final host = _FakeHost();
    final work = ContinuedWork.debugCreate(host);
    var stopped = 0;
    final lease = work.begin(
      title: '循环出图',
      progress: () => (fraction: 0.3, detail: ''),
      onCancel: () => stopped++,
    );
    await tester.pump();
    goBackground();
    debugContinuedExpired(work, 1);
    expect(stopped, 1);
    expect(work.keepsRunning, isFalse);

    goForeground();
    await tester.pump();
    expect(host.begins, hasLength(1), reason: '用户刚点了停止,别又挂上去');

    lease.end();
    await tester.pump(const Duration(seconds: 2));
    expect(host.ends, isEmpty, reason: '原生侧叫停时已经交还');
  });

  testWidgets('前台时系统收回:活照常跑,不叫停', (tester) async {
    final host = _FakeHost();
    final work = ContinuedWork.debugCreate(host);
    var stopped = 0;
    work.begin(
      title: '超分',
      progress: () => (fraction: 0.3, detail: ''),
      onCancel: () => stopped++,
    );
    await tester.pump();
    debugContinuedExpired(work, 1);
    expect(stopped, 0);
    expect(work.keepsRunning, isFalse);
  });

  testWidgets('后台起的活先不提交,回到前台补一条', (tester) async {
    final host = _FakeHost();
    final work = ContinuedWork.debugCreate(host);
    goBackground();
    final lease = work.begin(
      title: 'AI 助手连续出图',
      progress: () => (fraction: 0, detail: '第 1/6 张'),
    );
    await tester.pump();
    expect(host.begins, isEmpty);

    goForeground();
    await tester.pump();
    expect(host.begins, ['AI 助手连续出图']);
    expect(work.keepsRunning, isTrue);
    lease.end();
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('无限循环的进度越跑越满但不满格', (tester) async {
    expect(ContinuedWork.unbounded(0), 0);
    expect(ContinuedWork.unbounded(10), 0.5);
    expect(ContinuedWork.unbounded(30), 0.75);
    expect(ContinuedWork.unbounded(1000), lessThan(1));
  });

  testWidgets('担保在时,后台也放行下一张', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final host = _FakeHost();
    final work = ContinuedWork.debugCreate(host);
    ContinuedWork.debugInstance = work;
    final lease = work.begin(
      title: '循环出图',
      progress: () => (fraction: 0, detail: ''),
    );
    await tester.pump();
    goBackground();
    var passed = false;
    final wait = untilForeground().then((_) => passed = true);
    await tester.pump();
    expect(passed, isTrue);
    await wait;

    lease.end();
    await tester.pump(const Duration(seconds: 2));
    expect(work.keepsRunning, isFalse);
    passed = false;
    final next = untilForeground().then((_) => passed = true);
    await tester.pump();
    expect(passed, isFalse, reason: '担保没了,回到老规矩');
    goForeground();
    await tester.pump();
    await next;
    expect(passed, isTrue);
    debugDefaultTargetPlatformOverride = null;
  });
}
