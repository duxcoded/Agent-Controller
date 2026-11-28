import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/connection.dart';
import 'package:pygg_sync/core/e2ee/e2ee.dart';
import 'package:pygg_sync/core/e2ee/pairing.dart';
import 'package:pygg_sync/core/e2ee/pinned_pcs.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/session.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/devices/secure_pairing.dart';

final Map<String, dynamic> v = (jsonDecode(File('../../tests/fixtures/e2ee-vectors.json').readAsStringSync()) as Map<String, dynamic>)['pairing_v1'] as Map<String, dynamic>;
final token = 'b' * 64, other = 'c' * 64;
Device pc(String id, [String name = 'Workstation']) => Device(id: id, name: name, online: true, platform: 'win32', providers: const {});

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  group('QR v2', () {
    test('reads the shared vector: same offer as v1, plus the relay code and origin', () {
      final v1 = PairOffer.scan(v['qr'] as String)!, v2 = PairOffer.scan(v['qr_v2'] as String)!;
      expect(v1.relay, isNull);
      expect(v2.relay!.origin, v['qr_v2_relay_origin']);
      expect(v2.relay!.code, v['qr_v2_relay_code']);
      expect(v2.deviceId, v1.deviceId);
      expect(v2.pc, v1.pc);
      expect(v2.secret, v1.secret);
      expect(v2.nonce, v1.nonce);
      expect(v2.expires, v1.expires);
    });

    test('the pairing request is the same as for v1 (version byte stays 1)', () async {
      final keys = E2eeKeys.fromBytes(hexBytes(v['phone_secret_keys'] as String));
      final (skE, _) = await Hpke.deriveKeyPair(hexBytes(v['ephemeral_ikm'] as String));
      final body = await pairRequest(PairOffer.scan(v['qr_v2'] as String)!, keys, v['name'] as String, ephemeralSecret: skE);
      expect(hexString(body), v['body'], reason: 'byte for byte the v1 vector');
    });

    test('rejects a bad version byte, a short tail and an unsafe origin', () {
      final b = unb64((v['qr_v2'] as String).substring(pairQr2Prefix.length));
      String qr(List<int> bytes) => '$pairQr2Prefix${b64(bytes)}';
      expect(PairOffer.scan(qr([1, ...b.sublist(1)])), isNull);
      expect(PairOffer.scan(qr(b.sublist(0, b.length - 20))), isNull);
      final base = b.sublist(0, 137 + 32);
      for (final o in ['http://sync.example.com', 'https://sync.example.com/', 'https://a/b', 'https://x@y']) {
        expect(PairOffer.scan(qr([...base, ...utf8.encode(o)])), isNull, reason: o);
      }
      expect(PairOffer.scan(qr([...base, ...utf8.encode('https://relay.example:8443')]))!.relay!.origin, 'https://relay.example:8443');
      // A v1 prefix with v2 content is not accepted either.
      expect(PairOffer.scan('$pairQrPrefix${b64(b)}'), isNull);
    });
  });

  group('sign-out', () {
    test('clearSignedOut forgets the refused connection and its PCs, keeps other relays\' pins', () async {
      const store = PinnedPcStore();
      final keys = PublicKeys(hexBytes('11' * 32), hexBytes('22' * 32));
      final config = RelayConfig('https://sync.example.com', token);
      await const ConnectionVault().save(config);
      await store.pin('pc-1', keys, relay: 'https://sync.example.com');
      await store.pin('pc-old', keys);
      await store.pin('pc-2', keys, relay: 'https://other.example.com');
      await const FlutterSecureStorage().write(key: 'pygg_e2ee_keys_v1', value: 'phone keys');
      await clearSignedOut(config, notice: signedOutGeneric);
      expect(await const ConnectionVault().restore(), isNull);
      expect((await store.all()).keys.toSet(), {'pc-1', 'pc-old', 'pc-2'}, reason: 'one PC removing this phone must not drop the others');
      expect(await const FlutterSecureStorage().read(key: 'pygg_e2ee_keys_v1'), 'phone keys', reason: 'the phone keeps its own keys');
      expect(await const FlutterSecureStorage().read(key: signedOutNoticeKey), signedOutGeneric);
    });

    test('clearSignedOut never deletes a connection saved after the refused one', () async {
      final newer = RelayConfig('https://sync.example.com', other);
      await const ConnectionVault().save(newer);
      await clearSignedOut(RelayConfig('https://sync.example.com', token), notice: signedOutGeneric);
      expect((await const ConnectionVault().restore())!.token, other);
    });

    test('a signed_out push counts only once the relay refuses the login', () async {
      var calls = 0;
      final later = MockClient((_) async => http.Response('{}', ++calls < 3 ? 200 : 401));
      expect(await confirmSignedOut(RelayConfig('https://sync.example.com', token), client: later, wait: Duration.zero), isTrue);
      expect(calls, 3);
      final never = MockClient((_) async => http.Response('{}', 200));
      expect(await confirmSignedOut(RelayConfig('https://sync.example.com', token), client: never, wait: Duration.zero), isFalse);
      final offline = MockClient((_) async => throw const SocketException('down'));
      expect(await confirmSignedOut(RelayConfig('https://sync.example.com', token), client: offline, wait: Duration.zero), isFalse);
    });

    test('a 401 signs out, names the PC when it was the only one, and ignores older connections', () async {
      final config = RelayConfig('https://sync.example.com', token);
      final c = ProviderContainer(overrides: [configProvider.overrideWith((_) => config), rememberedProvider.overrideWith((_) => true)]);
      addTearDown(c.dispose);
      await c.read(sessionProvider).signedOut(RelayConfig('https://sync.example.com', other), devices: [pc('a')]);
      expect(c.read(configProvider), same(config), reason: 'a reply for another login changes nothing');
      await c.read(sessionProvider).signedOut(config, devices: [pc('a', 'Studio PC')]);
      expect(c.read(configProvider), isNull);
      expect(c.read(rememberedProvider), isFalse);
      expect(c.read(signedOutNoticeProvider), signedOutFrom('Studio PC'));
      expect(c.read(signedOutNoticeProvider), startsWith('This phone was removed from Studio PC'));
    });

    test('with several PCs the notice does not guess which one', () async {
      final config = RelayConfig('https://sync.example.com', token);
      final c = ProviderContainer(overrides: [configProvider.overrideWith((_) => config)]);
      addTearDown(c.dispose);
      await c.read(sessionProvider).signedOut(config, devices: [pc('a'), pc('b', 'Laptop')]);
      expect(c.read(signedOutNoticeProvider), signedOutGeneric);
    });
  });

  group('one-QR onboarding', () {
    Future<ProviderContainer> pump(WidgetTester tester, {RelayConfig? cfg, required List<(String, String)> claims}) async {
      tester.view.physicalSize = const Size(1080, 4000);
      tester.view.devicePixelRatio = 2.75;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(overrides: [
        configProvider.overrideWith((ref) => cfg),
        devicesProvider.overrideWith((ref) async => ref.watch(configProvider) == null ? const <Device>[] : [pc(v['device_id'] as String)]),
        viewerClaimProvider.overrideWithValue((o, c) async {
          claims.add((o, c));
          return RelayConfig(o, token);
        }),
      ], child: MaterialApp(home: Scaffold(body: Consumer(builder: (context, ref, _) =>
          TextButton(onPressed: () => openScannedFaceToFace(context, ref, PairOffer.scan(v['qr_v2'] as String)!), child: const Text('go')))))));
      return ProviderScope.containerOf(tester.element(find.text('go')));
    }

    Future<void> settle(WidgetTester tester) async {
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 800)));
      await tester.pump(const Duration(milliseconds: 400));
    }

    testWidgets('not connected: shows the relay, claims after Connect, saves it and goes to the review', (tester) async {
      final claims = <(String, String)>[];
      final c = await pump(tester, claims: claims);
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(find.text('Connect to this relay?'), findsOneWidget);
      expect(find.text(v['qr_v2_relay_origin'] as String), findsOneWidget);
      expect(claims, isEmpty, reason: 'nothing is sent before the user reviewed the relay');
      await tester.tap(find.text('Connect'));
      await settle(tester);
      expect(claims, [(v['qr_v2_relay_origin'], v['qr_v2_relay_code'])]);
      expect(c.read(configProvider)!.url, v['qr_v2_relay_origin']);
      expect(c.read(rememberedProvider), isTrue, reason: 'Remember is on');
      expect((await tester.runAsync(() => const ConnectionVault().restore()))!.url, v['qr_v2_relay_origin']);
      expect(find.text('Pair face to face'), findsOneWidget);
      expect(find.text(v['pc_fingerprint'] as String), findsOneWidget);
    });

    testWidgets('from Home: the pairing card goes away on connect, the review still opens, and Send posts /v1/pair', (tester) async {
      tester.view.physicalSize = const Size(1080, 4000);
      tester.view.devicePixelRatio = 2.75;
      addTearDown(tester.view.reset);
      final claims = <(String, String)>[], pairs = <(String, String)>[];
      var listed = 0;
      await tester.pumpWidget(ProviderScope(overrides: [
        // Like the real relay: the first list after connecting may not have the PC yet.
        devicesProvider.overrideWith((ref) async => ref.watch(configProvider) == null || listed++ == 0 ? const <Device>[] : [pc(v['device_id'] as String)]),
        viewerClaimProvider.overrideWithValue((o, c) async {
          claims.add((o, c));
          return RelayConfig(o, token);
        }),
        remoteApiProvider.overrideWithValue(_RecordingApi(pairs)),
      ], child: MaterialApp(home: Scaffold(body: Consumer(builder: (context, ref, _) =>
          // Home: the card that started the scan is replaced once connected.
          ref.watch(configProvider) == null
              ? Consumer(builder: (context, ref, _) => TextButton(onPressed: () => openScannedFaceToFace(context, ref, PairOffer.scan(v['qr_v2'] as String)!), child: const Text('go')))
              : const Text('Dashboard'))))));
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect'));
      for (var i = 0; i < 6 && find.text('Send to the PC').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 600)));
        await tester.pump(const Duration(milliseconds: 400));
      }
      expect(claims, hasLength(1));
      expect(find.text('Dashboard', skipOffstage: false), findsOneWidget, reason: 'the card that started it is gone');
      expect(find.text('Send to the PC'), findsOneWidget, reason: 'the review opened anyway');
      await tester.tap(find.text('Send to the PC'));
      for (var i = 0; i < 6 && pairs.isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(pairs.single.$1, v['device_id']);
      expect(pairs.single.$2, isNotEmpty);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Check that your PC shows this number:'), findsOneWidget);
    });

    testWidgets('already on that relay: no claim, straight to the review', (tester) async {
      final claims = <(String, String)>[];
      await pump(tester, cfg: RelayConfig(v['qr_v2_relay_origin'] as String, other), claims: claims);
      await tester.tap(find.text('go'));
      await settle(tester);
      expect(claims, isEmpty);
      expect(find.text('Pair face to face'), findsOneWidget);
    });

    testWidgets('on another relay: asks before switching; Cancel keeps the current one', (tester) async {
      final claims = <(String, String)>[];
      final c = await pump(tester, cfg: RelayConfig('https://old.example.com', other), claims: claims);
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(find.text('Switch to another relay?'), findsOneWidget);
      expect(find.textContaining('old.example.com'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(claims, isEmpty);
      expect(c.read(configProvider)!.url, 'https://old.example.com');
    });
  });
}

class _RecordingApi extends RemoteApi {
  _RecordingApi(this.pairs);
  final List<(String, String)> pairs;
  @override
  Future<void> pair(RelayConfig config, {required String deviceId, required String request, http.Client? client}) async => pairs.add((deviceId, request));
}
