import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hashes;
import 'package:cryptography/cryptography.dart';

enum VaultProblem implements Exception {
  invalid,
  unlockFailed,
  locked,
  missing,
  ambiguous,
  changed,
  wrongVault,
}

const _context = 'plana.drive.v1';
final _cipher = AesGcm.with256bits();
final _random = Random.secure();
final _magic = ascii.encode('PVE1');
final _idPattern = RegExp(r'^[0-9a-f]{32}$');

Uint8List _randomBytes(int n) =>
    Uint8List.fromList(List.generate(n, (_) => _random.nextInt(256)));

String _hex(List<int> bytes) =>
    bytes.map((n) => n.toRadixString(16).padLeft(2, '0')).join();

Uint8List _unhex(String hex) => Uint8List.fromList([
  for (var i = 0; i < hex.length; i += 2)
    int.parse(hex.substring(i, i + 2), radix: 16),
]);

Uint8List _decode(Object? value, int size) {
  if (value is! String || value.length != ((size + 2) ~/ 3) * 4) {
    throw VaultProblem.invalid;
  }
  try {
    final bytes = base64.decode(value);
    if (bytes.length == size && base64.encode(bytes) == value) return bytes;
  } on FormatException {
    throw VaultProblem.invalid;
  }
  throw VaultProblem.invalid;
}

Future<SecretKey> _derive(List<int> secret, String id, String purpose) =>
    Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(secret),
      nonce: _unhex(id),
      info: utf8.encode('$_context/$purpose'),
    );

Uint8List _aad(String id, String type, String name) =>
    utf8.encode(jsonEncode([_context, id, type, name]));

Future<Uint8List> _seal(List<int> data, SecretKey key, List<int> aad) async {
  final box = await _cipher.encrypt(
    data,
    secretKey: key,
    nonce: _randomBytes(12),
    aad: aad,
  );
  return (BytesBuilder(copy: false)
        ..add(_magic)
        ..add(box.nonce)
        ..add(box.cipherText)
        ..add(box.mac.bytes))
      .takeBytes();
}

Future<Uint8List> _open(Uint8List data, SecretKey key, List<int> aad) async {
  if (data.length < 32 ||
      !_magic.asMap().entries.every((e) => data[e.key] == e.value)) {
    throw VaultProblem.invalid;
  }
  final box = SecretBox(
    Uint8List.sublistView(data, 16, data.length - 16),
    nonce: Uint8List.sublistView(data, 4, 16),
    mac: Mac(Uint8List.sublistView(data, data.length - 16)),
  );
  try {
    final clear = await _cipher.decrypt(box, secretKey: key, aad: aad);
    return clear is Uint8List ? clear : Uint8List.fromList(clear);
  } on SecretBoxAuthenticationError {
    throw VaultProblem.unlockFailed;
  }
}

Future<void> _encryptPreviewFile(
  String sourcePath,
  String targetPath,
  String digest,
  String id,
  String name,
  SecretKey dataKey,
  Uint8List nonce,
) async {
  final output = File(targetPath).openWrite();
  final verification = _PreviewDigest();
  final hash = hashes.sha256.startChunkedConversion(verification);
  try {
    output
      ..add(_magic)
      ..add(nonce);
    Mac? tag;
    await output.addStream(
      _cipher.encryptStream(
        File(sourcePath).openRead().map((chunk) {
          hash.add(chunk);
          return chunk;
        }),
        secretKey: dataKey,
        nonce: nonce,
        aad: _aad(id, 'preview', name),
        onMac: (value) => tag = value,
      ),
    );
    hash.close();
    if (verification.value.toString() != digest) throw VaultProblem.changed;
    output.add(tag!.bytes);
    await output.flush();
  } finally {
    await output.close();
  }
}

/// 加密库主密钥与子密钥。附件名按逻辑名确定性派生,清单名附随机后缀。
class DriveVaultKey {
  DriveVaultKey._(
    this.id,
    this._master,
    this._naming,
    this._data,
    this._manifest,
  );

  final String id;
  final Uint8List _master;
  final List<int> _naming;
  final SecretKey _data;
  final SecretKey _manifest;

  String get secureValue => base64.encode(_master);

  static Future<DriveVaultKey> fromSecureValue(String value) =>
      _from(_decode(value, 32));

  static Future<DriveVaultKey> _from(Uint8List master) async {
    final id = hashes.Hmac(
      hashes.sha256,
      master,
    ).convert(utf8.encode('$_context/id')).toString().substring(0, 32);
    return DriveVaultKey._(
      id,
      master,
      await (await _derive(master, id, 'name')).extractBytes(),
      await _derive(master, id, 'data'),
      await _derive(master, id, 'manifest'),
    );
  }

