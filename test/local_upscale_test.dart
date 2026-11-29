// 本地超分(Core ML)的 Dart 侧:选模型 / 倍率的规则、和原生桥的传话、
// 模型按需下载(校验、解压、去重、取消)。
//
// 原生那半(分块推理)在 tool/ios/SceneDelegate.swift,这里用 mock channel 顶替;
// 下载用假的 http 客户端 + 临时目录,不碰网络。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:plana_app/core/net/gen_abort.dart';
import 'package:plana_app/features/gallery/upscale_local.dart';
import 'package:plana_app/features/gallery/upscale_model_store.dart';

const _channel = MethodChannel('plana/upscale');

Directory _tempRoot() {
  final root = Directory.systemTemp.createTempSync('plana_upscale_models');
  addTearDown(() {
    try {
      root.deleteSync(recursive: true);
    } catch (_) {}
  });
  return root;
}

/// 一个最小的「`.mlpackage` 目录打的 zip」。[extra] 可塞额外条目(比如恶意路径)。
Uint8List _zip(String id, {Map<String, String> extra = const {}}) {
  final a = Archive()
    ..addFile(
      ArchiveFile.bytes('$id.mlpackage/Manifest.json', utf8.encode('{}')),
    )
    ..addFile(
      ArchiveFile.bytes(
        '$id.mlpackage/Data/com.apple.CoreML/weights/weight.bin',
        List.filled(64, 7),
      ),
    );
  for (final e in extra.entries) {
    a.addFile(ArchiveFile.bytes(e.key, utf8.encode(e.value)));
  }
  return ZipEncoder().encodeBytes(a);
}

