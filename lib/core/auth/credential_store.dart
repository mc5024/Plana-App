import 'dart:io';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../store/gen_settings.dart';
import '../store/prefs_store.dart';
import '../util/log.dart';
import 'auth_mode.dart';
import 'secure_storage.dart';

/// 凭据(NAI Key、Bot 会话、助手自填接口)的读写出口。平时就是 Keystore 加密
/// 存储;这台机被证实留不住加密存储之后,改存支持目录里的 [fileName],不再回头。
///
/// **为什么要这条退路**:flutter_secure_storage 冷启动解不开 Keystore 里的密钥时,
/// 默认的 `resetOnError` 会把整份加密存储清空,而且不报错。有的机型每次冷启动
/// 都这样:进程内一切正常,一清后台凭据就没了。
///
/// **怎么认出来**:`settings.json` 与加密存储各放一份同样的随机暗号([canaryKey]),
/// 启动时两边对不上(加密存储那份没了或读不出来)就是被清过。升级上来的第一次
/// 启动还没有暗号,改用「引导走完过,接入方式却没能从加密存储迁出来」认 ——
/// 正是改之前反复弹引导的那个现场。
///
/// 继承 [FlutterSecureStorage] 只为让各读写点(都经 [secureStorageProvider])
/// 一行不改。加密档原样转给 [_secure];各读写点从不传平台参数,这里也不往下传。
class CredentialStore extends FlutterSecureStorage {
  CredentialStore._(this._secure, this._file, {this._lost = false});

  final FlutterSecureStorage _secure;

  /// 非空 = 已改存文件(复用 [PrefsStore] 的整表读写:原子落盘、串行写)。
  final PrefsStore? _file;

  bool _lost;

  /// `settings.json` 里的标记:改存文件后记 `file`,此后每次启动直接走文件。
  static const backendKey = 'cred_backend';

  /// 暗号,`settings.json` 与加密存储里各一份。
  static const canaryKey = 'cred_canary';

  static const fileName = 'credentials.json';

  bool get usesFile => _file != null;

  /// 本次启动认定「加密存储被清过,且什么都没救回来」时为真;取一次就清掉,
  /// 只提示一次。
  bool takeLostNotice() {
    final v = _lost;
    _lost = false;
    return v;
  }

  static bool _isKeystoreBrokenError(Object e) {
    final s = e.toString().toLowerCase();
    return s.contains('badpaddingexception') ||
        s.contains('aeadbadtagexception') ||
        s.contains('keystoreexception') ||
        s.contains('invalidkeyexception') ||
        s.contains('keypermanentlyinvalidatedexception') ||
        s.contains('unrecoverablekeyexception');
  }

  /// 必须在 [PrefsStore.open] 之后:判定要用到它刚从加密存储迁出来的接入方式。
  /// 任何一步出意外都照旧用加密存储,不挡启动。
  ///
  /// [apple] 仅供测试指定平台;默认跟着 `Platform.isIOS` 走。
  static Future<CredentialStore> open(
    PrefsStore prefs, {
    Directory? root,
    FlutterSecureStorage secure = kSecureStorage,
    bool? apple,
  }) async {
    try {
      final dir = root ?? await getApplicationSupportDirectory();
      final file = File('${dir.path}/$fileName');
      if (apple ?? Platform.isIOS) return await _openApple(prefs, secure, file);
      if (prefs.get(backendKey) == 'file') {
        return CredentialStore._(
          secure,
          await PrefsStore.openFile(file, throwOnWriteError: true),
        );
      }
      final mark = prefs.get(canaryKey);
      String? seen;
      var unreadable = false;
      var keyBroken = false;
      try {
        seen = await secure.read(key: canaryKey);
      } catch (e) {
        unreadable = true;
        keyBroken = _isKeystoreBrokenError(e);
      }
      final confirmedWipe = mark != null
          ? (!unreadable ? seen != mark : keyBroken)
          : notifyPrimedIn(prefs) && prefs.get(kAuthModeKey) == null;
      final transientReadError = mark != null && unreadable && !keyBroken;
      if (!confirmedWipe &&
          !transientReadError &&
          await _plant(prefs, secure, mark)) {
        return CredentialStore._(secure, null);
      }
      return await _fallBack(
        prefs,
        secure,
        file,
        mark: mark,
        wiped: confirmedWipe || transientReadError,
        confirmedBroken: confirmedWipe || mark == null,
      );
    } catch (e) {
      logi('[cred] 启动检查失败,照旧用加密存储: ${e.runtimeType}');
      return CredentialStore._(secure, null);
    }
  }

