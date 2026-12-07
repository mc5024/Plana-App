import '../util/log.dart';
import 'dart:convert';
import 'dart:io';

import '../auth/secure_storage.dart';
import 'atomic_file.dart';

/// 非机密设置的普通持久化(`<support>/settings.json`),启动时一次读进内存。
///
/// **为什么要从 secure storage 搬出来**:`flutter_secure_storage` 的
/// `AndroidOptions.resetOnError` 默认 `true`,官方注释原文是出错时
/// "PERMANENTLY erase the data"。而此前本项目把 9 类设置也塞在那里,于是一次
/// Keystore 故障(换机恢复最常见,见 S1A-03)会把主题、生成参数、编辑器设置、
/// 保存设置…… 连同令牌一起清空;各读取点又都是 `catch (_) { return 默认值 }`,
/// 用户只看到「App 莫名其妙恢复出厂设置」,毫无提示。
///
/// 搬出来之后,Keystore 出问题的最坏后果从「全部设置 + 凭据一起消失」
/// 缩小到「需要重新登录」。见 S1A-02 / S1C-11。
///
/// 接口刻意与 `FlutterSecureStorage` 对齐(`read` / `write` / `delete` 同名同参),
/// 各设置模块只需换一个 provider,其余代码一行不动。
class PrefsStore {
  PrefsStore._(
    this._file,
    this._map, {
    bool throwOnWriteError = false,
    this.loadFailed = false,
  }) : _strictWrite = throwOnWriteError;

  final File _file;
  final Map<String, String> _map;
  final bool _strictWrite;

  /// 文件存在但读取或解析失败时为真;为真期间不覆盖磁盘原文件。
  final bool loadFailed;

  Future<void> _chain = Future.value();

  /// 需要从 secure storage 迁出的键。
  ///
  /// **新增非机密设置项时必须登记在这里** —— 漏登记的后果是老用户升级后
  /// 那一项静默回落默认值(旧值还躺在 secure storage 里,再没人读)。
  ///
  /// 反过来,NAI Key / `bot_session` / 助手自填接口这些真凭据**不要加进来**,
  /// 它们走 `CredentialStore`。
  ///
  /// `auth_mode` 只是「选了哪种接入」,不是机密,2026-10 起也搬过来:留在加密
  /// 存储里的话,Keystore 一出事它就跟凭据一起没了,用户每次冷启动都被踢回
  /// 首启引导。
  static const migrateKeys = <String>[
    'theme_settings',
    'editor_settings',
    'gen_modules',
    'backend_base_url',
    'save_settings',
    'storage_settings',
    'gen_settings',
    'auth_mode',
  ];

  /// [legacyRead] / [legacyDelete] 仅供测试注入(`FlutterSecureStorage` 是具体类,
  /// 测试环境没有平台实现,只能把这两个动作抽成函数才能验迁移);
  /// 生产走全局那份 [kSecureStorage]。
  static Future<PrefsStore> open(
    Directory supportRoot, {
    Future<String?> Function(String key)? legacyRead,
    Future<void> Function(String key)? legacyDelete,
  }) async {
    final file = File('${supportRoot.path}/settings.json');
    final loaded = await _load(file);
    final store = PrefsStore._(file, loaded.map, loadFailed: loaded.failed);
    if (!store.loadFailed) {
      await store._migrateFromSecure(
        legacyRead ?? ((k) => kSecureStorage.read(key: k)),
        legacyDelete ?? ((k) => kSecureStorage.delete(key: k)),
      );
      await store._dropRetired();
    }
    return store;
  }

  /// 只读写 [file] 这一份,不做迁移 —— 凭据改存文件时用(见 `CredentialStore`)。
  static Future<PrefsStore> openFile(
    File file, {
    bool throwOnWriteError = false,
  }) async {
    final loaded = await _load(file);
    return PrefsStore._(
      file,
      loaded.map,
      throwOnWriteError: throwOnWriteError,
      loadFailed: loaded.failed,
    );
  }

  static Future<void> _backupCorrupt(File file) async {
    try {
      final ts = DateTime.now().millisecondsSinceEpoch;
      await file.copy('${file.path}.bad-$ts');
    } catch (_) {}
  }

  static Future<({Map<String, String> map, bool failed})> _load(
    File file,
  ) async {
    final map = <String, String>{};
    try {
      if (await file.exists()) {
        final j = jsonDecode(await file.readAsString());
        if (j is Map) {
          for (final e in j.entries) {
            final k = e.key, v = e.value;
            if (k is String && v is String) map[k] = v;
          }
          return (map: map, failed: false);
        }
        logd('[prefs] 载入失败: 根节点不是对象');
        await _backupCorrupt(file);
        return (map: map, failed: true);
      }
    } catch (e) {
      logd('[prefs] 载入失败(按空表起步): $e');
      await _backupCorrupt(file);
      return (map: map, failed: true);
    }
    return (map: map, failed: false);
  }

