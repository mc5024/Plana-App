// iOS 后台收尾:申请 / 交还要成对,循环 / 队列在后台时不派新单。
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/platform/background_task.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plana/background_task');

  late List<MethodCall> calls;
  setUp(() {
    calls = [];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (c) async {
      calls.add(c);
      return c.method == 'begin' ? 7 : null;
    });
    addTearDown(
      () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
  });

  /// 引擎切前后台时会补齐中间态,测试里得一级一级走。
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
    debugDefaultTargetPlatformOverride = null;
    if (binding.lifecycleState != AppLifecycleState.resumed) goForeground();
  });

  test('iOS:run 前申请、跑完交还同一个编号', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final v = await BackgroundTask.run('generate', () async => 42);
    await pumpEventQueue();

    expect(v, 42);
    expect(calls.map((c) => c.method), ['begin', 'end']);
    expect(calls.first.arguments, 'generate');
    expect(calls.last.arguments, 7);
  });

  test('出错也交还;重复 end 只交一次', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final t = BackgroundTask.begin('x');
    t
      ..end()
      ..end();
    await expectLater(
      BackgroundTask.run<void>('y', () async => throw StateError('boom')),
      throwsStateError,
    );
    await pumpEventQueue();

    expect(calls.map((c) => c.method), ['begin', 'begin', 'end', 'end']);
  });

  test('非 iOS 平台不碰通道', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await BackgroundTask.run('generate', () async {});
    await untilForeground();
    await pumpEventQueue();

    expect(calls, isEmpty);
  });

  test('原生桥没接上:静默放过', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    expect(await BackgroundTask.run('generate', () async => 1), 1);
  });

  test('iOS 在后台:等回到前台才放行', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    goBackground();
    var passed = false;
    final wait = untilForeground().then((_) => passed = true);
    await pumpEventQueue();
    expect(passed, isFalse);

    goForeground();
    await wait;
    expect(passed, isTrue);
  });

  test('iOS 在后台时用户点了停止:不再等', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    goBackground();
    var stop = false;
    final wait = untilForeground(cancelled: () => stop);
    stop = true;
    await wait.timeout(const Duration(seconds: 3));
  });
}
