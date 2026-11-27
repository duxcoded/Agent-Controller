import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/e2ee/command_signer.dart';
import 'package:pygg_sync/core/e2ee/e2ee.dart';
import 'package:pygg_sync/core/e2ee/key_store.dart';
import 'package:pygg_sync/core/e2ee/pinned_pcs.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/features/devices/secure_pairing.dart';

const id = '5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f', me = '9f72ea0cf49536e3', someone = '0123456789abcdef';
Device pc({bool signed = true, List<String>? trusted}) =>
    Device(id: id, name: 'Workstation', online: true, platform: 'win32', providers: const {}, signed: signed, trustedPhones: trusted);
Device parse(Object? trusted) => Device.fromJson({'deviceId': id, 'name': 'pc', 'online': true, 'platform': 'win32', 'providers': const [], 'signed': true, 'trustedPhones': trusted});

class _Yes implements UserPresence {
  @override
  Future<bool> confirm(String reason) async => true;
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('the short id is the first 8 bytes of SHA-256 of the Ed25519 key', () async {
    expect(await phoneShortId(PublicKeys(hexBytes('11' * 32), hexBytes('22' * 32))), me);
  });

  test('trustedPhones: parsed when well formed, otherwise treated as missing', () {
    expect(parse([me, someone]).trustedPhones, [me, someone]);
    expect(parse(<String>[]).trustedPhones, isEmpty);
    expect(parse(null).trustedPhones, isNull);
    expect(parse(['NOTHEX0123456789']).trustedPhones, isNull);
    expect(parse(List.filled(11, me)).trustedPhones, isNull);
  });

  test('only a signed PC that lists its phones can say it no longer trusts this one', () {
    expect(pcTrustsPhone(pc(trusted: [me]), me), isTrue);
    expect(pcTrustsPhone(pc(trusted: [someone]), me), isFalse);
    expect(pcTrustsPhone(pc(trusted: const []), me), isFalse);
    expect(pcTrustsPhone(pc(trusted: null), me), isTrue, reason: 'older PC: today\'s behaviour');
    expect(pcTrustsPhone(pc(signed: false, trusted: [someone]), me), isTrue);
  });

  Future<void> pumpPrompts(WidgetTester tester, Device d, {bool pinned = true, DateTime? pinnedAt}) async {
    if (pinned) await tester.runAsync(() => const PinnedPcStore().pin(id, PublicKeys(hexBytes('33' * 32), hexBytes('44' * 32)), now: pinnedAt ?? DateTime.now().subtract(const Duration(days: 1))));
    await tester.pumpWidget(ProviderScope(overrides: [phoneShortIdProvider.overrideWith((_) async => me)],
        child: MaterialApp(home: Scaffold(body: FaceToFacePrompts(devices: [d])))));
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
    }
  }

  testWidgets('pinned, but the PC removed this phone: Home asks to pair again', (tester) async {
    await pumpPrompts(tester, pc(trusted: [someone]));
    expect(find.text('Pair with Workstation face to face'), findsOneWidget);
    expect(find.textContaining('This PC does not trust this phone'), findsOneWidget);
    expect(find.text('Scan the QR'), findsOneWidget);
  });

  testWidgets('a request sent minutes ago that the PC has not accepted: Home says it waits', (tester) async {
    await pumpPrompts(tester, pc(trusted: [someone]), pinnedAt: DateTime.now());
    expect(find.text('Waiting for Workstation'), findsOneWidget);
    expect(find.textContaining('It matches, add'), findsOneWidget);
    expect(find.text('Scan a new QR'), findsOneWidget);
  });

  testWidgets("pinned but unverifiable: Home says Can't verify and offers the scan", (tester) async {
    await pumpPrompts(tester, Device(id: id, name: 'Workstation', online: true, platform: 'win32', providers: const {}, signed: true, privacy: 'unverified'));
    expect(find.text("Can't verify Workstation"), findsOneWidget);
    expect(find.text('Scan the QR'), findsOneWidget);
  });

  testWidgets('not pinned yet: the card shows (as before)', (tester) async {
    await pumpPrompts(tester, pc(trusted: [someone]), pinned: false);
    expect(find.text('Pair with Workstation face to face'), findsOneWidget);
    expect(find.textContaining('no longer trusts'), findsNothing);
  });

  testWidgets('pinned and still listed, or an older PC without a list: no card', (tester) async {
    await pumpPrompts(tester, pc(trusted: [someone, me]));
    expect(find.text('Pair with Workstation face to face'), findsNothing);
    await pumpPrompts(tester, pc(trusted: null));
    expect(find.text('Pair with Workstation face to face'), findsNothing);
  });

  test('no signed command goes to a PC that no longer trusts this phone', () async {
    final pcKeys = await E2eeKeys.generate();
    await const PinnedPcStore().pin(id, await pcKeys.public());
    final sent = <String>[];
    final client = MockClient((r) async {
      sent.add(r.url.path);
      return http.Response(jsonEncode({'commandId': 'x'}), 202);
    });
    final config = RelayConfig('https://relay.example', 'a' * 64);
    final distrusted = RemoteApi(signer: CommandSigner(pins: const PinnedPcStore(), keys: const E2eeKeyStore(), presence: _Yes(), distrusts: (_) async => true));
    await expectLater(distrusted.stop(config, deviceId: id, managedId: 'm1', client: client),
        throwsA(isA<ApprovalFailure>().having((e) => e.message, 'message', contains('no longer trusts this phone'))));
    expect(sent, isEmpty);
    final trusted = RemoteApi(signer: CommandSigner(pins: const PinnedPcStore(), keys: const E2eeKeyStore(), presence: _Yes(), distrusts: (_) async => false));
    await trusted.stop(config, deviceId: id, managedId: 'm1', client: client);
    expect(sent, ['/v1/commands']);
  });
}
