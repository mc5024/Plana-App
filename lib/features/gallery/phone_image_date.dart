import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:image/image.dart' as img;

import 'save_settings.dart';

const _kWriteChunkBytes = 512 * 1024;
const _kPngSignature = [137, 80, 78, 71, 13, 10, 26, 10];

/// 导出副本的分段写入计划：[parts] 中的 `(data, start, end)` 按序拼接即得目标文件。
class _DatedPlan {
  const _DatedPlan(this.parts, this.totalLength);

  final List<({Uint8List data, int start, int end})> parts;
  final int totalLength;

  Uint8List materialize() {
    final out = Uint8List(totalLength);
    var offset = 0;
    for (final p in parts) {
      final len = p.end - p.start;
      out.setRange(offset, offset + len, p.data, p.start);
      offset += len;
    }
    return out;
  }

  Future<int> writeToFile(File file) async {
    final raf = await file.open(mode: FileMode.write);
    try {
      for (final p in parts) {
        var pos = p.start;
        while (pos < p.end) {
          final next = pos + _kWriteChunkBytes < p.end
              ? pos + _kWriteChunkBytes
              : p.end;
          await raf.writeFrom(p.data, pos, next);
          pos = next;
        }
      }
      return totalLength;
    } finally {
      await raf.close();
    }
  }
}

/// 系统扫描相册会从文件重新读取拍摄时间，单写 MediaStore.DATE_TAKEN
/// 会被覆盖。给导出的副本补充 EXIF 拍摄时间、时区与毫秒，不重编码像素。
/// 本函数在原始/清除/自定义生成信息的处理之后调用，不恢复已清除的信息。
Uint8List withPhoneCaptureDate(
  Uint8List bytes,
  int takenAt,
  SaveFormat format,
) {
  if (takenAt <= 0) return bytes;
  return _buildPlan(bytes, takenAt, format).materialize();
}

/// 计算补充拍摄日期后的精确文件大小，不拷贝像素数据。
int estimatePhoneCaptureDateLength(
  Uint8List bytes,
  int takenAt,
  SaveFormat format,
) {
  if (takenAt <= 0) return bytes.length;
  return _buildPlan(bytes, takenAt, format).totalLength;
}

/// 按段流式写入补充拍摄日期后的图片文件，避免整图内存二次拷贝。
Future<int> writeWithPhoneCaptureDateToFile(
  Uint8List bytes,
  int takenAt,
  SaveFormat format,
  File outFile,
) {
  if (takenAt <= 0) {
    return _DatedPlan(
      [(data: bytes, start: 0, end: bytes.length)],
      bytes.length,
    ).writeToFile(outFile);
  }
  return _buildPlan(bytes, takenAt, format).writeToFile(outFile);
}

_DatedPlan _buildPlan(Uint8List bytes, int takenAt, SaveFormat format) =>
    format == SaveFormat.jpg
    ? _planJpg(bytes, takenAt)
    : _planPng(bytes, takenAt);

_DatedPlan _planJpg(Uint8List bytes, int takenAt) {
  if (bytes.length < 2 || bytes[0] != 0xff || bytes[1] != 0xd8) {
    throw const FormatException('无法写入 JPG 拍摄日期');
  }

  var exif = img.ExifData();
  int? oldStart;
  int? oldEnd;
  var pos = 2;
  // 仅扫描 SOI 至 SOS 之间的段头，不遍历熵编码图像数据。
  while (pos < bytes.length) {
    if (bytes[pos] != 0xff) break;
    final markerStart = pos;
    while (pos < bytes.length && bytes[pos] == 0xff) {
      pos++;
    }
    if (pos >= bytes.length) break;
    final marker = bytes[pos++];
    if (marker == 0xda || marker == 0xd9) break; // SOS / EOI
    if (marker == 0x00 ||
        marker == 0x01 ||
        (marker >= 0xd0 && marker <= 0xd8)) {
      continue;
    }
    if (pos + 2 > bytes.length) break;
    final segLen = (bytes[pos] << 8) | bytes[pos + 1];
    if (segLen < 2 || pos + segLen > bytes.length) break;
    final bodyStart = pos + 2;
    final segEnd = pos + segLen;
    if (marker == 0xe1 &&
        segLen - 2 >= 6 &&
        bytes[bodyStart] == 0x45 &&
        bytes[bodyStart + 1] == 0x78 &&
        bytes[bodyStart + 2] == 0x69 &&
        bytes[bodyStart + 3] == 0x66 &&
        bytes[bodyStart + 4] == 0x00 &&
        bytes[bodyStart + 5] == 0x00) {
      final tiff = Uint8List.sublistView(bytes, bodyStart + 6, segEnd);
      exif = img.ExifData.fromInputBuffer(img.InputBuffer(tiff));
      oldStart = markerStart;
      oldEnd = segEnd;
      break;
    }
    pos = segEnd;
  }

  _setDate(exif, takenAt);
  final encoded = img.OutputBuffer();
  exif.write(encoded);
  final tiff = encoded.getBytes();
  final app1Len = tiff.length + 8;
  if (app1Len > 0xffff) {
    throw const FormatException('无法写入 JPG 拍摄日期');
  }
  final app1 = Uint8List(tiff.length + 10);
  app1[0] = 0xff;
  app1[1] = 0xe1;
  app1[2] = (app1Len >> 8) & 0xff;
  app1[3] = app1Len & 0xff;
  app1[4] = 0x45; // 'E'
  app1[5] = 0x78; // 'x'
  app1[6] = 0x69; // 'i'
  app1[7] = 0x66; // 'f'
  app1[8] = 0x00;
  app1[9] = 0x00;
  app1.setRange(10, app1.length, tiff);

  final cutStart = oldStart ?? 2;
  final cutEnd = oldEnd ?? 2;
  final parts = <({Uint8List data, int start, int end})>[
    (data: bytes, start: 0, end: cutStart),
    (data: app1, start: 0, end: app1.length),
    if (cutEnd < bytes.length) (data: bytes, start: cutEnd, end: bytes.length),
  ];
  final total = cutStart + app1.length + (bytes.length - cutEnd);
  return _DatedPlan(parts, total);
}