  static const _migratedMarker = '_secure_migrated';

  /// 一次性迁移:本地没有、secure storage 里有 → 搬过来,并从 secure storage 删掉。
  ///
  /// 逐键各自 try:某一项读不出来(那正是 Keystore 故障的表现)不能连累其余项 ——
  /// 这个迁移本身就是为了应对 Keystore 不可靠,不能假设它一定能读。
  /// 已成功核查的键记进 [_migratedMarker],后续冷启动直接跳过 Keystore 读取。
  Future<void> _migrateFromSecure(
    Future<String?> Function(String key) legacyRead,
    Future<void> Function(String key) legacyDelete,
  ) async {
    final prevMarker = _map[_migratedMarker] ?? '';
    final done = prevMarker.isEmpty
        ? <String>{}
        : prevMarker.split(',').where((s) => s.isNotEmpty).toSet();
    var moved = 0;
    for (final k in migrateKeys) {
      if (_map.containsKey(k) || done.contains(k)) {
        done.add(k);
        continue;
      }
      try {
        final v = await legacyRead(k);
        if (v != null && v.isNotEmpty) {
          _map[k] = v;
          moved++;
          await legacyDelete(k);
        }
        done.add(k);
      } catch (_) {
        // 这一项读不出来就算了,下次启动再试;不影响其余项
      }
    }
    final nextMarker = migrateKeys.where(done.contains).join(',');
    final markerChanged = nextMarker.isNotEmpty && nextMarker != prevMarker;
    if (markerChanged) _map[_migratedMarker] = nextMarker;
    if (moved > 0) logd('[prefs] 已从 secure storage 迁出 $moved 项设置');
    if (moved > 0 || markerChanged) await _flush();
  }

  /// 已下线的设置项,开机从本地删掉。
  static const retiredKeys = <String>[
    'completion_source',
    'completion_source_v2',
    'upscale_method',
  ];

  Future<void> _dropRetired() async {
    var dropped = false;
    for (final k in retiredKeys) {
      if (_map.remove(k) != null) dropped = true;
    }
    if (dropped) await _flush();
  }

  /// 测试用空档:不读盘、不迁移,写入落到临时目录。
  factory PrefsStore.emptyForTest(Directory root) =>
      PrefsStore._(File('${root.path}/settings.json'), <String, String>{});

  /// 同步取值(内存态)——给 `main()` 里 ProviderScope 建立前的预读用。
  String? get(String key) => _map[key];

  Future<String?> read({required String key}) async => _map[key];

  Future<void> write({required String key, required String? value}) async {
    if (value == null) return delete(key: key);
    if (_strictWrite) {
      return _strictMutate(() {
        final had = _map.containsKey(key);
        final prev = _map[key];
        _map[key] = value;
        return () {
          if (had) {
            _map[key] = prev!;
          } else {
            _map.remove(key);
          }
        };
      });
    }
    _map[key] = value;
    await _flush();
  }

  Future<void> delete({required String key}) async {
    if (_strictWrite) {
      return _strictMutate(() {
        final had = _map.containsKey(key);
        final prev = _map.remove(key);
        return () {
          if (had) _map[key] = prev!;
        };
      });
    }
    _map.remove(key);
    await _flush();
  }

  /// 整表快照与清空:只给凭据文件的 `readAll` / `deleteAll` 用。
  Map<String, String> snapshot() => Map.of(_map);

  Future<void> clear() async {
    if (_strictWrite) {
      return _strictMutate(() {
        final prev = Map<String, String>.of(_map);
        _map.clear();
        return () {
          _map
            ..clear()
            ..addAll(prev);
        };
      });
    }
    _map.clear();
    await _flush();
  }

  Future<void> _strictMutate(void Function() Function() apply) {
    final op = _chain.then((_) async {
      if (loadFailed) {
        throw StateError('PrefsStore load failed: ${_file.path}');
      }
      final rollback = apply();
      try {
        await writeStringAtomic(_file, jsonEncode(_map));
      } catch (e) {
        rollback();
        logd('[prefs] 保存失败: $e');
        rethrow;
      }
    });
    _chain = op.catchError((_) {});
    return op;
  }

  /// 串行落盘,不与上一次写重叠;走原子写 —— 半截 JSON 会让**全部**设置
  /// 一起回落默认值,正是这次要根除的那类故障。
  Future<void> _flush() {
    final op = _chain.then((_) async {
      if (loadFailed) return;
      try {
        await writeStringAtomic(_file, jsonEncode(_map));
      } catch (e) {
        logd('[prefs] 保存失败: $e');
      }
    });
    _chain = op.catchError((_) {});
    return op;
  }
}
