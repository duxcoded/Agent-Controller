import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/e2ee/e2ee.dart' as e2ee;
import '../../../core/e2ee/pinned_pcs.dart';
import '../../../core/models.dart';
import '../../../core/state.dart';
import '../domain/host.dart';
import '../domain/host_link.dart';
import '../engine/host_key_verifier.dart';
import '../engine/ssh_transport.dart';
import '../terminal/connect.dart';

/// User-facing reason for a failed proof.
String proofFailureText(ProofFailure f) => switch (f) {
      ProofFailure.notInstalled => 'pygg-sync was not found on this host for this user. Install the Pygg Sync CLI there (or check its PATH), or keep the link unverified.',
      ProofFailure.notSetUp => 'Pygg Sync is installed but not set up for this user on the host.',
      ProofFailure.notConnected => 'Pygg Sync on the host is not connected to a relay.',
      ProofFailure.notPaired => 'The host has no pairing keys yet. Pair this phone with it first.',
      ProofFailure.vaultLocked => 'The host could not read its credential store from an SSH session. On Windows this often happens when signing in with a key; try a password sign-in, or keep the link unverified.',
      ProofFailure.wrongDevice => 'This host answered as a different PC. It is not the PC you picked.',
      ProofFailure.wrongRelay => 'This host is connected to a different relay than this phone.',
      ProofFailure.badSignature => 'The answer was not signed by the PC this phone paired with. The link was not verified.',
      ProofFailure.notPinned => 'This phone has no key for that PC. Pair face to face (scan its QR) to verify.',
      ProofFailure.garbled => 'The host gave an answer this app does not understand. Update Pygg Sync on the host.',
    };

/// Paired PCs on this phone's relay, for the link picker.
Future<Device?> pickPairedPc(BuildContext context, WidgetRef ref, {String? current}) async {
  final devices = ref.read(devicesProvider).valueOrNull ?? const <Device>[];
  return showModalBottomSheet<Device>(
    context: context,
    showDragHandle: true,
    builder: (context) => SafeArea(
      child: ListView(shrinkWrap: true, children: [
        Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 4), child: Text('Link to a paired PC', style: Theme.of(context).textTheme.titleMedium)),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
          child: Text('Pick the PC that is this same machine. The link only shows its AI status here: it stays on this phone and grants no access.', style: Theme.of(context).textTheme.bodySmall),
        ),
        if (devices.isEmpty) const ListTile(title: Text('No paired PCs on this relay.')),
        for (final d in devices)
          ListTile(
            leading: Icon(Icons.computer_rounded, color: d.online ? Theme.of(context).colorScheme.primary : null),
            title: Text(d.name),
            subtitle: Text('${d.platform} · ${d.online ? 'online' : 'offline'}'),
            trailing: d.id == current ? const Icon(Icons.check_rounded) : null,
            onTap: () => Navigator.pop(context, d),
          ),
      ]),
    ),
  );
}

/// Opens a short SSH connection (no terminal), runs `pygg-sync ssh-proof`
/// and checks the answer against the PC key pinned on this phone. Returns
/// the verified link, or null after showing why not.
Future<HostLink?> verifyLink(BuildContext context, SshHost host, String deviceId) async {
  final ref = ProviderScope.containerOf(context, listen: false);
  final config = ref.read(configProvider);
  if (config == null) return null;
  final messenger = ScaffoldMessenger.of(context);
  final navigator = Navigator.of(context, rootNavigator: true);
  final auth = await resolveAuth(context, host);
  if (auth == null || !context.mounted) return null;

  final verifier = HostKeyVerifier(
    endpoint: host.endpoint,
    store: ref.read(knownHostsStoreProvider),
    prompt: (ep, type, fp) => navigator.mounted ? confirmNewHostKey(navigator.context, ep, type, fp) : Future.value(false),
  );
  final transport = ref.read(sshTransportFactoryProvider)();
  showDialog<void>(
    context: navigator.context,
    barrierDismissible: false,
    builder: (_) => const AlertDialog(content: Row(children: [SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)), SizedBox(width: 16), Expanded(child: Text('Asking the host to prove it is this PC…'))])),
  );
  void closeSpinner() {
    if (navigator.mounted && navigator.canPop()) navigator.pop();
  }

  try {
    await transport.connect(host.endpoint, auth, verifier);
    final hostKey = verifier.seenFingerprint;
    if (hostKey == null) throw const ProofError(ProofFailure.garbled);
    final nonce = newProofNonce();
    final r = await transport.exec(proofCommand(nonce, hostKey));
    final pins = await ref.read(pinnedPcStoreProvider).all();
    final pin = pins[deviceId];
    final link = await checkProof(
      exitCode: r.exitCode,
      stdout: r.stdout,
      stderr: r.stderr,
      expectDevice: deviceId,
      currentRelay: config.url,
      nonceHex: nonce,
      hostKey: hostKey,
      pinnedEd25519: pin == null ? null : e2ee.hexString(pin.keys.ed25519),
    );
    closeSpinner();
    messenger.showSnackBar(const SnackBar(content: Text('Verified: this host is the paired PC.')));
    return link;
  } on ProofError catch (e) {
    closeSpinner();
    if (navigator.mounted) await _explain(navigator.context, proofFailureText(e.kind));
  } on SshError catch (e) {
    closeSpinner();
    messenger.showSnackBar(SnackBar(content: Text('Could not connect to verify (${e.kind.name}).')));
  } catch (_) {
    closeSpinner();
    messenger.showSnackBar(const SnackBar(content: Text('Verification failed.')));
  } finally {
    transport.close();
  }
  return null;
}

Future<void> _explain(BuildContext context, String text) => showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Not verified'),
        content: Text(text),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))],
      ),
    );