_DatedPlan _planPng(Uint8List bytes, int takenAt) {
  if (bytes.length < 8) {
    throw const FormatException('无法写入 PNG 拍摄日期');
  }
  for (var i = 0; i < 8; i++) {
    if (bytes[i] != _kPngSignature[i]) {
      throw const FormatException('无法写入 PNG 拍摄日期');
    }
  }
  final data = ByteData.sublistView(bytes);
  final slices = <({int start, int end})>[];
  var exif = img.ExifData();
  var offset = 8;
  var ended = false;
  var insertBeforeIdx = -1;
  var runStart = 0;

  void flushRun(int upTo) {
    if (upTo > runStart) {
      slices.add((start: runStart, end: upTo));
    }
  }

  while (offset + 12 <= bytes.length) {
    final size = data.getUint32(offset);
    final end = offset + size + 12;
    if (end > bytes.length) throw const FormatException('PNG 数据不完整');
    final b0 = bytes[offset + 4];
    final b1 = bytes[offset + 5];
    final b2 = bytes[offset + 6];
    final b3 = bytes[offset + 7];
    final isExif = b0 == 0x65 && b1 == 0x58 && b2 == 0x49 && b3 == 0x66;
    final isIdat = b0 == 0x49 && b1 == 0x44 && b2 == 0x41 && b3 == 0x54;
    final isIend = b0 == 0x49 && b1 == 0x45 && b2 == 0x4e && b3 == 0x44;

    if (isExif) {
      final payload = Uint8List.sublistView(bytes, offset + 8, end - 4);
      final header = payload.length >= 8
          ? ByteData.sublistView(payload).getUint32(0)
          : 0;
      if (header != 0x49492a00 && header != 0x4d4d002a) {
        throw const FormatException('PNG EXIF 数据不完整');
      }
      // image 4.8.0 的 read() 成功后仍返回 false；验证 TIFF 头后按其构造器读取。
      exif = img.ExifData.fromInputBuffer(img.InputBuffer(payload));
      flushRun(offset);
      runStart = end;
    } else if (isIdat && insertBeforeIdx < 0) {
      flushRun(offset);
      insertBeforeIdx = slices.length;
      runStart = offset;
    }

    offset = end;
    if (isIend) {
      ended = true;
      break;
    }
  }
  if (!ended || insertBeforeIdx < 0) {
    throw const FormatException('PNG 数据不完整');
  }
  flushRun(bytes.length);

  _setDate(exif, takenAt);
  final encoded = img.OutputBuffer();
  exif.write(encoded);
  final payload = encoded.getBytes();
  final chunk = Uint8List(payload.length + 12);
  final chunkData = ByteData.sublistView(chunk);
  chunkData.setUint32(0, payload.length);
  chunk[4] = 0x65; // 'e'
  chunk[5] = 0x58; // 'X'
  chunk[6] = 0x49; // 'I'
  chunk[7] = 0x66; // 'f'
  chunk.setRange(8, chunk.length - 4, payload);
  chunkData.setUint32(
    chunk.length - 4,
    getCrc32(Uint8List.sublistView(chunk, 4, chunk.length - 4)),
  );

  final parts = <({Uint8List data, int start, int end})>[];
  var total = chunk.length;
  for (var i = 0; i < slices.length; i++) {
    if (i == insertBeforeIdx) {
      parts.add((data: chunk, start: 0, end: chunk.length));
    }
    final s = slices[i];
    parts.add((data: bytes, start: s.start, end: s.end));
    total += s.end - s.start;
  }
  return _DatedPlan(parts, total);
}

void _setDate(img.ExifData exif, int takenAt) {
  final at = DateTime.fromMillisecondsSinceEpoch(takenAt);
  String pad(int n, [int width = 2]) => n.toString().padLeft(width, '0');
  final date =
      '${pad(at.year, 4)}:${pad(at.month)}:${pad(at.day)} '
      '${pad(at.hour)}:${pad(at.minute)}:${pad(at.second)}';
  final minutes = at.timeZoneOffset.inMinutes;
  final zone =
      '${minutes < 0 ? '-' : '+'}${pad(minutes.abs() ~/ 60)}:${pad(minutes.abs() % 60)}';
  final millis = pad(at.millisecond, 3);
  exif.imageIfd[0x0132] = img.IfdValueAscii(date);
  for (final tag in [0x9003, 0x9004]) {
    exif.exifIfd[tag] = img.IfdValueAscii(date);
  }
  for (final tag in [0x9010, 0x9011, 0x9012]) {
    exif.exifIfd[tag] = img.IfdValueAscii(zone);
  }
  for (final tag in [0x9290, 0x9291, 0x9292]) {
    exif.exifIfd[tag] = img.IfdValueAscii(millis);
  }
}
