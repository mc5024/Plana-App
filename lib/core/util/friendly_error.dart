import 'dart:async' show TimeoutException;
import 'dart:io' show FileSystemException, HttpException, SocketException, TlsException;

import 'package:flutter/services.dart' show PlatformException;
import 'package:http/http.dart' as http;

import '../../l10n/l10n.dart';
import '../net/nai_client.dart' show NaiException;

/// 把非业务层的底层 Dart/平台异常转成简短可读提示,避免把内部路径或原始栈透给用户。
/// 应用自定义异常(如 NaiException/BackendException/DriveException/AgentFailure)
/// 的 `message` / `toString()` 本身已是面向用户的文案,直接原样透出。
String friendlyError(Object error) {
  if (error is NaiException) return error.message;
  if (error is TimeoutException ||
      error is SocketException ||
      error is TlsException ||
      error is HttpException ||
      error is http.ClientException) {
    return l10nNow.cantReachUpdateServer;
  }
  if (error is FileSystemException) {
    return error.osError?.message.isNotEmpty == true
        ? error.osError!.message
        : l10nNow.fileReadFailed;
  }
  if (error is PlatformException) {
    final msg = error.message?.trim() ?? '';
    return msg.isNotEmpty ? msg : error.code;
  }
  if (error is FormatException) {
    final msg = error.message.trim();
    return msg.isNotEmpty ? msg : l10nNow.unknown;
  }
  final raw = '$error'.trim();
  if (raw.isEmpty ||
      raw.startsWith('Instance of ') ||
      raw.startsWith('RangeError') ||
      raw.startsWith('StateError') ||
      raw.startsWith('TypeError') ||
      raw.contains('NoSuchMethodError')) {
    return l10nNow.unknown;
  }
  return raw;
}