UpscaleModelFile _fileFor(String id, Uint8List zip, {String? sha}) =>
    UpscaleModelFile(
      id: id,
      bytes: zip.length,
      sha256: sha ?? sha256.convert(zip).toString(),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('选模型与倍率', () {
    test('每家每档用哪个模型包', () {
      String id(LocalUpscaleModel m, int s) => m.fileFor(s).id;
      expect(id(LocalUpscaleModel.waifu2x, 2), 'waifu2x_cunet_2x');
      expect(id(LocalUpscaleModel.waifu2x, 4), 'waifu2x_cunet_2x'); // 连跑两遍
      expect(id(LocalUpscaleModel.realcugan, 2), 'realcugan_2x');
      expect(id(LocalUpscaleModel.realcugan, 4), 'realcugan_4x');
      expect(id(LocalUpscaleModel.realesrgan, 2), 'realesrgan_anime_4x'); // 4× 再缩
      expect(id(LocalUpscaleModel.realesrgan, 4), 'realesrgan_anime_4x');
    });

    test('不是一遍直出的档才有说明', () {
      expect(LocalUpscaleModel.waifu2x.note(2), isNull);
      expect(LocalUpscaleModel.waifu2x.note(4), isNotNull);
      expect(LocalUpscaleModel.realcugan.note(2), isNull);
      expect(LocalUpscaleModel.realcugan.note(4), isNull);
      expect(LocalUpscaleModel.realesrgan.note(2), isNotNull);
      expect(LocalUpscaleModel.realesrgan.note(4), isNull);
    });

    test('模型表:id 与文件名一致、哈希是 64 位十六进制', () {
      for (final e in kUpscaleModelFiles.entries) {
        expect(e.value.id, e.key);
        expect(e.value.sha256, matches(RegExp(r'^[0-9a-f]{64}$')));
        expect(e.value.version, e.value.sha256.substring(0, 8));
        expect(e.value.url, endsWith('/${e.key}.mlpackage.zip'));
        expect(e.value.bytes, greaterThan(0));
      }
    });

    test('结果尺寸上限:总像素与单边', () {
      expect(localUpscaleTargetSize(832, 1216, 4), (w: 3328, h: 4864));
      expect(localUpscaleFits(1024, 1536, 4), isTrue); // 25MP
      expect(localUpscaleFits(1536, 2048, 4), isFalse); // 50MP
      expect(localUpscaleFits(1536, 2048, 2), isTrue);
      expect(localUpscaleFits(8200, 100, 2), isFalse); // 单边 16400
      expect(localUpscaleFits(0, 100, 2), isFalse);
    });
  });

  group('原生桥', () {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

    /// 原生往 Dart 推一条进度。
    Future<void> push(Map<String, Object?> args) {
      final done = Completer<void>();
      messenger.handlePlatformMessage(
        _channel.name,
        _channel.codec.encodeMethodCall(MethodCall('progress', args)),
        (_) => done.complete(),
      );
      return done.future;
    }

    test('传参、按 id 分发进度、取回结果', () async {
      MethodCall? run;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method != 'run') return null;
        run = call;
        final id = (call.arguments as Map)['id'];
        await push({'id': 'not-mine', 'done': 9, 'total': 9});
        await push({'id': id, 'done': 1, 'total': 4});
        await push({
          'id': id,
          'done': 4,
          'total': 4,
          'preview': Uint8List.fromList([1, 2, 3]),
        });
        return {
          'png': Uint8List.fromList([9, 9]),
          'width': 1664,
          'height': 2432,
        };
      });
      final seen = <(int, int, int?)>[];
      final r = await upscaleLocal(
        Uint8List.fromList([0]),
        model: LocalUpscaleModel.realcugan,
        scale: 4,
        modelPath: '/models/realcugan_4x.mlpackage',
        onProgress: (d, t, p) => seen.add((d, t, p?.length)),
      );
      expect(r.width, 1664);
      expect(r.height, 2432);
      expect(r.png, [9, 9]);
      expect(seen, [(1, 4, null), (4, 4, 3)]); // 别人的进度不串进来
      final a = (run!.arguments as Map).cast<String, Object?>();
      expect(a['model'], 'realcugan_4x');
      expect(a['version'], kUpscaleModelFiles['realcugan_4x']!.version);
      expect(a['path'], '/models/realcugan_4x.mlpackage');
      expect(a['scale'], 4);
      expect(a['previewMax'], 1600);
    });

    test('取消:发 cancel 给原生,原生回 cancelled → LocalUpscaleCancelled', () async {
      final abort = GenAbort();
      final release = Completer<void>();
      String? cancelled;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        switch (call.method) {
          case 'cancel':
            cancelled = call.arguments as String;
            release.complete();
            return null;
          case 'run':
            await release.future;
            throw PlatformException(code: 'cancelled');
        }
        return null;
      });
      final f = upscaleLocal(
        Uint8List.fromList([0]),
        model: LocalUpscaleModel.waifu2x,
        scale: 2,
        modelPath: '/m',
        abort: abort,
      );
      await Future<void>.delayed(Duration.zero);
      abort.abort();
      await expectLater(f, throwsA(isA<LocalUpscaleCancelled>()));
      expect(cancelled, startsWith('up'));
    });

    test('原生报错带消息往上抛;空结果也算失败', () async {
      messenger.setMockMethodCallHandler(_channel, (call) async {
        throw PlatformException(code: 'coreml', message: '模型载入失败');
      });
      await expectLater(
        upscaleLocal(
          Uint8List(1),
          model: LocalUpscaleModel.waifu2x,
          scale: 2,
          modelPath: '/m',
        ),
        throwsA(
          isA<Exception>().having((e) => '$e', 'message', contains('模型载入失败')),
        ),
      );
      messenger.setMockMethodCallHandler(_channel, (call) async => {});
      await expectLater(
        upscaleLocal(
          Uint8List(1),
          model: LocalUpscaleModel.waifu2x,
          scale: 2,
          modelPath: '/m',
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('模型按需下载', () {
    test('下载 → 校验 → 解压到位;再要时不重下', () async {
      final root = _tempRoot();
      final zip = _zip('m1');
      final f = _fileFor('m1', zip);
      var hits = 0;
      final progress = <int>[];
      final store = UpscaleModelStore(
        root: () async => root,
        client: () => MockClient((req) async {
          hits++;
          expect(req.url.toString(), f.url);
          return http.Response.bytes(zip, 200);
        }),
      );
      expect(await store.installedPath(f), isNull);
      final p = await store.ensure(f, onProgress: (got, _) => progress.add(got));
      expect(p, '${root.path}/m1-${f.version}/m1.mlpackage');
      expect(File('$p/Manifest.json').existsSync(), isTrue);
      expect(
        File('$p/Data/com.apple.CoreML/weights/weight.bin').lengthSync(),
        64,
      );
      expect(progress.last, zip.length);
      expect(await store.ensure(f), p);
      expect(hits, 1);
      // 没有残留的临时目录
      expect(
        root.listSync().map((e) => e.path.split('/').last),
        ['m1-${f.version}'],
      );
    });

    test('哈希对不上:报损坏,什么都不留', () async {
      final root = _tempRoot();
      final zip = _zip('m2');
      final f = _fileFor('m2', zip, sha: 'f' * 64);
      final store = UpscaleModelStore(
        root: () async => root,
        client: () => MockClient((_) async => http.Response.bytes(zip, 200)),
      );
      await expectLater(
        store.ensure(f),
        throwsA(isA<UpscaleModelDownloadException>()),
      );
      expect(await store.installedPath(f), isNull);
      expect(root.listSync(), isEmpty);
    });

    test('zip 里带 .. 的条目一律拒绝(按损坏处理)', () async {
      final root = _tempRoot();
      final zip = _zip('m3', extra: {'../escape.txt': 'x'});
      final f = _fileFor('m3', zip);
      final store = UpscaleModelStore(
        root: () async => root,
        client: () => MockClient((_) async => http.Response.bytes(zip, 200)),
      );
      await expectLater(
        store.ensure(f),
        throwsA(isA<UpscaleModelDownloadException>()),
      );
      expect(File('${root.parent.path}/escape.txt').existsSync(), isFalse);
      expect(await store.installedPath(f), isNull);
    });

    test('HTTP 非 200 → 可读的错误', () async {
      final root = _tempRoot();
      final zip = _zip('m4');
      final store = UpscaleModelStore(
        root: () async => root,
        client: () => MockClient((_) async => http.Response('nope', 404)),
      );
      await expectLater(
        store.ensure(_fileFor('m4', zip)),
        throwsA(
          isA<UpscaleModelDownloadException>().having(
            (e) => e.message,
            'message',
            contains('404'),
          ),
        ),
      );
    });

    test('换代:装好新版顺手删掉同 id 的旧版目录', () async {
      final root = _tempRoot();
      Directory('${root.path}/m5-deadbeef/m5.mlpackage').createSync(
        recursive: true,
      );
      Directory('${root.path}/m55-keepthis').createSync(); // 别的模型,别误删
      final zip = _zip('m5');
      final f = _fileFor('m5', zip);
      final store = UpscaleModelStore(
        root: () async => root,
        client: () => MockClient((_) async => http.Response.bytes(zip, 200)),
      );
      await store.ensure(f);
      final names = root.listSync().map((e) => e.path.split('/').last).toSet();
      expect(names, {'m5-${f.version}', 'm55-keepthis'});
    });

    test('两条任务同时要:只下一份;一条取消不影响另一条', () async {
      final root = _tempRoot();
      final zip = _zip('m6');
      final f = _fileFor('m6', zip);
      final gate = Completer<void>();
      var hits = 0;
      final store = UpscaleModelStore(
        root: () async => root,
        client: () => MockClient.streaming((req, _) async {
          hits++;
          await gate.future;
          return http.StreamedResponse(Stream.value(zip), 200);
        }),
      );
      final abortA = GenAbort();
      final a = store.ensure(f, abort: abortA);
      final b = store.ensure(f);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      abortA.abort();
      await expectLater(a, throwsA(isA<UpscaleModelDownloadCancelled>()));
      gate.complete();
      expect(await b, endsWith('m6.mlpackage'));
      expect(hits, 1);
    });

    test('清空:整个模型目录删掉', () async {
      final root = _tempRoot();
      final zip = _zip('m7');
      final f = _fileFor('m7', zip);
      final store = UpscaleModelStore(
        root: () async => root,
        client: () => MockClient((_) async => http.Response.bytes(zip, 200)),
      );
      await store.ensure(f);
      await store.clear();
      expect(root.existsSync(), isFalse);
      expect(await store.installedPath(f), isNull);
    });
  });
}
