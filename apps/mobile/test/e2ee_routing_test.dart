import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:local_auth/local_auth.dart';
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/e2ee/command_signer.dart';
import 'package:pygg_sync/core/e2ee/e2ee.dart';
import 'package:pygg_sync/core/e2ee/key_store.dart';
import 'package:pygg_sync/core/e2ee/pairing.dart';
import 'package:pygg_sync/core/e2ee/pinned_pcs.dart';
import 'package:pygg_sync/core/e2ee/signed.dart';
import 'package:pygg_sync/core/models.dart';

const paired = '5f0c3c1e-8a5b-4c1d-9c2e-0a1b2c3d4e5f', plain = '0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e';
final config = RelayConfig('https://relay.example', List.filled(64, 'a').join());

class FakePresence implements UserPresence {
  FakePresence(this.answer);
  bool answer;
  final reasons = <String>[];
  @override
  Future<bool> confirm(String reason) async {
    reasons.add(reason);
    return answer;
  }
}

class Relay {
  final sent = <(String, Map<String, dynamic>)>[];
  int status = 202;
  Map<String, Object> reply = const {'queued': true};
  late final client = MockClient((r) async {
    sent.add((r.url.path, jsonDecode(r.body) as Map<String, dynamic>));
    return http.Response(jsonEncode(status == 202 ? {'commandId': 'x', ...reply} : reply), status);
  });
}

Approval approval() => Approval.tryParse({
      'approvalId': '0e7a5c2b-1111-4222-8333-444455556666', 'sessionKey': 'a' * 64, 'tool': 'Bash', 'summary': 'npm test',
      'createdAt': 1800000000000, 'expiresAt': 1800000300000,
    })!;

