import 'dart:convert';
import 'dart:io';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/e2ee/command_signer.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/e2ee/heartbeat_opener.dart';
import 'package:pygg_sync/core/e2ee/key_store.dart';
import 'package:pygg_sync/core/e2ee/pinned_pcs.dart';
import 'package:pygg_sync/core/e2ee/e2ee.dart';
import 'package:pygg_sync/core/e2ee/envelope.dart';
import 'package:pygg_sync/core/e2ee/pairing.dart' show b64, unb64;

final Map<String, dynamic> f = jsonDecode(File('../../tests/fixtures/e2ee-step4.json').readAsStringSync()) as Map<String, dynamic>;
final device = f['deviceId'] as String;
final pc = hexBytes(f['pcEd25519'] as String);
final phone = E2eeKeys.fromBytes(hexBytes(f['phoneKeys'] as String));
Map<String, dynamic> hb() => jsonDecode(jsonEncode(f['heartbeat'])) as Map<String, dynamic>;
Map<String, dynamic> env(Map<String, dynamic> h) => h['e2ee'] as Map<String, dynamic>;

Matcher fails(Unverified kind) => throwsA(isA<EnvelopeError>().having((e) => e.kind, 'kind', kind));

void main() {
  group('opener', openerTests);
  test('opens the fixture heartbeat to exactly what the PC built', () async {
    final opened = await openHeartbeat(device, pc, phone, (0, 0), hb());
    expect(opened.full, f['heartbeatPlain']);
    expect(opened.epoch, env(hb())['epoch']);
    expect(opened.seq, env(hb())['seq']);
  });

  test('this phone id matches the fixture', () async {
    expect(hexString(await phoneId8(await phone.public())), f['phoneId']);
  });

  test('the same heartbeat again is fine; an older one is a replay', () async {
    final e = env(hb());
    final (epoch, seq) = (e['epoch'] as int, e['seq'] as int);
    await openHeartbeat(device, pc, phone, (epoch, seq), hb());
    await expectLater(openHeartbeat(device, pc, phone, (epoch, seq + 1), hb()), fails(Unverified.replay));
    await expectLater(openHeartbeat(device, pc, phone, (epoch + 1, 0), hb()), fails(Unverified.replay));
  });

  test('a changed signature, epoch, seq, key list or box is rejected', () async {
    Future<void> tampered(void Function(Map<String, dynamic>) change, Unverified kind) async {
      final h = hb();
      change(env(h));
      await expectLater(openHeartbeat(device, pc, phone, (0, 0), h), fails(kind));
    }
    String flip(String s) {
      final b = unb64(s);
      b[b.length ~/ 2] ^= 1;
      return b64(b);
    }
    await tampered((e) => e['sig'] = flip(e['sig'] as String), Unverified.signature);
    await tampered((e) => e['epoch'] = (e['epoch'] as int) + 1, Unverified.signature);
    await tampered((e) => e['seq'] = (e['seq'] as int) + 1, Unverified.signature);
    await tampered((e) => e['box'] = flip(e['box'] as String), Unverified.signature);
    await tampered((e) => (e['keys'] as List).removeLast(), Unverified.signature);
    await tampered((e) => e['box'] = 'not base64!', Unverified.shape);
    await expectLater(openHeartbeat(device, pc, phone, (0, 0), {...hb()}..remove('e2ee')), fails(Unverified.shape));
  });

  test('the wrong PC key, another device id or another phone cannot open it', () async {
    final other = await (await E2eeKeys.generate()).public();
    await expectLater(openHeartbeat(device, other.ed25519, phone, (0, 0), hb()), fails(Unverified.signature));
    await expectLater(openHeartbeat('0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e', pc, phone, (0, 0), hb()), fails(Unverified.signature));
    await expectLater(openHeartbeat(device, pc, await E2eeKeys.generate(), (0, 0), hb()), fails(Unverified.notForThisPhone));
  });

  test('opens the fixture reply; a changed or misdirected reply is rejected', () async {
    final reply = f['reply'] as Map<String, dynamic>;
    final id = reply['commandId'] as String;
    expect(await openReply(device, pc, phone, reply, commandId: id), f['replyPlain']);
    final bad = {...reply, 'sealed': (() { final b = unb64(reply['sealed'] as String); b[3] ^= 1; return b64(b); })()};
    await expectLater(openReply(device, pc, phone, bad, commandId: id), fails(Unverified.signature));
    await expectLater(openReply(device, pc, await E2eeKeys.generate(), reply, commandId: id), fails(Unverified.signature),
        reason: 'signed for another phone');
    const other = '55555555-5555-4555-8555-555555555555';
    await expectLater(openReply(device, pc, phone, {...reply, 'commandId': other}, commandId: other), fails(Unverified.signature));
    await expectLater(openReply(device, pc, phone, reply, commandId: other), fails(Unverified.shape),
        reason: 'a valid reply to an older request is not an answer to this one');
  });
}

