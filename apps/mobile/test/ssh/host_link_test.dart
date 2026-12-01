import 'dart:convert';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/e2ee/e2ee.dart' as e2ee;
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/features/ssh/domain/host.dart';
import 'package:pygg_sync/features/ssh/domain/host_link.dart';

const dev = '0b0a6f3e-6a4f-4d55-9a46-0d4c2b1e9f10';
const fp = 'SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s';
const fp2 = 'SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU';
const relay = 'https://relay.example.com';

Device device(String id) => Device(id: id, name: 'vps-01', online: true, platform: 'linux', providers: const {});

/// Signs like `pygg-sync ssh-proof` (native/agent/src/ssh_proof.rs).
Future<(String pub, String json)> cliAnswer({required String nonce, String device = dev, String origin = relay, String hostKey = fp, SimpleKeyPair? key}) async {
  final kp = key ?? await Ed25519().newKeyPair();
  final pub = e2ee.hexString((await kp.extractPublicKey()).bytes);
  final sig = await Ed25519().sign(proofMessage(device, e2ee.hexBytes(nonce), hostKey, origin), keyPair: kp);
  return (pub, jsonEncode({'ok': true, 'device': device, 'origin': origin, 'signature': base64Url.encode(sig.bytes).replaceAll('=', '')}));
}

