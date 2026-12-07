import 'dart:async';
import 'dart:io';
import 'dart:math';

int _tmpSeq = 0;
final _rng = Random();
final int _tmpSalt = _rng.nextInt(0x100000);
final _renameLocks = <String, Future<void>>{};

File _uniqueTmpFile(File target) => File(
  '${target.path}.$pid.$_tmpSalt.${DateTime.now().microsecondsSinceEpoch}.${++_tmpSeq}.tmp',
);

bool _isRetryableWinRename(FileSystemException e, String targetPath) =>
    Platform.isWindows &&
    (e.osError?.errorCode == 5 || e.osError?.errorCode == 32) &&
    !FileSystemEntity.isDirectorySync(targetPath);

Future<void> _renameWithRetry(File tmp, String targetPath) async {
  for (var attempt = 0; ; attempt++) {
    try {
      await tmp.rename(targetPath);
      return;
    } on FileSystemException catch (e) {
      if (!_isRetryableWinRename(e, targetPath) || attempt >= 6) rethrow;
      await Future<void>.delayed(
        Duration(milliseconds: 4 * (attempt + 1) + _rng.nextInt(5)),
      );
    }
  }
}

Future<void> _renameWithLock(File tmp, String targetPath) async {
  final key = Platform.isWindows ? targetPath.toLowerCase() : targetPath;
  final prev = _renameLocks[key] ?? Future<void>.value();
  final done = Completer<void>();
  _renameLocks[key] = done.future;
  try {
    await prev;
    await _renameWithRetry(tmp, targetPath);
  } finally {
    done.complete();
    if (identical(_renameLocks[key], done.future)) {
      unawaited(_renameLocks.remove(key));
    }
  }
}

void _renameSyncWithRetry(File tmp, String targetPath) {
  for (var attempt = 0; ; attempt++) {
    try {
      tmp.renameSync(targetPath);
      return;
    } on FileSystemException catch (e) {
      if (!_isRetryableWinRename(e, targetPath) || attempt >= 6) rethrow;
      sleep(Duration(milliseconds: 4 * (attempt + 1) + _rng.nextInt(5)));
    }
  }
}

/// 原子写字符串：先写入同目录唯一临时文件，再 rename 替换目标。
Future<void> writeStringAtomic(File target, String contents) async {
  await target.parent.create(recursive: true);
  final tmp = _uniqueTmpFile(target);
  try {
    await tmp.writeAsString(contents, flush: true);
    await _renameWithLock(tmp, target.path);
  } catch (_) {
    try {
      if (await tmp.exists()) await tmp.delete();
    } catch (_) {}
    rethrow;
  }
}

/// 原子写字节，语义同 [writeStringAtomic]。
Future<void> writeBytesAtomic(File target, List<int> bytes) async {
  await target.parent.create(recursive: true);
  final tmp = _uniqueTmpFile(target);
  try {
    await tmp.writeAsBytes(bytes, flush: true);
    await _renameWithLock(tmp, target.path);
  } catch (_) {
    try {
      if (await tmp.exists()) await tmp.delete();
    } catch (_) {}
    rethrow;
  }
}

/// 同步原子写字符串，供后台 isolate 使用。
void writeStringAtomicSync(File target, String contents) {
  target.parent.createSync(recursive: true);
  final tmp = _uniqueTmpFile(target);
  try {
    tmp.writeAsStringSync(contents, flush: true);
    _renameSyncWithRetry(tmp, target.path);
  } catch (_) {
    try {
      if (tmp.existsSync()) tmp.deleteSync();
    } catch (_) {}
    rethrow;
  }
}

/// 同步原子写字节，供后台 isolate 使用。
void writeBytesAtomicSync(File target, List<int> bytes) {
  target.parent.createSync(recursive: true);
  final tmp = _uniqueTmpFile(target);
  try {
    tmp.writeAsBytesSync(bytes, flush: true);
    _renameSyncWithRetry(tmp, target.path);
  } catch (_) {
    try {
      if (tmp.existsSync()) tmp.deleteSync();
    } catch (_) {}
    rethrow;
  }
}