class _Keys extends E2eeKeyStore {
  const _Keys();
  @override
  Future<E2eeKeys> loadOrCreate() async => phone;
}

Map<String, dynamic> relayEntry({bool online = true, List<String> openApprovals = const ['11111111-1111-4111-8111-111111111111']}) => {
      ...hb(),
      'online': online,
      'lastSeen': 1000,
      'commands': [{'commandId': 'c1', 'type': 'start', 'status': 'done'}],
      'approvals': [for (final id in openApprovals) {'approvalId': id, 'tool': 'Private', 'summary': ''}],
    };

void openerTests() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  HeartbeatOpener opener() => HeartbeatOpener(keys: const _Keys(), now: () => DateTime.fromMillisecondsSinceEpoch(1000));
  Future<void> pinPc() => const PinnedPcStore().pin(device, PublicKeys(hexBytes('00' * 32), pc));

  test('a verified heartbeat shows the box, with the relay only for liveness, commands and open approvals', () async {
    await pinPc();
    final d = Device.fromJson(await opener().open(relayEntry()));
    expect(d.privacy, Privacy.verified);
    expect(d.sessions.single.project, 'secret-project');
    expect(d.sessions.single.lastReply, 'The password reset flow is done');
    expect(d.approvals.single.tool, isNot('Private'));
    expect(d.online, isTrue);
    final closed = Device.fromJson(await opener().open(relayEntry(openApprovals: const [])));
    expect(closed.approvals, isEmpty, reason: 'only approvals the relay still lists as open');
  });

  test('the high-water mark is kept, so an older heartbeat is refused after a newer one', () async {
    await pinPc();
    final e = env(hb());
    await const FlutterSecureStorage().write(key: HeartbeatOpener.highWaterKey, value: jsonEncode({device: [e['epoch'], (e['seq'] as int) + 1]}));
    final d = Device.fromJson(await opener().open(relayEntry()));
    expect(d.privacy, Privacy.unverified);
    expect(d.sessions, isEmpty, reason: 'nothing from an unverified heartbeat');
  });

  test('withheld: not paired, no envelope, or not sealed for this phone', () async {
    expect((await opener().open(relayEntry()))['privacy'], Privacy.notPaired);
    await pinPc();
    final bare = {...relayEntry()}..remove('e2ee');
    final unverified = Device.fromJson(await opener().open(bare));
    expect(unverified.privacy, Privacy.unverified);
    expect(unverified.approvals, isEmpty);
    expect(unverified.name, 'PC');
    final other = HeartbeatOpener(keys: _OtherKeys(), now: () => DateTime.fromMillisecondsSinceEpoch(1000));
    final removed = Device.fromJson(await other.open(relayEntry()));
    expect(removed.privacy, Privacy.notTrusted);
    expect(removed.trustedPhones, isEmpty);
  });

  test('a sealed chat reply is opened for the pinned PC and refused otherwise', () async {
    final reply = f['reply'] as Map<String, dynamic>;
    final client = MockClient((_) async => http.Response(jsonEncode(reply), 200));
    final config = RelayConfig('https://relay.example', 'a' * 64);
    RemoteApi api() => RemoteApi(signer: CommandSigner(pins: const PinnedPcStore(), keys: const _Keys(), presence: _Yes()));
    await expectLater(api().fetchTranscript(config, reply['commandId'] as String, deviceId: device, client: client),
        throwsA(isA<ApprovalFailure>().having((e) => e.message, 'message', contains('Pair face to face'))));
    await pinPc();
    final t = await api().fetchTranscript(config, reply['commandId'] as String, deviceId: device, client: client);
    expect(t!.messages.single.text, 'secret reply');
    await const PinnedPcStore().pin(device, await (await E2eeKeys.generate()).public());
    await expectLater(api().fetchTranscript(config, reply['commandId'] as String, deviceId: device, client: client),
        throwsA(isA<ApprovalFailure>().having((e) => e.message, 'message', contains("Can't verify"))));
  });

  test('a pinned PC is never shown in plaintext, even if the relay drops signed and the envelope', () async {
    await pinPc();
    final forged = {...relayEntry()}..remove('e2ee')..['signed'] = false..['sessions'] = [{'sessionKey': 'f' * 64, 'project': 'forged'}];
    final d = Device.fromJson(await opener().open(forged));
    expect(d.privacy, Privacy.unverified);
    expect(d.sessions, isEmpty);
    expect(d.signed, isTrue);
  });

  test('a pinned PC answering with a plain transcript is refused', () async {
    await pinPc();
    final plain = {'commandId': '44444444-4444-4444-8444-444444444444', 'messages': [{'role': 'assistant', 'text': 'forged'}], 'truncated': false};
    final client = MockClient((_) async => http.Response(jsonEncode(plain), 200));
    final api = RemoteApi(signer: CommandSigner(pins: const PinnedPcStore(), keys: const _Keys(), presence: _Yes()));
    await expectLater(api.fetchTranscript(RelayConfig('https://relay.example', 'a' * 64), plain['commandId'] as String, deviceId: device, client: client),
        throwsA(isA<ApprovalFailure>().having((e) => e.message, 'message', contains("Can't verify"))));
  });

  test('a dated box older than 90 s (+2 min skew) means the PC is not reporting', () {
    final full = {...(f['heartbeatPlain'] as Map<String, dynamic>), 'sentAt': 1000000};
    final relay = relayEntry();
    bool online(int nowMs, {bool fresh = true}) => HeartbeatOpener.merge(relay, full, now: DateTime.fromMillisecondsSinceEpoch(nowMs), fresh: fresh)['online'] as bool;
    expect(online(1000000 + 60000), isTrue);
    expect(online(1000000, fresh: false), isFalse);
    expect(HeartbeatOpener.freshBox(1000000, 1000000 + 200000, datedBefore: false), isTrue, reason: 'within 90 s + 2 min skew');
    expect(HeartbeatOpener.freshBox(1000000, 1000000 + 220000, datedBefore: false), isFalse);
    expect(HeartbeatOpener.freshBox(1000000, 1000000 - 100000, datedBefore: true), isTrue, reason: 'PC clock ahead');
    expect(HeartbeatOpener.freshBox(null, 0, datedBefore: false), isTrue, reason: 'older agents send no sentAt');
    expect(HeartbeatOpener.freshBox(null, 0, datedBefore: true), isFalse, reason: 'an undated box after dated ones');
  });

  test('a PC that does not require signatures stays plaintext', () async {
    final plain = {'deviceId': device, 'name': 'pc', 'online': true, 'platform': 'win32', 'providers': const [], 'sessions': const []};
    expect((await opener().open(plain))['privacy'], Privacy.plain);
  });

  test('sessions age like on the relay', () {
    final s = {'sessionKey': 'k', 'status': 'running', 'lastKnownStatus': 'running', 'freshness': 'observed', 'lastObservedAt': 0, 'canContinue': true};
    expect(ageSessions([s], now: 60000, deviceOnline: true).single['status'], 'running');
    final offline = ageSessions([s], now: 60000, deviceOnline: false).single;
    expect(offline['freshness'], 'stale');
    expect(offline.containsKey('canContinue'), isFalse);
    expect(ageSessions([s], now: 2 * 3600000, deviceOnline: true), isEmpty);
  });
}

class _OtherKeys extends E2eeKeyStore {
  _OtherKeys();
  E2eeKeys? _k;
  @override
  Future<E2eeKeys> loadOrCreate() async => _k ??= await E2eeKeys.generate();
}

class _Yes implements UserPresence {
  @override
  Future<bool> confirm(String reason) async => true;
}