  String get manifestPrefix => 'eb_${id}_';

  String manifestName(int ms) =>
      '$manifestPrefix${ms}_${_hex(_randomBytes(12))}.bin';

  String assetName(String logical) {
    if (!RegExp(r'^[pv]_[0-9a-f]{64}$').hasMatch(logical)) {
      throw VaultProblem.invalid;
    }
    final token = hashes.Hmac(
      hashes.sha256,
      _naming,
    ).convert(ascii.encode(logical));
    return 'e${logical[0]}_${id}_$token';
  }

  String _kind(String name) {
    if (name.startsWith(manifestPrefix)) return 'manifest';
    if (name.startsWith('ep_${id}_')) return 'preview';
    if (name.startsWith('ev_${id}_')) return 'vibe';
    throw VaultProblem.wrongVault;
  }

  Future<Uint8List> encrypt(String name, List<int> bytes) {
    final kind = _kind(name);
    final key = kind == 'manifest' ? _manifest : _data;
    final aad = _aad(id, kind, name);
    return bytes.length < 512 * 1024
        ? _seal(bytes, key, aad)
        : Isolate.run(() => _seal(bytes, key, aad));
  }

  Future<Uint8List> decrypt(String name, Uint8List bytes) {
    final kind = _kind(name);
    final key = kind == 'manifest' ? _manifest : _data;
    final aad = _aad(id, kind, name);
    return bytes.length < 512 * 1024
        ? _open(bytes, key, aad)
        : Isolate.run(() => _open(bytes, key, aad));
  }

  /// 流式加密单个预览文件到目标路径并同时校验原图 SHA-256。
  Future<void> encryptPreview(File source, File target, String digest) {
    final name = assetName('p_$digest');
    final nonce = _randomBytes(12);
    final sourcePath = source.path;
    final targetPath = target.path;
    final vaultId = id;
    final dataKey = _data;
    return Isolate.run(
      () => _encryptPreviewFile(
        sourcePath,
        targetPath,
        digest,
        vaultId,
        name,
        dataKey,
        nonce,
      ),
    );
  }
}

class _PreviewDigest implements Sink<hashes.Digest> {
  hashes.Digest? value;

  @override
  void add(hashes.Digest data) => value = data;

  @override
  void close() {}
}

/// 加密库密钥头:口令与恢复码各自独立包装同一把 256-bit 主密钥。
class DriveVaultHeader {
  DriveVaultHeader._(this.id, this._recovery, this._password, [this._proof]);

  final String id;
  final String _recovery;
  final Map<String, dynamic>? _password;
  final String? _proof;

  bool sameRevision(DriveVaultHeader other) =>
      id == other.id && _proof == other._proof;

  static const maxBytes = 16 * 1024;
  static const defaultMemoryKiB = 19456;
  static const defaultIterations = 2;
  static const defaultLanes = 1;

  static Future<({DriveVaultKey key, DriveVaultHeader header, String code})>
  create(String password) async {
    final key = await DriveVaultKey._from(_randomBytes(32));
    final codeBytes = _randomBytes(20);
    final digits = _hex(codeBytes).toUpperCase();
    final code = [
      for (var i = 0; i < digits.length; i += 4) digits.substring(i, i + 4),
    ].join('-');
    final wrap = await _seal(
      key._master,
      await _derive(codeBytes, key.id, 'recovery'),
      _aad(key.id, 'wrap', 'recovery'),
    );
    final header = await DriveVaultHeader._(
      key.id,
      base64.encode(wrap),
      null,
    ).withPassword(key, password);
    return (key: key, header: header, code: code);
  }

  Uint8List encode({bool recoveryOnly = false}) => utf8.encode(
    jsonEncode({
      'format': recoveryOnly ? 'plana-drive-recovery' : 'plana-drive-vault',
      'version': 1,
      'id': id,
      'recovery': _recovery,
      if (!recoveryOnly) 'password': _password ?? (throw VaultProblem.invalid),
      if (!recoveryOnly) 'auth': _proof ?? (throw VaultProblem.invalid),
    }),
  );

