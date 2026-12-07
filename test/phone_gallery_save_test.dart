import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/features/gallery/gallery_state.dart';
import 'package:plana_app/features/gallery/models.dart';
import 'package:plana_app/features/gallery/phone_gallery_save.dart';
import 'package:plana_app/features/gallery/phone_image_date.dart';
import 'package:plana_app/features/gallery/save_settings.dart';
import 'package:plana_app/features/gallery/widgets/gallery_grid_sheet.dart';
import 'package:plana_app/features/gallery/widgets/result_thumb.dart';
import 'package:plana_app/features/gallery/widgets/save_sheet.dart';

ResultImage picture(String id, int minute, {int seed = 7}) => ResultImage(
  id: id,
  width: 64,
  height: 64,
  seed: seed,
  createdAt: DateTime(2026, 9, 21, 13, minute).millisecondsSinceEpoch,
);

// 这里验证手机写入顺序；偏好文件落盘由保存设置自己的测试覆盖。
class _MemorySaveSettings extends SaveSettingsNotifier {
  @override
  Future<SaveSettings> build() async => const SaveSettings();

  @override
  Future<void> patch(SaveSettings Function(SaveSettings) change) async {
    state = AsyncData(change(state.value ?? const SaveSettings()));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const photos = MethodChannel('com.fluttercandies/photo_manager');
  const gal = MethodChannel('gal');
  const codec = MethodChannel('plana/image_codec');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final writes = <Map<dynamic, dynamic>>[];
  final writeBytes = <Uint8List>[];
  final legacyWrites = <Map<dynamic, dynamic>>[];
  final legacyBytes = <Uint8List>[];
  var sdk = '36';
  var sdkQueries = 0;
  Future<void> Function(int)? onWrite;
  Uint8List pixels(SaveFormat format) {
    final image = img.Image(width: 4, height: 4);
    return format == SaveFormat.png
        ? img.encodePng(image)
        : img.encodeJpg(image);
  }

  // widget 测试跑在 FakeAsync 中，交替推进真实磁盘 IO 与微任务队列。
  Future<void> pumpUntil(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 80 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
  }

  setUp(() {
    resetPhoneGallerySaveForTest();
    writes.clear();
    writeBytes.clear();
    legacyWrites.clear();
    legacyBytes.clear();
    sdk = '36';
    sdkQueries = 0;
    onWrite = null;
    messenger.setMockMethodCallHandler(photos, (call) async {
      if (call.method == 'systemVersion') {
        sdkQueries++;
        return sdk;
      }
      expect(call.method, 'saveImageWithPath');
      final args = Map<dynamic, dynamic>.from(call.arguments as Map);
      final path = args['path'] as String;
      writeBytes.add(File(path).readAsBytesSync());
      writes.add(args);
      await onWrite?.call(writes.length);
      return {'id': '${writes.length}', 'type': 1, 'width': 64, 'height': 64};
    });
    messenger.setMockMethodCallHandler(gal, (call) async {
      if (call.method == 'hasAccess' || call.method == 'requestAccess') {
        return true;
      }
      expect(call.method, 'putImage');
      final args = Map<dynamic, dynamic>.from(call.arguments as Map);
      final path = args['path'] as String;
      legacyBytes.add(File(path).readAsBytesSync());
      legacyWrites.add(args);
      return null;
    });
    messenger.setMockMethodCallHandler(codec, null);
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(photos, null);
    messenger.setMockMethodCallHandler(gal, null);
    messenger.setMockMethodCallHandler(codec, null);
  });

  test('按生成时间排序，不改历史顺序；同毫秒按入库序号，未知日期最后', () {
    final input = [
      picture('gen99', 2).withCreatedAt(0),
      picture('gen10', 1),
      picture('gen2', 1),
      picture('gen8', 0),
    ];
    expect(oldestFirstForSave(input).map((e) => e.id), [
      'gen8',
      'gen2',
      'gen10',
      'gen99',
    ]);
    expect(input.map((e) => e.id), ['gen99', 'gen10', 'gen2', 'gen8']);
    final names = oldestFirstForSave(input).map(phoneGalleryImageName).toList();
    expect(names.toList()..sort(), names);
    expect(names.first, startsWith('plana_20260921_130000_000_'));
    expect(names.last, startsWith('plana_unknown_'));
    expect(names.toSet().length, 4); // 同 seed 不撞名。
  });

  for (final format in SaveFormat.values) {
    test('Android $format 通过临时文件路径写入保存时刻、文件名和手机相册并清理临时文件', () async {
      final image = picture('gen1', 0);
      final bytes = pixels(format);
      final before = DateTime.now().millisecondsSinceEpoch;
      await saveProcessedImageToPhone(
        bytes,
        image: image,
        format: format,
        album: '测试排序',
      );
      final savedAt = writes.single['creationDate'] as int;
      expect(savedAt, greaterThanOrEqualTo(before));
      expect(writeBytes.single, withPhoneCaptureDate(bytes, savedAt, format));
      expect(
        writes.single['title'],
        '${phoneGalleryImageName(image)}.${format.name}',
      );
      expect(writes.single['relativePath'], 'Pictures/测试排序/');
      expect(File(writes.single['path'] as String).existsSync(), isFalse);
      expect(legacyWrites, isEmpty);
    });
  }

  test('无生成日期也写保存时刻，默认存到 Pictures', () async {
    await saveProcessedImageToPhone(
      pixels(SaveFormat.png),
      image: picture('gen0', 0).withCreatedAt(0),
      format: SaveFormat.png,
    );
    expect(writes.single['creationDate'], greaterThan(0));
    expect(writes.single['title'], startsWith('plana_unknown_'));
    expect(writes.single['relativePath'], 'Pictures/');
  });

  test('连续保存的拍摄时间严格递增且缓存 SDK 版本查询', () async {
    for (var i = 0; i < 5; i++) {
      await saveProcessedImageToPhone(
        pixels(SaveFormat.png),
        image: picture('gen$i', i),
        format: SaveFormat.png,
      );
    }
    final times = writes.map((w) => w['creationDate'] as int).toList();
    for (var i = 1; i < times.length; i++) {
      expect(times[i], greaterThan(times[i - 1]));
    }
    expect(sdkQueries, 1);
  });

  test('旧 Android 通过临时文件路径走 Gal 写入并清理临时文件', () async {
    sdk = '28';
    final bytes = pixels(SaveFormat.png);
    await saveProcessedImageToPhone(
      bytes,
      image: picture('gen0', 0),
      format: SaveFormat.png,
      album: '相册',
    );
    expect(writes, isEmpty);
    expect(legacyWrites.single['album'], '相册');
    final path = legacyWrites.single['path'] as String;
    expect(path, contains('plana_20260921_130000_000_'));
    expect(path, endsWith('.png'));
    expect(File(path).existsSync(), isFalse);
    expect(legacyBytes.single.length, greaterThan(bytes.length));
  });

  for (final format in SaveFormat.values) {
    test('iOS $format 按带后缀的文件名入库,不落无后缀文件', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final root = Directory.systemTemp.createTempSync('plana_ios_save');
      addTearDown(() {
        try {
          root.deleteSync(recursive: true);
        } catch (_) {}
      });
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => root.path,
      );

      final paths = <String>[];
      final albums = <String?>[];
      messenger.setMockMethodCallHandler(gal, (call) async {
        if (call.method == 'hasAccess' || call.method == 'requestAccess') {
          return true;
        }
        // iOS 走按路径导入那条:Gal 的字节接口会把 name 原样落成
        // originalFilename 且不补扩展名,相册里就成了打不开的文件。
        expect(call.method, 'putImage');
        final args = call.arguments as Map;
        paths.add(args['path'] as String);
        albums.add(args['album'] as String?);
        return null;
      });

      final image = picture('gen1', 0);
      await saveProcessedImageToPhone(
        pixels(format),
        image: image,
        format: format,
        album: '测试排序',
      );

      expect(legacyWrites, isEmpty);
      expect(writes, isEmpty);
      expect(paths.single, endsWith('.${format.name}'));
      expect(
        paths.single.split('/').last,
        '${phoneGalleryImageName(image)}.${format.name}',
      );
      expect(albums.single, '测试排序');
    });
  }

  test('平台写入失败直接报告并清理临时文件，不调用另一管线重复保存', () async {
    onWrite = (_) async => throw PlatformException(code: 'full');
    await expectLater(
      saveProcessedImageToPhone(
        pixels(SaveFormat.png),
        image: picture('gen0', 0),
        format: SaveFormat.png,
      ),
      throwsA(isA<PlatformException>()),
    );
    expect(writes, hasLength(1));
    expect(File(writes.single['path'] as String).existsSync(), isFalse);
    expect(legacyWrites, isEmpty);
  });

  for (final toAlbum in [false, true]) {
    testWidgets('实际多选保存从 13:00 到 13:01，等待每张完成（指定相册 $toAlbum）', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final stores = AppStores.ephemeral();
      final bytes = File('assets/app_icon.png').readAsBytesSync();
      final old = picture('gen0', 0);
      final newer = picture('gen1', 1);
      stores.gallery.initialResults = [
        for (final image in [newer, old])
          ResultImage(
            id: image.id,
            width: 64,
            height: 64,
            seed: image.seed,
            createdAt: image.createdAt,
            bytes: bytes,
          ),
      ];
      await tester.runAsync(
        () => stores.prefs.write(key: 'hint_grid_longpress', value: '1'),
      );
      final container = ProviderContainer(
        overrides: [
          appStoresProvider.overrideWithValue(stores),
          saveSettingsProvider.overrideWith(_MemorySaveSettings.new),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => showGalleryGrid(context),
                  child: const Text('历史'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('历史'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全部相册'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('多选'));
      await tester.pumpAndSettle();
      // 按显示的「新→旧」勾选，保存必须重新按时间排列。
      await tester.tap(find.byType(ResultThumb).first);
      await tester.pump();
      await tester.tap(find.byType(ResultThumb).last);
      await tester.pump();
      final firstDone = Completer<void>();
      onWrite = (number) => number == 1 ? firstDone.future : Future.value();
      if (toAlbum) {
        await tester.tap(find.text('自定义相册'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).last, '测试排序');
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存').last);
      } else {
        await tester.tap(find.text('保存 (2)'));
      }
      await pumpUntil(tester, () => writes.isNotEmpty);
      expect(writes, hasLength(1));
      expect(writes.single['title'], '${phoneGalleryImageName(old)}.png');
      firstDone.complete();
      // 存完会给两张打「已保存」标记、排一次索引写。赶在防抖计时器于假时钟里
      // 触发前换到真实事件循环写掉 —— 假时钟里发起的 IO 永远等不到完成。
      final doneText = toAlbum ? '已保存 2 张到「测试排序」' : '已保存 2 张到相册';
      await pumpUntil(tester, () => find.text(doneText).evaluate().isNotEmpty);
      await tester.runAsync(() async {
        stores.flushNow();
        await stores.gallery.idle;
      });
      await tester.pumpAndSettle();
      expect(writes.map((w) => w['title']), [
        '${phoneGalleryImageName(old)}.png',
        '${phoneGalleryImageName(newer)}.png',
      ]);
      expect(
        writes.last['creationDate'] as int,
        greaterThan(writes.first['creationDate'] as int),
      );
      expect(
        writes.map((w) => w['relativePath']),
        everyElement(toAlbum ? 'Pictures/测试排序/' : 'Pictures/'),
      );
      expect(find.text(doneText), findsOneWidget);
      expect(
        container.read(galleryProvider).results.every((r) => r.saved),
        isTrue,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        stores.flushNow();
        await stores.gallery.idle;
      });
    });
  }

  testWidgets('长按保存面板使用同样的保存时刻和文件名', (tester) async {
    final stores = AppStores.ephemeral();
    final container = ProviderContainer(
      overrides: [appStoresProvider.overrideWithValue(stores)],
    );
    addTearDown(container.dispose);
    final image = picture('gen2', 1);
    final bytes = File('assets/app_icon.png').readAsBytesSync();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () =>
                    showSaveSheet(context, bytes: bytes, image: image),
                child: const Text('设置'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('${phoneGalleryImageName(image)}.png'), findsOneWidget);
    await tester.tap(find.text('单次保存'));
    await pumpUntil(
      tester,
      () => writes.isNotEmpty && find.text('单次保存').evaluate().isEmpty,
    );
    await tester.pumpAndSettle();
    expect(
      writeBytes.single,
      withPhoneCaptureDate(
        bytes,
        writes.single['creationDate'] as int,
        SaveFormat.png,
      ),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('长按保存面板 JPG 预估结果由单次保存直接复用，不重复编码', (tester) async {
    var nativeEncodeCalls = 0;
    final sampleJpg = pixels(SaveFormat.jpg);
    messenger.setMockMethodCallHandler(codec, (call) async {
      expect(call.method, 'encodeJpg');
      nativeEncodeCalls++;
      File(call.arguments['outputPath'] as String).writeAsBytesSync(sampleJpg);
      return null;
    });

    final stores = AppStores.ephemeral();
    final container = ProviderContainer(
      overrides: [appStoresProvider.overrideWithValue(stores)],
    );
    addTearDown(container.dispose);
    final image = picture('gen3', 1);
    final bytes = File('assets/app_icon.png').readAsBytesSync();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () =>
                    showSaveSheet(context, bytes: bytes, image: image),
                child: const Text('设置'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('JPG 有损'));
    await tester.pump(const Duration(milliseconds: 300));
    await pumpUntil(
      tester,
      () =>
          nativeEncodeCalls == 1 &&
          find.textContaining('计算中').evaluate().isEmpty,
    );
    expect(nativeEncodeCalls, 1);

    await tester.tap(find.text('单次保存'));
    await pumpUntil(
      tester,
      () => writes.isNotEmpty && find.text('单次保存').evaluate().isEmpty,
    );
    await tester.pumpAndSettle();
    expect(nativeEncodeCalls, 1);
    expect(writes, hasLength(1));
    expect(writes.single['title'], '${phoneGalleryImageName(image)}.jpg');
    expect(tester.takeException(), isNull);
  });
}
