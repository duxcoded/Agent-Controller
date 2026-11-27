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
import 'package:pygg_sync/core/e2ee/pairing.dart';
import 'package:pygg_sync/core/e2ee/pinned_pcs.dart';
import 'package:pygg_sync/core/e2ee/signed.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/sessions/observed_session_detail.dart';

final key = 'd' * 64;
const approvalId = '7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d';
const deviceId = '0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e';
final config = RelayConfig('https://sync.example.com', 'a' * 64);

Map<String, Object?> raw({Object? remember, String tool = 'Bash', String provider = 'codex'}) => {
      'approvalId': approvalId, 'sessionKey': key, 'tool': tool, 'summary': 'npm test', 'provider': provider,
      'createdAt': DateTime.now().millisecondsSinceEpoch, 'expiresAt': DateTime.now().add(const Duration(minutes: 4)).millisecondsSinceEpoch,
      'remember': remember,
    };
const both = [
  {'scope': 'session', 'label': 'npm test … · this session'},
  {'scope': 'project', 'label': 'npm test … · pygg-test'},
];

class FakeApi extends ApprovalApi {
  final calls = <(bool, String?)>[];
  @override
  Future<void> decide(RelayConfig config, {required String deviceId, required String approvalId, required bool allow, Map<String, String>? answers, Approval? approval, String? remember, http.Client? client}) async =>
      calls.add((allow, remember));
}

class _Yes implements UserPresence {
  @override
  Future<bool> confirm(String reason) async => true;
}

void main() {
  test('remember options parse as the PC sent them, or not at all', () {
    final a = Approval.tryParse(raw(remember: both))!;
    expect(a.remember.map((o) => (o.scope, o.label)), [('session', 'npm test … · this session'), ('project', 'npm test … · pygg-test')]);
    expect(a.providerLabel, 'Codex');
    expect(Approval.tryParse(raw(provider: 'kiro'))!.providerLabel, isNot('Claude Code'));
    for (final bad in [
      [], [{'scope': 'global', 'label': 'x'}], [{'scope': 'session', 'label': ''}], [{'scope': 'session', 'label': 'x' * 161}],
      [{'scope': 'session', 'label': 'a\nb'}], [...both, {'scope': 'session', 'label': 'x'}], [both[0], both[0]],
    ]) {
      expect(Approval.tryParse(raw(remember: bad))!.remember, isEmpty, reason: jsonEncode(bad));
    }
  });

  test('unsigned PC: decide sends remember only with allow and an offered scope', () async {
    final sent = <Map<String, dynamic>>[];
    final client = MockClient((r) async {
      sent.add(jsonDecode(r.body) as Map<String, dynamic>);
      return http.Response('{"ok":true}', 200);
    });
    final a = Approval.tryParse(raw(remember: [both[1]]))!;
    await const ApprovalApi().decide(config, deviceId: deviceId, approvalId: approvalId, allow: true, approval: a, remember: 'project', client: client);
    expect(sent.single['remember'], 'project');
    expect(sent.single['behavior'], 'allow');
    for (final (allow, scope) in [(false, 'project'), (true, 'session')]) {
      await expectLater(const ApprovalApi().decide(config, deviceId: deviceId, approvalId: approvalId, allow: allow, approval: a, remember: scope, client: client),
          throwsA(isA<ApprovalFailure>()));
    }
    expect(sent, hasLength(1));
  });

  test('signed PC: remember goes inside the signed decide, digest unchanged', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final pc = await E2eeKeys.generate();
    await const PinnedPcStore().pin(deviceId, await pc.public());
    final sent = <Map<String, dynamic>>[];
    final client = MockClient((r) async {
      sent.add(jsonDecode(r.body) as Map<String, dynamic>);
      return http.Response(jsonEncode({'commandId': 'x'}), 202);
    });
    final api = ApprovalApi(signer: CommandSigner(pins: const PinnedPcStore(), keys: const E2eeKeyStore(), presence: _Yes()));
    final a = Approval.tryParse(raw(remember: both))!;
    await api.decide(config, deviceId: deviceId, approvalId: approvalId, allow: true, approval: a, remember: 'session', client: client);
    final env = sent.single;
    final d = uuidBytes(deviceId)!, c = uuidBytes(env['commandId'] as String)!, viewer = hexBytes(env['viewer'] as String);
    final inner = jsonDecode(utf8.decode(await pc.open(commandSealInfo(d, c, viewer), const [], unb64(env['ct'] as String)))) as Map<String, dynamic>;
    expect(inner['remember'], 'session');
    expect(inner['approvalDigest'], await approvalDigest(a));
  });

  Future<FakeApi> pump(WidgetTester tester, Approval approval) async {
    tester.view.physicalSize = const Size(1080, 8000);
    tester.view.devicePixelRatio = 2.75;
    addTearDown(tester.view.reset);
    final s = ObservedSession.fromJson({'sessionKey': key, 'status': 'waiting_approval', 'lastKnownStatus': 'waiting_approval', 'freshness': 'observed',
      'lastObservedAt': DateTime.now().millisecondsSinceEpoch, 'source': 'official_hook', 'pendingCount': 1, 'provider': 'codex', 'project': 'pygg-test'});
    final device = Device(id: deviceId, name: 'my-pc', online: true, platform: 'win32', providers: const {}, sessions: [s], approvals: [approval], away: const AwayState(on: true));
    final api = FakeApi();
    await tester.pumpWidget(ProviderScope(overrides: [
      configProvider.overrideWith((ref) => config),
      devicesProvider.overrideWith((ref) async => [device]),
      approvalApiProvider.overrideWithValue(api),
    ], child: MaterialApp(home: ObservedSessionDetailPage(deviceId: deviceId, sessionKey: key, initialTab: 1))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    return api;
  }

  testWidgets('Always allow… lists the PC options; picking one allows and remembers it', (tester) async {
    final api = await pump(tester, Approval.tryParse(raw(remember: both))!);
    await tester.ensureVisible(find.text('Always allow…'));
    await tester.tap(find.text('Always allow…'));
    await tester.pumpAndSettle();
    expect(find.text('npm test … · this session'), findsOneWidget);
    expect(find.textContaining('Phone › Always allowed'), findsOneWidget);
    await tester.tap(find.text('npm test … · pygg-test'));
    await tester.pumpAndSettle();
    expect(api.calls, [(true, 'project')]);
    expect(find.textContaining("won't ask again"), findsOneWidget);
  });

  testWidgets('no Always allow… without options', (tester) async {
    await pump(tester, Approval.tryParse(raw())!);
    expect(find.text('Always allow…'), findsNothing);
    expect(find.text('Allow'), findsWidgets);
  });
}
