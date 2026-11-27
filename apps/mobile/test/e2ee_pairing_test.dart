import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/e2ee/key_store.dart';
import 'package:pygg_sync/features/devices/secure_pairing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/e2ee/e2ee.dart';
import 'package:pygg_sync/core/e2ee/pairing.dart';
import 'package:pygg_sync/core/e2ee/pinned_pcs.dart';

/// Shared pairing_v1 vector, made and accepted by the PC's own code
/// (native/agent/examples/pairing_vector.rs). Never edit it to make Dart pass.
final Map<String, dynamic> _all = jsonDecode(File('../../tests/fixtures/e2ee-vectors.json').readAsStringSync()) as Map<String, dynamic>;
final Map<String, dynamic> v = {
  ..._all['pairing_v1'] as Map<String, dynamic>,
  'device': (_all['pairing_v1'] as Map)['device_id'],
  'pc_secret': (_all['pairing_v1'] as Map)['pc_secret_keys'],
  'phone_secret': (_all['pairing_v1'] as Map)['phone_secret_keys'],
  'request': (_all['pairing_v1'] as Map)['body'],
};

/// The PC's checks (`Pairing::receive`), for tests: returns (name, phone keys) or throws.
Future<(String, PublicKeys)> pcReceive(E2eeKeys pc, PairOffer offer, List<int> data) async {
  final f = unframe('pygg-sync pair-req v1', data, 4);
  if (hexString(f[0]) != hexString(offer.nonce)) throw const E2eeError(E2eeErrorKind.input);
  final inner = unframe('pygg-sync pair-inner v1', await pc.open(pairSealInfo(offer.device, offer.nonce), const [], f[1]), 3);
  final name = utf8.decode(inner[0]);
  final phone = PublicKeys(inner[1], inner[2]);
  final t = pairTranscript(offer, phone, inner[0]);
  if (!await pairMacOk(offer.secret, t, f[2])) throw const E2eeError(E2eeErrorKind.signature);
  await verify(phone.ed25519, frame('pygg-sync pair-sig v1', [t]), f[3]);
  return (name, phone);
}

void main() {
  pairUiTests();
  final pc = E2eeKeys.fromBytes(hexBytes(v['pc_secret'] as String));
  final phone = E2eeKeys.fromBytes(hexBytes(v['phone_secret'] as String));
  final name = v['name'] as String;

  test('reads the QR the PC shows', () async {
    final offer = PairOffer.scan(v['qr'] as String)!;
    expect(offer.deviceId, v['device']);
    expect(offer.pc, await pc.public());
    expect(offer.expires, v['expires']);
    expect(hexString(offer.secret), v['secret']);
    expect(hexString(offer.nonce), v['nonce']);
    expect(await fingerprint(offer.pc), v['pc_fingerprint']);
    expect(await fingerprint(await phone.public()), v['phone_fingerprint']);
    expect(PairOffer.scan('pygg-sync:pair:1:AAAA'), isNull);
    expect(PairOffer.scan('pygg-sync:pair:2:${(v['qr'] as String).substring(pairQrPrefix.length)}'), isNull);
    expect(PairOffer.scan('https://example.com'), isNull);
    expect(PairOffer.scan('${v['qr']}!'), isNull);
  });

  test('reproduces the whole pairing_v1 request byte for byte', () async {
    final offer = PairOffer.scan(v['qr'] as String)!;
    final p = await phone.public();
    final t = pairTranscript(offer, p, utf8.encode(name));
    expect(hexString(t), v['transcript']);
    expect(hexString(pairSealInfo(offer.device, offer.nonce)), v['seal_info']);
    expect(hexString(frame('pygg-sync pair-inner v1', [utf8.encode(name), p.x25519, p.ed25519])), v['inner']);
    expect(hexString(await pairMac(offer.secret, t)), v['mac']);
    expect(hexString(await phone.sign(frame('pygg-sync pair-sig v1', [t]))), v['sig']);
    final (skE, _) = await Hpke.deriveKeyPair(hexBytes(v['ephemeral_ikm'] as String));
    final body = await pairRequest(offer, phone, name, ephemeralSecret: skE);
    expect(hexString(unframe('pygg-sync pair-req v1', body, 4)[1]), v['sealed']);
    expect(hexString(body), v['body']);
    expect(b64(body), v['body_base64url']);
  });

  test('opens a request made by the Rust code and reproduces its MAC and signature', () async {
    final offer = PairOffer.scan(v['qr'] as String)!;
    final rust = hexBytes(v['request'] as String);
    final (gotName, gotKeys) = await pcReceive(pc, offer, rust);
    expect(gotName, name);
    expect(gotKeys, await phone.public());

    final mine = await pairRequest(offer, phone, name);
    final r = unframe('pygg-sync pair-req v1', rust, 4), d = unframe('pygg-sync pair-req v1', mine, 4);
    expect(hexString(d[0]), hexString(r[0]), reason: 'nonce');
    expect(hexString(d[2]), hexString(r[2]), reason: 'MAC, byte for byte');
    expect(hexString(d[3]), hexString(r[3]), reason: 'signature, byte for byte');
    final info = pairSealInfo(offer.device, offer.nonce);
    expect(hexString(await pc.open(info, const [], d[1])), hexString(await pc.open(info, const [], r[1])), reason: 'same sealed content');
    expect(b64(mine).length, lessThanOrEqualTo(2048), reason: 'fits the relay mailbox');
  });

  test('a relay that swaps keys, renames the phone or guesses the secret is caught', () async {
    final offer = PairOffer.scan(v['qr'] as String)!;
    final real = await pairRequest(offer, phone, name);
    final f = unframe('pygg-sync pair-req v1', real, 4);
    final relay = await E2eeKeys.generate();
    final info = pairSealInfo(offer.device, offer.nonce);
    Future<Uint8List> reseal(List<int> n, PublicKeys k) async => frame('pygg-sync pair-req v1', [
          f[0], await Hpke.seal(offer.pc.x25519, info, const [], frame('pygg-sync pair-inner v1', [n, k.x25519, k.ed25519])), f[2], f[3],
        ]);
    await expectLater(pcReceive(pc, offer, await reseal(utf8.encode(name), await relay.public())), throwsA(isA<E2eeError>()), reason: 'swapped keys');
    await expectLater(pcReceive(pc, offer, await reseal(utf8.encode('Attacker'), await phone.public())), throwsA(isA<E2eeError>()), reason: 'renamed');
    final guessed = PairOffer(device: offer.device, pc: offer.pc, secret: Uint8List(32), nonce: offer.nonce, expires: offer.expires);
    await expectLater(pcReceive(pc, offer, await pairRequest(guessed, relay, name)), throwsA(isA<E2eeError>()), reason: 'guessed secret');
    expect((await pcReceive(pc, offer, real)).$1, name, reason: 'the untouched request still works');
  });

  test('phone names follow the PC rules', () {
    expect(validPhoneName('  Pixel 8  '), 'Pixel 8');
    expect(validPhoneName('   '), isNull);
    expect(validPhoneName('a' * 65), isNull);
    expect(validPhoneName('a' * 64), 'a' * 64);
    expect(validPhoneName('bad\nname'), isNull);
    expect(validPhoneName('Điện thoại của Nam'), 'Điện thoại của Nam');
  });

  test('an expired QR says so', () {
    final offer = PairOffer.scan(v['qr'] as String)!;
    expect(offer.expired(now: DateTime.fromMillisecondsSinceEpoch(offer.expires - 1)), isFalse);
    expect(offer.expired(now: DateTime.fromMillisecondsSinceEpoch(offer.expires)), isTrue);
  });

  test('pinned PC keys: fresh, the same, or changed; forgetting removes them', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const store = PinnedPcStore();
    final keys = await pc.public();
    expect(await store.check('d1', keys), PinCheck.fresh);
    await store.pin('d1', keys);
    expect(await store.check('d1', keys), PinCheck.same);
    expect(await store.check('d1', await phone.public()), PinCheck.changed);
    expect((await store.all())['d1']!.keys, keys);
    await store.forget('d1');
    expect(await store.all(), isEmpty);
  });
}

