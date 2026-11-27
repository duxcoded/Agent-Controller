import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/e2ee/pairing.dart';
import 'package:pygg_sync/core/e2ee/pinned_pcs.dart';
import 'package:pygg_sync/core/e2ee/e2ee.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/devices/secure_pairing.dart';

final Map<String, dynamic> v = (jsonDecode(File('../../tests/fixtures/e2ee-vectors.json').readAsStringSync()) as Map<String, dynamic>)['pairing_v1'] as Map<String, dynamic>;
const config = RelayConfig('https://relay.example', 't');

Device pc(String id, {bool signed = false}) => Device(id: id, name: 'Workstation', online: true, platform: 'win32', providers: const {}, signed: signed);

Future<void> pump(WidgetTester tester, {RelayConfig? cfg, List<Device> devices = const [], required Widget Function(BuildContext, WidgetRef) child}) async {
  tester.view.physicalSize = const Size(1080, 4000);
  tester.view.devicePixelRatio = 2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(overrides: [
    configProvider.overrideWith((ref) => cfg),
    devicesProvider.overrideWith((ref) async => devices),
  ], child: MaterialApp(home: Scaffold(body: Consumer(builder: (context, ref, _) {
    ref.watch(devicesProvider);
    return child(context, ref);
  })))));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
  await tester.pump();
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('a heartbeat with signed: true marks the PC', () {
    Device parse(Map<String, Object?> extra) => Device.fromJson({'deviceId': v['device_id'], 'name': 'pc', 'online': true, 'platform': 'win32', 'providers': const [], ...extra});
    expect(parse({'signed': true}).signed, isTrue);
    expect(parse({}).signed, isFalse);
  });

  testWidgets('a face-to-face QR scanned before connecting says what to do first', (tester) async {
    final offer = PairOffer.scan(v['qr'] as String)!;
    await pump(tester, child: (context, ref) => TextButton(onPressed: () => openScannedFaceToFace(context, ref, offer), child: const Text('go')));
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('This is a PC\'s face-to-face code'), findsOneWidget);
    expect(find.textContaining('Connect to your relay first'), findsOneWidget);
  });

  testWidgets('a face-to-face QR for a PC this relay does not list is explained', (tester) async {
    final offer = PairOffer.scan(v['qr'] as String)!;
    await pump(tester, cfg: config, devices: [pc('0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e')],
        child: (context, ref) => TextButton(onPressed: () => openScannedFaceToFace(context, ref, offer), child: const Text('go')));
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('This PC is not on your relay'), findsOneWidget);
  });

  testWidgets('a face-to-face QR for a listed PC continues with that PC\'s pairing', (tester) async {
    final offer = PairOffer.scan(v['qr'] as String)!;
    await pump(tester, cfg: config, devices: [pc(v['device_id'] as String)],
        child: (context, ref) => TextButton(onPressed: () => openScannedFaceToFace(context, ref, offer), child: const Text('go')));
    await tester.tap(find.text('go'));
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 800)));
    await tester.pump(const Duration(milliseconds: 400));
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