  /// iOS 的出口:**始终用 Keychain,不改存文件**。
  ///
  /// 上面那条退路是给安卓 Keystore「冷启动静默清空」准备的。iOS 的 Keychain
  /// 不会这样;读失败多半是一时的(锁屏期间的 errSecInteractionNotAllowed、
  /// 偶发的 -34018),据此永久改存明文文件不划算 —— 那份文件还会跟着 iCloud /
  /// 电脑备份走。暗号照旧种、照旧比:对不上说明 Keychain 真被清过(典型是从
  /// 不加密的电脑备份恢复,`settings.json` 回来了 Keychain 没回来),只提示一次。
  ///
  /// 老版本在 iOS 上已经改存文件的,这里搬回 Keychain,搬完删文件。
  static Future<CredentialStore> _openApple(
    PrefsStore prefs,
    FlutterSecureStorage secure,
    File file,
  ) async {
    if (prefs.get(backendKey) == 'file' &&
        !await _moveBackToKeychain(prefs, secure, file)) {
      return CredentialStore._(secure, await PrefsStore.openFile(file));
    }
    final mark = prefs.get(canaryKey);
    final String? seen;
    try {
      seen = await secure.read(key: canaryKey);
    } catch (e) {
      logi('[cred] Keychain 暂时读不出来,照旧用 Keychain: ${e.runtimeType}');
      return CredentialStore._(secure, null);
    }
    if (mark != null && seen == mark) return CredentialStore._(secure, null);
    var lost = false;
    if (mark != null) {
      try {
        final left = (await secure.readAll()).keys.where((k) => k != canaryKey);
        lost = left.isEmpty && notifyPrimedIn(prefs);
      } catch (_) {}
      if (lost) logi('[cred] Keychain 被清过,凭据需要重新填写');
    }
    await _plant(prefs, secure, null);
    return CredentialStore._(secure, null, lost: lost);
  }

  /// 文件里的凭据逐条写回 Keychain;全写进去了才清标记、删文件(中途被杀下次
  /// 重来,写同样的值无害)。写不进去返回 false,先接着用文件。
  static Future<bool> _moveBackToKeychain(
    PrefsStore prefs,
    FlutterSecureStorage secure,
    File file,
  ) async {
    try {
      final entries = (await PrefsStore.openFile(file)).snapshot();
      for (final e in entries.entries) {
        await secure.write(key: e.key, value: e.value);
      }
      await prefs.delete(key: backendKey);
      try {
        await file.delete();
      } catch (_) {}
      logi('[cred] 凭据已从本机文件搬回 Keychain(${entries.length} 项)');
      return true;
    } catch (e) {
      logi('[cred] 搬回 Keychain 失败,先接着用文件: ${e.runtimeType}');
      return false;
    }
  }

