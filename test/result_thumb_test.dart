import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/features/gallery/models.dart';
import 'package:plana_app/features/gallery/widgets/result_thumb.dart';

void main() {
  Future<Image> pumpThumb(WidgetTester tester, {required BoxFit fit}) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appStoresProvider.overrideWithValue(AppStores.ephemeral())],
        child: MaterialApp(
          home: Scaffold(
            body: ResultThumb(
              result: const ResultImage(
                id: 'history-test',
                width: 832,
                height: 1216,
                seed: 1,
              ),
              width: 158,
              height: 218,
              fit: fit,
            ),
          ),
        ),
      ),
    );
    return tester.widget<Image>(find.byType(Image));
  }

  GalleryThumbImage source(Image img) =>
      (img.image as ResizeImage).imageProvider as GalleryThumbImage;

  testWidgets('平板历史栏读等比缩略图(不读原图),完整构图靠 contain', (tester) async {
    final img = await pumpThumb(tester, fit: BoxFit.contain);
    final src = source(img);
    expect(src.id, 'history-test');
    expect((src.width, src.height), (832, 1216), reason: '认旧版方形缩略图要用');
    expect(img.fit, BoxFit.contain);
  });

  testWidgets('网格/胶片条照旧读缩略图', (tester) async {
    final img = await pumpThumb(tester, fit: BoxFit.cover);
    expect(source(img).id, 'history-test');
    expect(img.fit, BoxFit.cover);
  });

  test('缓存键只认 id 和图库,尺寸不进键', () {
    final store = AppStores.ephemeral().gallery;
    expect(
      GalleryThumbImage('a', store, width: 2, height: 3),
      GalleryThumbImage('a', store),
    );
  });
}