void main() {
  test('message bytes match the Rust side (known vector)', () async {
    final m = proofMessage(dev, List.filled(32, 1), fp, 'https://r.example');
    final h = await Sha256().hash(m);
    expect(e2ee.hexString(h.bytes), '00330b190aa516ac77f7e3efc52915a6fe1317ccf6f79dc873f2a485b103c865');
  });

  test('command grammar is fixed', () {
    final n = newProofNonce();
    expect(proofCommand(n, fp), 'pygg-sync ssh-proof $n $fp --json');
    expect(() => proofCommand('x;id', fp), throwsArgumentError);
    expect(() => proofCommand(n, '$fp;id'), throwsArgumentError);
    expect(() => proofCommand(n.toUpperCase(), fp), throwsArgumentError);
  });

  group('checkProof', () {
    test('valid answer → verified link bound to key and host key', () async {
      final n = newProofNonce();
      final (pub, out) = await cliAnswer(nonce: n);
      final link = await checkProof(exitCode: 0, stdout: out, stderr: '', expectDevice: dev, currentRelay: '$relay/', nonceHex: n, hostKey: fp, pinnedEd25519: pub);
      expect(link.verified, isTrue);
      expect(link.ed25519, pub);
      expect(link.hostKey, fp);
      expect(link.relay, relay);
    });

    test('rejects: other key, other device, other relay, other nonce, other host key', () async {
      final n = newProofNonce();
      final (pub, out) = await cliAnswer(nonce: n);
      final (otherPub, _) = await cliAnswer(nonce: n);
      Future<void> expectFail(ProofFailure kind, Future<HostLink> f) => expectLater(f, throwsA(isA<ProofError>().having((e) => e.kind, 'kind', kind)));
      await expectFail(ProofFailure.badSignature, checkProof(exitCode: 0, stdout: out, stderr: '', expectDevice: dev, currentRelay: relay, nonceHex: n, hostKey: fp, pinnedEd25519: otherPub));
      await expectFail(ProofFailure.wrongDevice, checkProof(exitCode: 0, stdout: out, stderr: '', expectDevice: '1b0a6f3e-6a4f-4d55-9a46-0d4c2b1e9f10', currentRelay: relay, nonceHex: n, hostKey: fp, pinnedEd25519: pub));
      await expectFail(ProofFailure.wrongRelay, checkProof(exitCode: 0, stdout: out, stderr: '', expectDevice: dev, currentRelay: 'https://evil.example', nonceHex: n, hostKey: fp, pinnedEd25519: pub));
      await expectFail(ProofFailure.badSignature, checkProof(exitCode: 0, stdout: out, stderr: '', expectDevice: dev, currentRelay: relay, nonceHex: newProofNonce(), hostKey: fp, pinnedEd25519: pub));
      await expectFail(ProofFailure.badSignature, checkProof(exitCode: 0, stdout: out, stderr: '', expectDevice: dev, currentRelay: relay, nonceHex: n, hostKey: fp2, pinnedEd25519: pub));
      await expectFail(ProofFailure.notPinned, checkProof(exitCode: 0, stdout: out, stderr: '', expectDevice: dev, currentRelay: relay, nonceHex: n, hostKey: fp, pinnedEd25519: null));
    });

    test('CLI errors map to reasons the UI can explain', () async {
      Future<ProofFailure> kind(int? code, String out, String err) async {
        try {
          await checkProof(exitCode: code, stdout: out, stderr: err, expectDevice: dev, currentRelay: relay, nonceHex: newProofNonce(), hostKey: fp, pinnedEd25519: 'aa' * 32);
        } on ProofError catch (e) {
          return e.kind;
        }
        fail('no error');
      }

      expect(await kind(127, '', 'sh: pygg-sync: not found'), ProofFailure.notInstalled);
      expect(await kind(1, '', "'pygg-sync' is not recognized as an internal or external command"), ProofFailure.notInstalled);
      expect(await kind(1, '{"ok":false,"error":"vault_unavailable: x"}', ''), ProofFailure.vaultLocked);
      expect(await kind(1, '{"ok":false,"error":"not_connected: x"}', ''), ProofFailure.notConnected);
      expect(await kind(1, '{"ok":false,"error":"not_set_up: x"}', ''), ProofFailure.notSetUp);
      expect(await kind(1, '{"ok":false,"error":"not_paired: x"}', ''), ProofFailure.notPaired);
    });
  });

  group('linkStatus', () {
    final verified = HostLink(deviceId: dev, relay: relay, verified: true, ed25519: 'aa' * 32, hostKey: fp, linkedAt: DateTime(2026));
    final manual = HostLink(deviceId: dev, relay: relay, verified: false, linkedAt: DateTime(2026));
    LinkStatus s(HostLink? l, {String? cur = relay, List<Device>? devices, String? pin, String? hk = fp}) =>
        linkStatus(link: l, currentRelay: cur, devices: devices ?? [device(dev)], pinnedEd25519: pin ?? 'aa' * 32, knownHostKey: hk);

    test('every case', () {
      expect(s(null), LinkStatus.none);
      expect(s(verified), LinkStatus.verified);
      expect(s(manual), LinkStatus.manual);
      expect(s(verified, cur: null), LinkStatus.unavailable, reason: 'signed out of the relay');
      expect(s(verified, cur: 'https://other.example'), LinkStatus.unavailable, reason: 'other relay/tenant');
      expect(s(verified, devices: []), LinkStatus.unavailable, reason: 'PC revoked or gone');
      expect(s(verified, pin: 'bb' * 32), LinkStatus.stale, reason: 'PC re-paired with a new key');
      expect(s(verified, hk: fp2), LinkStatus.stale, reason: 'SSH host key changed');
      expect(s(verified, hk: null), LinkStatus.stale, reason: 'host key forgotten');
      expect(s(manual, hk: fp2), LinkStatus.manual);
    });
  });

  test('host JSON round-trips the link; a damaged link is damage', () {
    final h = SshHost(id: 'a' * 32, label: 'vps', address: 'vps.example.com', port: 22, username: 'root', auth: HostAuth.password, createdAt: DateTime(2026),
        link: HostLink(deviceId: dev, relay: relay, verified: true, ed25519: 'aa' * 32, hostKey: fp, linkedAt: DateTime(2026)));
    final back = SshHost.fromJson(jsonDecode(jsonEncode(h.toJson())))!;
    expect(back.link!.verified, isTrue);
    expect(back.link!.hostKey, fp);
    final bad = h.toJson()..['link'] = {'device': 'nope', 'relay': relay, 'verified': true, 'at': 1};
    expect(SshHost.fromJson(bad), isNull);
    expect(h.copyWith(unlink: true).link, isNull);
  });
}
