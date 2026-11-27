import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/e2ee/e2ee.dart';
import 'package:pygg_sync/core/e2ee/pairing.dart';
import 'package:pygg_sync/core/e2ee/signed.dart';
import 'package:pygg_sync/core/models.dart';

/// Shared signed_v1 vector: every envelope is accepted by the PC's signed::open.
final Map<String, dynamic> v = (jsonDecode(File('../../tests/fixtures/e2ee-vectors.json').readAsStringSync()) as Map<String, dynamic>)['signed_v1'] as Map<String, dynamic>;

/// The PC's checks (signed::open), for round trips.
Future<Map<String, dynamic>> pcOpen(E2eeKeys pc, Map<String, Object> env) async {
  final d = uuidBytes(env['deviceId'] as String)!, c = uuidBytes(env['commandId'] as String)!;
  final viewer = hexBytes(env['viewer'] as String);
  final ct = unb64(env['ct'] as String);
  await verify(viewer, await commandSigMessage(d, c, env['type'] as String, env['createdAt'] as int, env['expires'] as int, viewer, ct), unb64(env['sig'] as String));
  final inner = jsonDecode(utf8.decode(await pc.open(commandSealInfo(d, c, viewer), const [], ct))) as Map<String, dynamic>;
  for (final k in ['commandId', 'type', 'createdAt', 'expires']) {
    if (inner[k] != env[k]) throw StateError('inner $k differs');
  }
  return inner;
}

void main() {
  final pc = E2eeKeys.fromBytes(hexBytes(v['pc_secret_keys'] as String));
  final phone = E2eeKeys.fromBytes(hexBytes(v['phone_secret_keys'] as String));

  test('approvalDigest reproduces the vector', () async {
    final a = Approval.tryParse({
      ...(v['approval'] as Map<String, dynamic>),
      'createdAt': 1800000000000,
      'expiresAt': 1800000300000,
    })!;
    expect(await approvalDigest(a), v['approval_digest']);
  });

  test('every signed_v1 command: sig_message, sig and ct byte for byte', () async {
    final pcX = (await pc.public()).x25519;
    for (final cmd in (v['commands'] as List).cast<Map<String, dynamic>>()) {
      final env = cmd['envelope'] as Map<String, dynamic>;
      final innerBytes = utf8.encode(cmd['inner_json'] as String);
      final (skE, _) = await Hpke.deriveKeyPair(hexBytes(cmd['ephemeral_ikm'] as String));
      final sealed = await sealCommand(
        deviceId: env['deviceId'] as String, pcX25519: pcX, phone: phone, commandId: env['commandId'] as String,
        type: cmd['kind'] as String, createdAt: env['createdAt'] as int, expires: env['expires'] as int,
        innerJson: innerBytes, ephemeralSecret: skE,
      );
      expect(hexString(sealed.sigMessage), cmd['sig_message'], reason: '${cmd['kind']} sig_message');
      expect(sealed.envelope, env, reason: '${cmd['kind']} envelope (ct, sig, viewer)');
      // Building the inner JSON from fields gives the same bytes as Rust.
      final fields = Map<String, Object?>.from(jsonDecode(cmd['inner_json'] as String) as Map)..removeWhere((k, _) => const {'commandId', 'type', 'createdAt', 'expires'}.contains(k));
      final rebuilt = await sealCommand(
        deviceId: env['deviceId'] as String, pcX25519: pcX, phone: phone, commandId: env['commandId'] as String,
        type: cmd['kind'] as String, createdAt: env['createdAt'] as int, expires: env['expires'] as int,
        fields: fields, ephemeralSecret: skE,
      );
      expect(utf8.decode(rebuilt.inner), cmd['inner_json'], reason: '${cmd['kind']} inner JSON');
      expect(await pcOpen(pc, sealed.envelope), jsonDecode(cmd['inner_json'] as String));
    }
  });

  test('a fresh command round-trips; tampering is caught', () async {
    final pcX = (await pc.public()).x25519;
    final s = await sealCommand(deviceId: v['device_id'] as String, pcX25519: pcX, phone: phone, commandId: '6a1d2c3b-0000-4000-8000-0000000000ff',
        type: 'start', createdAt: 1800000000000, fields: {'workspaceId': 'ws-1', 'prompt': 'Run the tests'});
    expect(s.envelope['expires'], 1800000000000 + 120000);
    expect((await pcOpen(pc, s.envelope))['prompt'], 'Run the tests');
    Future<void> bad(Map<String, Object> e) => expectLater(pcOpen(pc, e), throwsA(anything));
    await bad({...s.envelope, 'type': 'stop'});
    await bad({...s.envelope, 'expires': 1800000999999});
    await bad({...s.envelope, 'commandId': '6a1d2c3b-0000-4000-8000-0000000000fe'});
    final other = await E2eeKeys.generate();
    await bad({...s.envelope, 'viewer': hexString((await other.public()).ed25519)});
    final ct = unb64(s.envelope['ct'] as String)..[40] ^= 1;
    await bad({...s.envelope, 'ct': b64(ct)});
    await expectLater(pcOpen(other, s.envelope), throwsA(anything), reason: 'only the PC opens it');
  });

  test('canonical JSON sorts keys at every level', () {
    expect(canonicalJson({'b': 1, 'a': {'d': [{'z': 1, 'y': 2}], 'c': null}}), '{"a":{"c":null,"d":[{"y":2,"z":1}]},"b":1}');
  });

  test('which commands need the user present', () {
    for (final t in ['start', 'prompt', 'enqueue', 'continue']) {
      expect(needsPresence(t, const {}), isTrue, reason: t);
    }
    expect(needsPresence('decide', const {'behavior': 'allow'}), isTrue);
    expect(needsPresence('decide', const {'behavior': 'deny'}), isFalse);
    expect(needsPresence('away', const {'on': false}), isTrue);
    expect(needsPresence('away', const {'on': true}), isFalse);
    for (final t in ['stop', 'cancel', 'move', 'pause', 'resume', 'diff', 'transcript']) {
      expect(needsPresence(t, const {}), isFalse, reason: t);
    }
  });
}
