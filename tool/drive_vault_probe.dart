import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as digest;
import 'package:cryptography/cryptography.dart';
import 'package:plana_app/features/profile/drive_crypto.dart';

const _pass = 'Plana 测试 🐾 synthetic fixture';
final _payload = utf8.encode('preview fixture · 模拟图像');

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    throw ArgumentError('generate|check FILE, or bench MiB iterations lanes');
  }
  if (args.first == 'bench') {
    final m = int.parse(args[1]),
        t = int.parse(args[2]),
        p = int.parse(args[3]);
    final algorithm = Argon2id(
      memory: m * 1024,
      iterations: t,
      parallelism: p,
      hashLength: 32,
    );
    final times = <int>[];
    for (var i = 0; i < 3; i++) {
      final watch = Stopwatch()..start();
      await algorithm.deriveKey(
        secretKey: SecretKey(utf8.encode(_pass)),
        nonce: List.filled(16, 7),
      );
      times.add(watch.elapsedMilliseconds);
    }
    stdout.writeln(
      jsonEncode({
        'MiB': m,
        't': t,
        'p': p,
        'ms': times,
        'processPeakMiB': ProcessInfo.maxRss ~/ (1024 * 1024),
      }),
    );
    return;
  }
  final file = File(args[1]);
  final logical = 'p_${digest.sha256.convert(_payload)}';
  if (args.first == 'generate') {
    final fixture = await DriveVaultHeader.create(_pass);
    final name = fixture.key.assetName(logical);
    await file.writeAsString(
      jsonEncode({
        'passwordHeader': base64.encode(fixture.header.encode()),
        'recoveryHeader': base64.encode(
          fixture.header.encode(recoveryOnly: true),
        ),
        'syntheticCode': fixture.code,
        'name': name,
        'sealed': base64.encode(await fixture.key.encrypt(name, _payload)),
      }),
    );
  } else if (args.first == 'check') {
    final fixture = jsonDecode(await file.readAsString()) as Map;
    final header = DriveVaultHeader.parse(
      base64.decode(fixture['passwordHeader'] as String),
    );
    final recovery = DriveVaultHeader.parse(
      base64.decode(fixture['recoveryHeader'] as String),
      recoveryOnly: true,
    );
    final key = await header.unlock(_pass);
    final recovered = await recovery.unlock(
      fixture['syntheticCode'] as String,
      recovery: true,
    );
    final name = recovered.assetName(logical);
    final sealed = base64.decode(fixture['sealed'] as String);
    if (key.id != recovered.id ||
        name != fixture['name'] ||
        base64.encode(await recovered.decrypt(name, sealed)) !=
            base64.encode(_payload)) {
      throw StateError('restore');
    }
    final next = await recovery.withPassword(
      recovered,
      'different fixture passphrase',
    );
    if ((await next.unlock('different fixture passphrase')).id != key.id) {
      throw StateError('rewrap');
    }
    final damaged = Uint8List.fromList(sealed);
    damaged[16] ^= 1;
    try {
      await key.decrypt(name, damaged);
      throw StateError('accepted altered content');
    } on VaultProblem catch (e) {
      if (e != VaultProblem.unlockFailed) rethrow;
    }
    stdout.writeln(
      'OK: password, offline recovery, object ID, content, password reset and tamper detection',
    );
  } else {
    throw ArgumentError('generate|check FILE, or bench MiB iterations lanes');
  }
}
