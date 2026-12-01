// The real `pygg-sync ssh-proof` (native/target/debug) with this PC's real
// vault, checked by the phone's Dart code. Runs only where the CLI is built
// and this user has Pygg Sync set up; skipped elsewhere.
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/domain/host_link.dart';

void main() {
  final exe = File('../../native/target/debug/pygg-sync${Platform.isWindows ? '.exe' : ''}');
  const fp = 'SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s';

  Future<ProcessResult> run(String nonce, [String hostKey = fp]) => Process.run(exe.path, ['ssh-proof', nonce, hostKey, '--json']);

  test('real CLI + real vault → phone code verifies; any other key does not', () async {
    final nonce = newProofNonce();
    final r = await run(nonce);
    final out = r.stdout as String;
    if (!out.contains('"ok": true') && !out.contains('"ok":true')) return markTestSkipped('Pygg Sync not set up here: $out');
    final device = RegExp(r'"device":\s*"([^"]+)"').firstMatch(out)![1]!;
    final origin = RegExp(r'"origin":\s*"([^"]+)"').firstMatch(out)![1]!;
    // In the app this is the key pinned from the pairing QR; here we take the
    // PC's own report to stand in for it.
    final key = RegExp(r'"key":\s*"([0-9a-f]{64})"').firstMatch(out)![1]!;

    final link = await checkProof(exitCode: r.exitCode, stdout: out, stderr: r.stderr as String, expectDevice: device, currentRelay: origin, nonceHex: nonce, hostKey: fp, pinnedEd25519: key);
    expect(link.verified, isTrue);
    expect(link.deviceId, device);

    final wrongKey = key.replaceRange(0, 2, key.startsWith('aa') ? 'bb' : 'aa');
    await expectLater(
      checkProof(exitCode: r.exitCode, stdout: out, stderr: r.stderr as String, expectDevice: device, currentRelay: origin, nonceHex: nonce, hostKey: fp, pinnedEd25519: wrongKey),
      throwsA(isA<ProofError>()),
    );
    await expectLater(
      checkProof(exitCode: r.exitCode, stdout: out, stderr: r.stderr as String, expectDevice: device, currentRelay: origin, nonceHex: newProofNonce(), hostKey: fp, pinnedEd25519: key),
      throwsA(isA<ProofError>().having((e) => e.kind, 'kind', ProofFailure.badSignature)),
    );
  }, skip: exe.existsSync() ? null : 'CLI not built');

  test('real CLI refuses anything but the fixed grammar', () async {
    for (final args in [
      ['x;whoami', fp],
      [newProofNonce(), r'$(id)'],
      [newProofNonce().toUpperCase(), fp],
    ]) {
      final r = await run(args[0], args[1]);
      expect(r.exitCode, isNot(0));
      expect(r.stdout as String, contains('bad_input'));
    }
  }, skip: exe.existsSync() ? null : 'CLI not built');
}
