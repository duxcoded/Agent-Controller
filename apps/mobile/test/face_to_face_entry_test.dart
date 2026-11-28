import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/e2ee/pairing.dart';
import 'package:pygg_sync/core/e2ee/pinned_pcs.dart';
import 'package:pygg_sync/core/e2ee/e2ee.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/session.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/devices/secure_pairing.dart';

final Map<String, dynamic> v = (jsonDecode(File('../../tests/fixtures/e2ee-vectors.json').readAsStringSync()) as Map<String, dynamic>)['pairing_v1'] as Map<String, dynamic>;
const config = RelayConfig('https://relay.example', 't');

Device pc(String id, {bool signed = false}) => Device(id: id, name: 'Workstation', online: true, platform: 'win32', providers: const {}, signed: signed);

Future<void> pump(WidgetTester tester, {RelayConfig? cfg, List<Device> devices = const [], RemoteApi? api, List<Override> more = const [], required Widget Function(BuildContext, WidgetRef) child}) async {
  tester.view.physicalSize = const Size(1080, 4000);
  tester.view.devicePixelRatio = 2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(overrides: [
    configProvider.overrideWith((ref) => cfg),
    devicesProvider.overrideWith((ref) async => devices),
    if (api != null) remoteApiProvider.overrideWithValue(api),
    ...more,
  ], child: MaterialApp(home: Scaffold(body: Consumer(builder: (context, ref, _) {
    ref.watch(devicesProvider);
    return child(context, ref);
  })))));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
  await tester.pump();
}

class _Mailbox extends RemoteApi {
  _Mailbox(this.notOnRelay, {this.knownToken});
  final bool notOnRelay;
  /// Only this login's tenant has the PC (null: every login, unless notOnRelay).
  final String? knownToken;
  final sentTo = <String>[], tokens = <String>[];
  @override
  Future<void> pair(RelayConfig config, {required String deviceId, required String request, http.Client? client}) async {
    sentTo.add(deviceId);
    tokens.add(config.token);
    if (notOnRelay || (knownToken != null && config.token != knownToken)) throw const PcNotOnRelay();
  }
}

/// Real async work (key generation, storage) runs outside the fake clock.
Future<void> settle(WidgetTester tester, Finder until) async {
  for (var i = 0; i < 40 && until.evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('a heartbeat with signed: true marks the PC', () {
    Device parse(Map<String, Object?> extra) => Device.fromJson({'deviceId': v['device_id'], 'name': 'pc', 'online': true, 'platform': 'win32', 'providers': const [], ...extra});
    expect(parse({'signed': true}).signed, isTrue);
    expect(parse({}).signed, isFalse);
  });

  testWidgets('a QR without a relay code, scanned before connecting, says to show a new QR', (tester) async {
    final offer = PairOffer.scan(v['qr'] as String)!;
    await pump(tester, child: (context, ref) => TextButton(onPressed: () => openScannedFaceToFace(context, ref, offer), child: const Text('go')));
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('This QR has no relay code'), findsOneWidget);
    expect(find.textContaining('click Add a phone again'), findsOneWidget);
  });

  // A PC that already trusts other phones is hidden from a new phone until it
  // trusts that one too, so the QR alone is enough to send the request.
  for (final notOnRelay in [false, true]) {
    testWidgets('a QR for a PC this phone cannot see yet still pairs (relay 404: ${notOnRelay ? 'explained' : 'none'})', (tester) async {
      final offer = PairOffer.scan(v['qr'] as String)!;
      final api = _Mailbox(notOnRelay);
      await pump(tester, cfg: config, devices: [pc('0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e')], api: api,
          child: (context, ref) => TextButton(onPressed: () => openScannedFaceToFace(context, ref, offer), child: const Text('go')));
      await tester.tap(find.text('go'));
      await settle(tester, find.text(v['pc_fingerprint'] as String));
      expect(find.text('This PC is not on your relay'), findsNothing);
      expect(find.text(v['pc_fingerprint'] as String), findsOneWidget, reason: 'the review screen');
      await tester.tap(find.text('Send to the PC'));
      await settle(tester, notOnRelay ? find.textContaining('This PC is not on your relay') : find.text('Waiting for the PC'));
      expect(api.sentTo, [v['device_id']]);
      if (notOnRelay) {
        expect(find.textContaining('This PC is not on your relay'), findsOneWidget);
      } else {
        expect(find.text('Waiting for the PC'), findsOneWidget);
        expect(find.textContaining('Pygg Sync on your PC asks'), findsOneWidget);
      }
    });
  }

  testWidgets("same relay, other login: the QR's relay code switches this phone to the PC's login and sends again", (tester) async {
    final offer = PairOffer.scan(v['qr_v2'] as String)!;
    final origin = v['qr_v2_relay_origin'] as String;
    final old = RelayConfig(origin, 'a' * 64), next = RelayConfig(origin, 'd' * 64);
    final claimed = <String>[];
    final api = _Mailbox(false, knownToken: next.token);
    await pump(tester, cfg: old, api: api, more: [
      viewerClaimProvider.overrideWithValue((o, c) async {
        claimed.add(c);
        return next;
      }),
    ], child: (context, ref) => TextButton(onPressed: () => openScannedFaceToFace(context, ref, offer), child: const Text('go')));
    await tester.tap(find.text('go'));
    await settle(tester, find.text(v['pc_fingerprint'] as String));
    expect(claimed, isEmpty, reason: 'same relay: nothing claimed before the PC says it does not know this login');
    await tester.tap(find.text('Send to the PC'));
    await settle(tester, find.text("Use the PC's login?"));
    await tester.tap(find.text('Switch and send'));
    await settle(tester, find.text('Waiting for the PC'));
    expect(claimed, [v['qr_v2_relay_code']]);
    expect(api.tokens, [old.token, next.token]);
    expect(ProviderScope.containerOf(tester.element(find.text('Waiting for the PC'))).read(configProvider)?.token, next.token);
  });

  testWidgets('a face-to-face QR for a listed PC continues with that PC\'s pairing', (tester) async {
    final offer = PairOffer.scan(v['qr'] as String)!;
    await pump(tester, cfg: config, devices: [pc(v['device_id'] as String)],
        child: (context, ref) => TextButton(onPressed: () => openScannedFaceToFace(context, ref, offer), child: const Text('go')));
    await tester.tap(find.text('go'));
    await settle(tester, find.text(v['pc_fingerprint'] as String));
    expect(find.text('Pair face to face'), findsOneWidget, reason: 'the review screen');
    expect(find.text(v['pc_fingerprint'] as String), findsOneWidget);
  });

  testWidgets('Home asks to pair with a PC that requires signed commands, until it is pinned', (tester) async {
    final signed = pc(v['device_id'] as String, signed: true);
    await pump(tester, cfg: config, devices: [signed, pc('0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e')],
        child: (context, ref) => FaceToFacePrompts(devices: [signed, pc('0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e')]));
    expect(find.text('Pair with Workstation face to face'), findsOneWidget);
    await tester.runAsync(() async => const PinnedPcStore().pin(signed.id, PublicKeys(hexBytes('11' * 32), hexBytes('22' * 32))));
    final container = ProviderScope.containerOf(tester.element(find.byType(FaceToFacePrompts)));
    container.invalidate(pinnedPcsProvider);
    await tester.pump();
    await tester.runAsync(() => container.read(pinnedPcsProvider.future));
    await tester.pump();
    expect(find.text('Pair with Workstation face to face'), findsNothing);
  });
}
