// 自动打码的推理走 iOS 原生的 Core ML(plana/censor 通道):Dart 侧备好的张量原样
// 递过去,原生侧回来的展平输出照原来 ONNX 的版式解码。这里用假通道钉住这条路。
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/features/inpaint/censor_detect.dart';
import 'package:plana_app/features/inpaint/censor_infer.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plana/censor');
  const anchors = 8400, stride = 4 + 3;

  test('张量进、张量出:先 load 一次,run 收 [1,3,640,640],输出按 YOLO 版式解码', () async {
    final calls = <String>[];
    Object? input;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (c) async {
      calls.add(c.method);
      if (c.method == 'run') {
        input = c.arguments;
        // 只有 0 号锚点上有一个目标:中心 (320,320)、100×100,第 2 类 0.9 分
        final out = Float32List(stride * anchors);
        out[0] = 320;
        out[anchors] = 320;
        out[2 * anchors] = 100;
        out[3 * anchors] = 100;
        out[(4 + 1) * anchors] = 0.9;
        return out;
      }
      return null;
    });
    addTearDown(
      () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );

    final rgba = Uint8List(640 * 640 * 4);
    final boxes = await detectCensorBoxes(rgba, 640, 640);
    await disposeCensorSession();

    expect(calls, ['load', 'run', 'dispose']);
    expect(input, isA<Float32List>());
    expect((input! as Float32List).length, 3 * 640 * 640);
    expect(boxes, hasLength(1));
    final b = boxes.single;
    expect(b.cls, CensorClass.penis);
    expect(b.score, closeTo(0.9, 1e-6));
    expect(b.x0, closeTo(270, 0.5));
    expect(b.y0, closeTo(270, 0.5));
    expect(b.x1, closeTo(370, 0.5));
    expect(b.y1, closeTo(370, 0.5));
  });
}
