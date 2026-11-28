import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../util/log.dart';

/// 全局唯一的加密存储**配置**(令牌 / bot 会话 / 后端地址 等设置共用)。
///
/// **任何读写点都必须用这个常量或下面的 provider,不要自己 `new` 一份。**
/// 现在各处配置相同,看不出差别;但一旦给它加上 `AndroidOptions`
/// (`resetOnError: false` 等,见 S1A-02),自建的那份会是**唯一没跟上的**,
/// 而且编译器和 lint 都不会提醒 —— 表现为「某一项设置莫名其妙被清空」。
///
/// 直接暴露常量是给启动阶段用的(ProviderScope 建立之前拿不到 ref):
/// 设置迁移(`PrefsStore`)和凭据出口的判定(`CredentialStore`)。
///
/// **iOS 取「首次解锁后可读」**(`first_unlock`):插件默认的 `unlocked` 在锁屏
/// 约十秒后就读不出来(errSecInteractionNotAllowed),出图中途锁屏、靠后台任务
/// 收尾时取不到 Key。不带 `this_device`:换机从加密备份恢复时凭据跟着走,
/// 用户不必重新登录。老版本存下的条目由 [migrateAppleKeychainAccessibility] 搬过来。
const kSecureStorage = FlutterSecureStorage(
  iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
);

/// 老版本(插件默认 `unlocked`)存条目时用的那份配置,只给迁移用。
const _legacyAppleStorage = FlutterSecureStorage(
  iOptions: IOSOptions(accessibility: KeychainAccessibility.unlocked),
);

/// iOS:把老版本以 `unlocked` 存下的条目改成 [kSecureStorage] 的可读级别。
///
/// 插件的查询带着可读级别当匹配条件,级别不同的条目**读不到、也写不进**
/// (同名条目已存在,SecItemAdd 报重复)—— 不搬的话升级后凭据全「丢」。
/// Keychain 改不了已有条目的级别,只能逐条删了重写;一条写不进就原样写回,
/// 下次启动再搬。查不到旧条目就是搬完了,所以不另记标记,每次启动查一遍(一次
/// Keychain 查询,几毫秒)。
///
/// 必须排在 `AppStores.open` 之前:设置迁移(`PrefsStore`)要从加密存储里读。
Future<void> migrateAppleKeychainAccessibility({
  FlutterSecureStorage legacy = _legacyAppleStorage,
  FlutterSecureStorage target = kSecureStorage,
}) async {
  if (!Platform.isIOS) return;
  Map<String, String> old;
  try {
    old = await legacy.readAll();
  } catch (e) {
    logi('[keychain] 读不出旧条目,下次再搬: ${e.runtimeType}');
    return;
  }
  var moved = 0;
  for (final e in old.entries) {
    try {
      await legacy.delete(key: e.key);
      try {
        await target.write(key: e.key, value: e.value);
        moved++;
      } catch (_) {
        await legacy.write(key: e.key, value: e.value);
        rethrow;
      }
    } catch (err) {
      logi('[keychain] 搬不动一项,下次再试: ${err.runtimeType}');
    }
  }
  if (moved > 0) logi('[keychain] 已改可读级别 $moved 项');
}

/// ProviderScope 内的凭据读写统一走这里。`main()` 把它换成 `CredentialStore`:
/// 平时就是上面这份,这台机留不住加密存储时改存文件。测试不覆盖时就是
/// [kSecureStorage]。
final secureStorageProvider = Provider<FlutterSecureStorage>(
  (ref) => kSecureStorage,
);