  static DriveVaultHeader parse(Uint8List bytes, {bool recoveryOnly = false}) {
    if (bytes.length > maxBytes) throw VaultProblem.invalid;
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw VaultProblem.invalid;
    }
    if (json is! Map<String, dynamic> ||
        json['version'] != 1 ||
        json['format'] !=
            (recoveryOnly ? 'plana-drive-recovery' : 'plana-drive-vault') ||
        json['id'] is! String ||
        !_idPattern.hasMatch(json['id'] as String)) {
      throw VaultProblem.invalid;
    }
    _decode(json['recovery'], 64);
    final password = json['password'];
    if (!recoveryOnly) {
      if (password is! Map<String, dynamic>) throw VaultProblem.invalid;
      _checkKdf(password);
      _decode(password['salt'], 16);
      _decode(password['box'], 64);
      _decode(json['auth'], 32);
    }
    return DriveVaultHeader._(
      json['id'] as String,
      json['recovery'] as String,
      recoveryOnly ? null : password as Map<String, dynamic>,
      recoveryOnly ? null : json['auth'] as String,
    );
  }

  static void _checkKdf(Map<String, dynamic> p) {
    final m = p['memoryKiB'], t = p['iterations'], lanes = p['lanes'];
    if (p['kdf'] != 'argon2id' ||
        p['version'] != 19 ||
        m is! int ||
        m < 12288 ||
        m > 65536 ||
        t is! int ||
        t < 1 ||
        t > 4 ||
        lanes is! int ||
        lanes < 1 ||
        lanes > 4) {
      throw VaultProblem.invalid;
    }
  }

  static Future<SecretKey> _passwordKey(
    String password,
    Map<String, dynamic> p,
  ) async {
    _checkKdf(p);
    final memory = p['memoryKiB'] as int;
    final iterations = p['iterations'] as int;
    final lanes = p['lanes'] as int;
    final salt = _decode(p['salt'], 16);
    final passBytes = utf8.encode(password);
    final derived = await Isolate.run(() async {
      final key = await Argon2id(
        memory: memory,
        iterations: iterations,
        parallelism: lanes,
        hashLength: 32,
      ).deriveKey(secretKey: SecretKey(passBytes), nonce: salt);
      return Uint8List.fromList(await key.extractBytes());
    });
    return SecretKey(derived);
  }

  Future<DriveVaultHeader> withPassword(
    DriveVaultKey key,
    String password,
  ) async {
    if (key.id != id || password.isEmpty) throw VaultProblem.invalid;
    final p = <String, dynamic>{
      'kdf': 'argon2id',
      'version': 19,
      'memoryKiB': defaultMemoryKiB,
      'iterations': defaultIterations,
      'lanes': defaultLanes,
      'salt': base64.encode(_randomBytes(16)),
    };
    p['box'] = base64.encode(
      await _seal(
        key._master,
        await _passwordKey(password, p),
        _aad(id, 'wrap', 'password'),
      ),
    );
    final header = DriveVaultHeader._(id, _recovery, p);
    return DriveVaultHeader._(
      id,
      _recovery,
      p,
      base64.encode(await header._auth(key)),
    );
  }

  Future<List<int>> _auth(DriveVaultKey key) async {
    final p = _password!;
    final fields = [
      id,
      _recovery,
      for (final k in [
        'kdf',
        'version',
        'memoryKiB',
        'iterations',
        'lanes',
        'salt',
        'box',
      ])
        p[k],
    ];
    return (await Hmac.sha256().calculateMac(
      utf8.encode(jsonEncode(fields)),
      secretKey: await _derive(key._master, id, 'header'),
    )).bytes;
  }

  Future<void> verify(DriveVaultKey key) async {
    if (id != key.id) throw VaultProblem.wrongVault;
    if (_password != null &&
        Mac(_decode(_proof, 32)) != Mac(await _auth(key))) {
      throw VaultProblem.invalid;
    }
  }

  static String? recoveryDigits(String input) {
    final digits = input.replaceAll(RegExp(r'[\s-]'), '').toLowerCase();
    return RegExp(r'^[0-9a-f]{40}$').hasMatch(digits) ? digits : null;
  }

  Future<DriveVaultKey> unlock(String input, {bool recovery = false}) async {
    final SecretKey kek;
    final String box;
    if (recovery) {
      final digits = recoveryDigits(input) ?? (throw VaultProblem.unlockFailed);
      kek = await _derive(_unhex(digits), id, 'recovery');
      box = _recovery;
    } else {
      final p = _password ?? (throw VaultProblem.invalid);
      kek = await _passwordKey(input, p);
      box = p['box'] as String;
    }
    final master = await _open(
      _decode(box, 64),
      kek,
      _aad(id, 'wrap', recovery ? 'recovery' : 'password'),
    );
    final key = await DriveVaultKey._from(master);
    await verify(key);
    return key;
  }
}