void main() {
  late E2eeKeys pc;
  late FakePresence presence;
  late RemoteApi api;
  late Relay relay;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    pc = await E2eeKeys.generate();
    await const PinnedPcStore().pin(paired, await pc.public());
    presence = FakePresence(true);
    api = RemoteApi(signer: CommandSigner(pins: const PinnedPcStore(), keys: const E2eeKeyStore(), presence: presence, now: () => 1800000000000));
    relay = Relay();
  });

  Future<Map<String, dynamic>> open(Map<String, dynamic> env) async {
    final d = uuidBytes(env['deviceId'] as String)!, c = uuidBytes(env['commandId'] as String)!, viewer = hexBytes(env['viewer'] as String), ct = unb64(env['ct'] as String);
    await verify(viewer, await commandSigMessage(d, c, env['type'] as String, env['createdAt'] as int, env['expires'] as int, viewer, ct), unb64(env['sig'] as String));
    return jsonDecode(utf8.decode(await pc.open(commandSealInfo(d, c, viewer), const [], ct))) as Map<String, dynamic>;
  }

  test('a PC that is not paired keeps today\'s plaintext command', () async {
    await api.start(config, deviceId: plain, workspaceId: 'ws-1', prompt: 'Run the tests', client: relay.client);
    final (path, body) = relay.sent.single;
    expect(path, '/v1/commands');
    expect(body['prompt'], 'Run the tests');
    expect(body.containsKey('sig'), isFalse);
    expect(presence.reasons, isEmpty);
  });

  test('a paired PC gets a signed, sealed envelope the PC can open', () async {
    await api.start(config, deviceId: paired, workspaceId: 'ws-1', prompt: 'Run the tests', client: relay.client);
    final (path, env) = relay.sent.single;
    expect(path, '/v1/commands');
    expect(env.keys.toSet(), {'deviceId', 'commandId', 'type', 'createdAt', 'expires', 'viewer', 'ct', 'sig'});
    expect(env['expires'], 1800000000000 + 120000);
    expect(jsonEncode(env), isNot(contains('Run the tests')), reason: 'the relay never sees the prompt');
    final inner = await open(env);
    expect(inner, {'commandId': env['commandId'], 'type': 'start', 'createdAt': 1800000000000, 'expires': 1800000120000, 'workspaceId': 'ws-1', 'prompt': 'Run the tests'});
    expect(presence.reasons, hasLength(1), reason: 'start needs the user present');
  });

  test('without the user\'s confirmation nothing is sent', () async {
    presence.answer = false;
    await expectLater(api.prompt(config, deviceId: paired, managedId: 'm1', prompt: 'go on', client: relay.client), throwsA(isA<ApprovalFailure>()));
    expect(relay.sent, isEmpty);
    // Stopping needs no confirmation.
    await api.stop(config, deviceId: paired, managedId: 'm1', client: relay.client);
    expect((await open(relay.sent.single.$2))['type'], 'stop');
  });

  test('decisions go through /v1/commands with the digest of what was shown', () async {
    final a = approval();
    await api.decide(config, deviceId: paired, approvalId: a.approvalId, allow: true, approval: a, client: relay.client);
    final (path, env) = relay.sent.single;
    expect(path, '/v1/commands');
    expect(env['type'], 'decide');
    final inner = await open(env);
    expect(inner['behavior'], 'allow');
    expect(inner['approvalDigest'], await approvalDigest(a));
    expect(presence.reasons, hasLength(1));
    await api.decide(config, deviceId: paired, approvalId: a.approvalId, allow: false, approval: a, client: relay.client);
    expect((await open(relay.sent.last.$2))['behavior'], 'deny');
    expect(presence.reasons, hasLength(1), reason: 'deny needs no confirmation');
    await expectLater(api.decide(config, deviceId: paired, approvalId: a.approvalId, allow: true, client: relay.client), throwsA(isA<ApprovalFailure>()),
        reason: 'no digest without the approval shown');
  });

  test('a PC that is not paired keeps the old decide and Away endpoints', () async {
    final r = Relay()..reply = {'ok': true};
    final oldApi = MockClient((req) async {
      r.sent.add((req.url.path, jsonDecode(req.body) as Map<String, dynamic>));
      return http.Response(req.url.path.endsWith('away') ? jsonEncode({'away': {'on': true}}) : jsonEncode({'ok': true}), 200);
    });
    await api.decide(config, deviceId: plain, approvalId: approval().approvalId, allow: false, approval: approval(), client: oldApi);
    await api.setAway(config, deviceId: plain, on: true, client: oldApi);
    expect(r.sent.map((e) => e.$1), ['/v1/approvals/decide', '/v1/devices/away']);
  });

  test('Away is a signed command; only turning it off needs confirmation', () async {
    await api.setAway(config, deviceId: paired, on: true, client: relay.client);
    expect((await open(relay.sent.single.$2))['on'], true);
    expect(presence.reasons, isEmpty);
    await api.setAway(config, deviceId: paired, on: false, client: relay.client);
    expect((await open(relay.sent.last.$2))['on'], false);
    expect(presence.reasons, hasLength(1));
  });

  test('the relay saying e2ee_required gets a clear message', () async {
    relay
      ..status = 409
      ..reply = {'error': 'e2ee_required'};
    await expectLater(api.stop(config, deviceId: plain, managedId: 'm1', client: relay.client),
        throwsA(isA<ApprovalFailure>().having((e) => e.message, 'message', contains('Pair face to face'))));
  });

  test('user presence is asked at most once per 5 minutes', () async {
    var now = DateTime(2026, 11, 26, 10);
    final auth = _Auth();
    final p = DeviceUserPresence(auth: auth, clock: () => now);
    expect(await p.confirm('x'), isTrue);
    now = now.add(const Duration(minutes: 4));
    expect(await p.confirm('x'), isTrue);
    expect(auth.prompts, 1);
    now = now.add(const Duration(minutes: 2));
    expect(await p.confirm('x'), isTrue);
    expect(auth.prompts, 2);
    auth.ok = false;
    now = now.add(const Duration(minutes: 6));
    expect(await p.confirm('x'), isFalse);
  });
}

class _Auth extends LocalAuthentication {
  int prompts = 0;
  bool ok = true;
  @override
  Future<bool> isDeviceSupported() async => true;
  @override
  Future<bool> authenticate({required String localizedReason, Iterable<dynamic> authMessages = const [], AuthenticationOptions options = const AuthenticationOptions()}) async {
    prompts++;
    return ok;
  }
}
