import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/features/gallery/gallery_store.dart';
import 'package:plana_app/features/gallery/models.dart';
import 'package:plana_app/features/gallery/widgets/canvas_flight.dart';

// 1×1 透明 PNG
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

GalleryStore _noStore() => throw StateError('有字节时不该去取 store');

void main() {
  final result = ResultImage(
    id: 'a',
    width: 832,
    height: 1216,
    seed: 1,
    bytes: _png,
  );

  Future<BuildContext> pump(WidgetTester tester, {bool reduce = false}) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: reduce),
          child: Column(
            children: [
              SizedBox(
                height: 60,
                child: Builder(
                  builder: (c) {
                    ctx = c;
                    return const SizedBox.expand();
                  },
                ),
              ),
              const Expanded(
                child: CanvasFlightAnchor(child: SizedBox.expand()),
              ),
            ],
          ),
        ),
      ),
    );
    return ctx;
  }

  testWidgets('从格子飞到画布上 contain 的落点,落定后自己撤掉', (tester) async {
    final ctx = await pump(tester);
    final box = CanvasFlightAnchor.currentRect()!;
    const from = Rect.fromLTWH(10, 10, 60, 88);
    flyToCanvas(ctx, result: result, from: from, store: _noStore);
    await tester.pump();
    expect(find.byType(Image), findsOneWidget);
    expect(tester.getRect(find.byType(Image)), from);

    // 飞完(520ms):落在画布里按 contain 摆的位置
    await tester.pump(const Duration(milliseconds: 520));
    final s = (box.width / 832) < (box.height / 1216)
        ? box.width / 832
        : box.height / 1216;
    final to = Rect.fromCenter(
      center: box.center,
      width: 832 * s,
      height: 1216 * s,
    );
    final got = tester.getRect(find.byType(Image));
    expect(got.center.dx, closeTo(to.center.dx, 1));
    expect(got.center.dy, closeTo(to.center.dy, 1));
    expect(got.width, closeTo(to.width, 1));

    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('减弱动态效果时不飞', (tester) async {
    final ctx = await pump(tester, reduce: true);
    flyToCanvas(
      ctx,
      result: result,
      from: const Rect.fromLTWH(0, 0, 40, 40),
      store: _noStore,
    );
    await tester.pump();
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('画布不在前台(TickerMode 关着)时找不到落点', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: TickerMode(
          enabled: false,
          child: CanvasFlightAnchor(child: SizedBox.expand()),
        ),
      ),
    );
    expect(CanvasFlightAnchor.currentRect(), isNull);
  });
}
