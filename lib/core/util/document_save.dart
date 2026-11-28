import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'log.dart';

/// 把磁盘上的 [file] 经系统保存对话框存到用户挑的位置,返回落点;取消返回 null。
///
/// 安卓、iOS 都**只把路径交给原生侧**:安卓由 `DocumentSaver.kt` 边读边写,
/// iOS 由 `DocumentExportBridge`(tool/ios/SceneDelegate.swift)交给系统
/// 「存储到文件」面板直接从路径拷。file_picker 的 saveFile 只收字节 —— 整份读进
/// 内存再经通道拷一份,几百张图打的包两份一叠就 OOM;iOS 上它还会先在 App 的
/// Documents 里落一份不删的副本。几 KB 的导出(规则、Vibe)照旧直接用
/// file_picker,不必走这条。
///
/// 写失败抛 [PlatformException],`message` 是能直接展示的原因。
Future<String?> saveFileAs(
  File file, {
  required String fileName,
  required String mime,
}) async {
  if (Platform.isAndroid || Platform.isIOS) {
    try {
      return await _channel.invokeMethod<String>('saveAs', {
        'path': file.path,
        'name': fileName,
        'mime': mime,
      });
    } on MissingPluginException {
      // iOS 工程没按 prepare_ios.sh 接上原生桥时退回老路,至少还能存
      if (!Platform.isIOS) rethrow;
      logi('[document] 原生保存通道没接上,退回 file_picker');
    }
  }
  // 其它平台没有这条通道,维持原来的做法
  return FilePicker.platform.saveFile(
    fileName: fileName,
    bytes: await file.readAsBytes(),
  );
}

/// 内存里现成的小文件(Vibe、规则、日志)经系统保存对话框存出去。
///
/// iOS 上先落进临时目录再走 [saveFileAs]:file_picker 的 saveFile 会在 App 的
/// Documents 里留一份副本且从不删,用户在「文件」里看不到也删不掉,
/// Vibe 合集这种几十 MB 的包导一次就多占一次。其它平台照旧直接交字节。
Future<String?> saveBytesAs({
  required String fileName,
  required List<int> bytes,
  String mime = 'application/octet-stream',
}) async {
  if (!Platform.isIOS) {
    return FilePicker.platform.saveFile(
      fileName: fileName,
      bytes: bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
    );
  }
  final dir = Directory('${(await getTemporaryDirectory()).path}/$_stageDir');
  await dir.create(recursive: true);
  final file = File('${dir.path}/${_safeName(fileName)}');
  try {
    await file.writeAsBytes(bytes, flush: true);
    return await saveFileAs(file, fileName: fileName, mime: mime);
  } finally {
    try {
      await file.delete();
    } catch (_) {}
  }
}

const _stageDir = 'plana_export_src';

String _safeName(String name) {
  final s = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
  return s.isEmpty ? 'export' : s;
}

/// iOS:清掉 file_picker 旧版导出流程在 Documents 里留下的副本。
///
/// 只认本 App 导出过的几种文件(zip / Vibe / 规则 / 助手日志),只看顶层文件;
/// Documents 在 iOS 上不对用户开放(没开 UIFileSharingEnabled),别的东西
/// 也不往这儿写,所以这些只可能是那条老路留下的。
Future<void> sweepLegacyExportCopies() async {
  if (!Platform.isIOS) return;
  try {
    final docs = await getApplicationDocumentsDirectory();
    var n = 0;
    await for (final e in docs.list(followLinks: false)) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last.toLowerCase();
      if (!_legacyExport.hasMatch(name)) continue;
      try {
        await e.delete();
        n++;
      } catch (_) {}
    }
    if (n > 0) logi('[document] 清掉旧导出副本 $n 个');
  } catch (e) {
    logd('[document] 清理旧导出副本失败: $e');
  }
}

final _legacyExport = RegExp(
  r'(\.zip|\.naiv4vibe|\.naiv4vibebundle|^plana-rules-.*\.yaml|^plana-assistant-.*\.txt)$',
);

const _channel = MethodChannel('plana/document');