  /// 没种过就种上。先写加密存储、再写 `settings.json` —— 反过来的话,前一笔
  /// 没写成会在下次启动被误判成「被清过」。加密存储写不进去说明这台机的
  /// Keystore 用不了,返回 false 改走文件。
  static Future<bool> _plant(
    PrefsStore prefs,
    FlutterSecureStorage secure,
    String? mark,
  ) async {
    if (mark != null) return true;
    final rnd = Random.secure();
    final v = [
      for (var i = 0; i < 16; i++)
        rnd.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    try {
      await secure.write(key: canaryKey, value: v);
    } catch (_) {
      return false;
    }
    await prefs.write(key: canaryKey, value: v);
    return true;
  }

  static Future<CredentialStore> _fallBack(
    PrefsStore prefs,
    FlutterSecureStorage secure,
    File file, {
    required String? mark,
    required bool wiped,
    required bool confirmedBroken,
  }) async {
    Map<String, String>? all;
    try {
      all = await secure.readAll();
    } catch (_) {
      all = null;
    }

    if (!confirmedBroken && all != null && mark != null && all[canaryKey] == mark) {
      return CredentialStore._(secure, null);
    }

    final toRescue = <MapEntry<String, String>>[];
    String? rescuedAuthMode;
    if (all != null) {
      for (final e in all.entries) {
        if (e.key == canaryKey) continue;
        if (e.key == kAuthModeKey) {
          rescuedAuthMode = e.value;
          continue;
        }
        if (PrefsStore.migrateKeys.contains(e.key)) continue;
        toRescue.add(e);
      }
    }

    if (!confirmedBroken && toRescue.isEmpty) {
      logi('[cred] 加密存储瞬态读取异常且无待迁凭据,保留加密存储');
      return CredentialStore._(secure, null);
    }

    final store = await PrefsStore.openFile(file, throwOnWriteError: true);
    if (store.loadFailed) {
      logi('[cred] 凭据文件解析失败,保留加密存储');
      return CredentialStore._(secure, null);
    }

    if (rescuedAuthMode != null && prefs.get(kAuthModeKey) == null) {
      await prefs.write(key: kAuthModeKey, value: rescuedAuthMode);
    }
    for (final e in toRescue) {
      await store.write(key: e.key, value: e.value);
    }
    if (toRescue.isEmpty && store.snapshot().isEmpty) {
      await store.clear();
    }
    await prefs.write(key: backendKey, value: 'file');

    for (final e in toRescue) {
      try {
        await secure.delete(key: e.key);
      } catch (_) {}
    }
    if (rescuedAuthMode != null) {
      try {
        await secure.delete(key: kAuthModeKey);
      } catch (_) {}
    }

    final rescued = toRescue.length;
    final primed = notifyPrimedIn(prefs);
    if (primed && prefs.get(kAuthModeKey) == null) {
      await prefs.write(key: kAuthModeKey, value: AuthMode.token.name);
    }
    logi('[cred] 加密存储${wiped ? '被清过' : '写不进去'},凭据改存本机文件(救回 $rescued 项)');
    return CredentialStore._(
      secure,
      store,
      lost: wiped && primed && rescued == 0,
    );
  }

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => _file?.read(key: key) ?? _secure.read(key: key);

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) =>
      _file?.write(key: key, value: value) ??
      _secure.write(key: key, value: value);

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    final f = _file;
    if (f != null) {
      await f.delete(key: key);
      try {
        await _secure.delete(key: key);
      } catch (_) {}
      return;
    }
    await _secure.delete(key: key);
  }

  @override
  Future<bool> containsKey({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    final f = _file;
    if (f != null) return f.get(key) != null;
    return _secure.containsKey(key: key);
  }

  @override
  Future<Map<String, String>> readAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    final f = _file;
    if (f != null) return f.snapshot();
    return {...await _secure.readAll()}..remove(canaryKey);
  }

  /// 加密档逐条删、留下暗号 —— 整份清掉的话,下次启动会被当成「被系统清过」。
  @override
  Future<void> deleteAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    final f = _file;
    if (f != null) {
      final localKeys = f.snapshot().keys.toList();
      await f.clear();
      Set<String> keysToDelete;
      try {
        keysToDelete = {...localKeys, ...(await _secure.readAll()).keys};
      } catch (_) {
        keysToDelete = {...localKeys};
      }
      for (final k in keysToDelete) {
        if (k == canaryKey) continue;
        try {
          await _secure.delete(key: k);
        } catch (_) {}
      }
      return;
    }
    for (final k in [...(await _secure.readAll()).keys]) {
      if (k != canaryKey) await _secure.delete(key: k);
    }
  }
}
