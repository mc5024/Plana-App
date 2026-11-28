import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/features/generate/generation_controller.dart';

void main() {
  test('GenStatus 按值相等:字段一样就不算变化,新帧缓冲总是变化', () {
    final frame = Uint8List(4);
    GenStatus at(Uint8List? preview, {int step = 3}) => GenStatus(
      busy: true,
      step: step,
      total: 28,
      width: 832,
      height: 1216,
      preview: preview,
      pasteAt: (x: 0, y: 0, w: 64, h: 64),
    );
    expect(at(frame), at(frame));
    expect(at(frame).hashCode, at(frame).hashCode);
    // 内容相同的另一份缓冲也是新的一帧
    expect(at(frame) == at(Uint8List(4)), isFalse);
    expect(at(frame) == at(frame, step: 4), isFalse);
    expect(const GenStatus(), const GenStatus(error: null));
    expect(const GenStatus() == const GenStatus(error: 'no-token'), isFalse);
  });
}