class _FakeRemote extends RemoteApi {
  final sent = <(String, String)>[];
  @override
  Future<void> pair(RelayConfig config, {required String deviceId, required String request, http.Client? client}) async => sent.add((deviceId, request));
}

Future<_FakeRemote> pumpPair(WidgetTester tester, PairOffer offer) async {
  final api = _FakeRemote();
  tester.view.physicalSize = const Size(1080, 4000);
  tester.view.devicePixelRatio = 2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(overrides: [
    configProvider.overrideWith((ref) => const RelayConfig('https://relay.example', 't')),
    remoteApiProvider.overrideWithValue(api),
  ], child: MaterialApp(home: SecurePairPage(deviceId: offer.deviceId, deviceName: 'Workstation', initialOffer: offer,
      now: () => DateTime.fromMillisecondsSinceEpoch(offer.expires - 60000)))));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 600)));
  await tester.pump();
  return api;
}

void pairUiTests() {
  testWidgets('review shows both fingerprints; sending posts a request the PC accepts and pins the PC', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final offer = PairOffer.scan(v['qr'] as String)!;
    final api = await pumpPair(tester, offer);
    expect(find.text(v['pc_fingerprint'] as String), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Pixel 8');
    await tester.tap(find.text('Send to the PC'));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 800)));
    await tester.pump();
    expect(find.text('Check that your PC shows this number:'), findsOneWidget);
    expect(api.sent.single.$1, v['device']);
    final pc = E2eeKeys.fromBytes(hexBytes(v['pc_secret'] as String));
    expect(offer.secret.every((b) => b == 0), isTrue, reason: 'the QR secret is wiped once sent');
    final pcSide = PairOffer.scan(v['qr'] as String)!;
    final (name, keys) = (await tester.runAsync(() => pcReceive(pc, pcSide, unb64(api.sent.single.$2))))!;
    expect(name, 'Pixel 8');
    final mine = (await tester.runAsync(() async => (await const E2eeKeyStore().load())!.public()))!;
    expect(keys, mine);
    expect(find.text((await tester.runAsync(() => fingerprint(mine)))!), findsOneWidget, reason: 'the phone fingerprint the PC shows');
    final pinned = (await tester.runAsync(() => const PinnedPcStore().all()))!;
    expect(pinned[offer.deviceId]!.keys, offer.pc);
    expect(pinned[offer.deviceId]!.mode, 'required');
  });

  testWidgets('a changed PC key must be confirmed before sending', (tester) async {
    final offer = PairOffer.scan(v['qr'] as String)!;
    FlutterSecureStorage.setMockInitialValues({});
    final other = (await tester.runAsync(() async => (await E2eeKeys.generate()).public()))!;
    await tester.runAsync(() => const PinnedPcStore().pin(offer.deviceId, other));
    final api = await pumpPair(tester, offer);
    expect(find.text('This PC\'s key changed'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Send to the PC')).onPressed, isNull);
    await tester.tap(find.text('I reinstalled Pygg Sync on this PC'));
    await tester.pump();
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Send to the PC')).onPressed, isNotNull);
    expect(api.sent, isEmpty);
  });
}
